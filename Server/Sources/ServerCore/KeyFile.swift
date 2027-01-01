#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation

/// What a key file is like, as `fstat` says.
public struct KeyFileFacts: Sendable, Equatable {
  public var isRegular: Bool
  /// The permission bits, such as 0o600.
  public var mode: UInt32
  public var owner: UInt32
  public var group: UInt32
  public var size: Int

  public init(isRegular: Bool, mode: UInt32, owner: UInt32, group: UInt32, size: Int) {
    self.isRegular = isRegular
    self.mode = mode
    self.owner = owner
    self.group = group
    self.size = size
  }
}

/// Why a key file isn't used. Nothing is read from a file that others could read or change.
public enum KeyFileProblem: Error, Sendable, Equatable, CustomStringConvertible {
  case missing
  case notAFile
  /// Neither this program's user nor root owns it.
  case owner(UInt32)
  /// Others may read it, or someone else may change it.
  case open(mode: UInt32)
  /// Its group may read it, and that's not the group of this program with root as the owner.
  case group(mode: UInt32)
  case short(Int)
  case long(Int)
  case unreadable(Int32)

  public var description: String {
    switch self {
    case .missing: "There's no key file."
    case .notAFile: "The key file isn't a file."
    case .owner(let owner): "The key file belongs to user \(owner): it has to be this program's user's, or root's."
    case .open(let mode): "Others may read or change the key file (\(String(mode, radix: 8))): chmod 600 it."
    case .group(let mode): "Its group may read the key file (\(String(mode, radix: 8))): chmod 600 it, or make it root's with this program's group."
    case .short(let count): "The key file has \(count) bytes: it needs at least \(KeyFile.minimum) random ones."
    case .long(let count): "The key file has \(count) bytes, more than a key: is it the right file?"
    case .unreadable(let code): "The key file can't be read: \(String(cString: strerror(code)))."
    }
  }
}

/// A file with the key of the saved passwords, as for `kind = "file"`, a container's secret, or systemd's credentials.
public enum KeyFile {
  public static let minimum = 32
  public static let maximum = 4096

  /// Why a file like this mustn't be used, or nil when it may.
  /// - Parameters:
  ///   - user: This program's effective user.
  ///   - groups: Its effective group and the others it's in.
  public static func problem(_ facts: KeyFileFacts, user: UInt32, groups: Set<UInt32>) -> KeyFileProblem? {
    guard facts.isRegular else { return .notAFile }
    guard facts.owner == user || facts.owner == 0 else { return .owner(facts.owner) }
    let permissions = facts.mode & 0o777
    // Nobody but the owner may change it, and nobody else at all may read it.
    guard permissions & 0o022 == 0, permissions & 0o007 == 0 else { return .open(mode: permissions) }
    // root:swirl 0440 is how a key is given to a service that may only read it.
    if permissions & 0o070 != 0, !(facts.owner == 0 && facts.owner != user && groups.contains(facts.group)) { return .group(mode: permissions) }
    guard facts.size >= minimum else { return .short(facts.size) }
    guard facts.size <= maximum else { return .long(facts.size) }
    return nil
  }

  /// Reads the key, after checking the file that's open, so that it can't be exchanged between the check and the reading.
  public static func read(_ path: String) throws -> [UInt8] {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw errno == ENOENT ? KeyFileProblem.missing : KeyFileProblem.unreadable(errno) }
    defer { close(descriptor) }
    var status = stat()
    guard fstat(descriptor, &status) == 0 else { throw KeyFileProblem.unreadable(errno) }
    let mode = UInt32(status.st_mode)
    let facts = KeyFileFacts(
      isRegular: mode & 0o170000 == 0o100000, mode: mode & 0o7777, owner: UInt32(status.st_uid), group: UInt32(status.st_gid),
      size: Int(status.st_size))
    if let problem = problem(facts, user: UInt32(geteuid()), groups: ownGroups()) { throw problem }
    var bytes = [UInt8](repeating: 0, count: facts.size)
    var done = 0
    while done < bytes.count {
      let count = bytes.withUnsafeMutableBytes { systemRead(descriptor, $0.baseAddress! + done, $0.count - done) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw KeyFileProblem.unreadable(count < 0 ? errno : EIO) }
      done += count
    }
    return bytes
  }

  /// Makes a new key file with 32 random bytes that only its owner may read, in a folder that only its owner may open.
  public static func make(_ path: String) throws {
    let folder = (path as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var generator = SystemRandomNumberGenerator()
    let key = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw KeyFileProblem.unreadable(errno) }
    defer { close(descriptor) }
    var done = 0
    while done < key.count {
      let count = key.withUnsafeBytes { systemWrite(descriptor, $0.baseAddress! + done, $0.count - done) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else {
        unlink(path)
        throw KeyFileProblem.unreadable(count < 0 ? errno : EIO)
      }
      done += count
    }
    guard fsync(descriptor) == 0 else { throw KeyFileProblem.unreadable(errno) }
  }

  static func ownGroups() -> Set<UInt32> {
    var groups: Set<UInt32> = [UInt32(getegid())]
    let count = getgroups(0, nil)
    if count > 0 {
      var list = [gid_t](repeating: 0, count: Int(count))
      let found = getgroups(count, &list)
      if found > 0 { groups.formUnion(list.prefix(Int(found)).map { UInt32($0) }) }
    }
    return groups
  }
}

// The type's own `read` would hide the system's.
private func systemRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int {
  #if canImport(Glibc)
  Glibc.read(descriptor, buffer, count)
  #else
  Darwin.read(descriptor, buffer, count)
  #endif
}

private func systemWrite(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
  #if canImport(Glibc)
  Glibc.write(descriptor, buffer, count)
  #else
  Darwin.write(descriptor, buffer, count)
  #endif
}
