#if os(Android)
import Android
import Crypto
#elseif os(Linux)
import Crypto
import Glibc
#else
import CryptoKit
import Darwin
#endif
import Foundation

/// Copies a file or a folder to another drive so that nothing is lost on the way. What's read from the original is hashed
/// while it's written, every copied file is put on the disk, and then each one is read back from the drive and compared
/// with its original by size and hash, before anything else happens to it. Links are copied as links and never followed,
/// and nothing that's there already is replaced. `Relocation` gives the copy its name only after all of that, and deletes
/// the original only once that name is on the disk too.
enum VerifiedCopy {
  /// Where a copy is, for tests that make it fail there.
  enum Stage: Sendable, Equatable {
    /// Before a part of a file is written: its name and how much of it was written.
    case writing(String, Int64)
    /// Before a file is read back.
    case checking(String)
  }

  struct Mismatch: Error, LocalizedError {
    var name: String
    var errorDescription: String? { String(localized: "The copy of “\(name)” wasn’t the same as the original, so the original was kept.") }
  }

  struct Changed: Error, LocalizedError {
    var name: String
    var errorDescription: String? { String(localized: "“\(name)” changed while it was being copied, so the original was kept.") }
  }

  struct NoRoom: Error, LocalizedError {
    var drive: String
    var missing: Int64
    var errorDescription: String? {
      String(localized: "There isn’t enough room on “\(drive)”. \(ByteCountFormatter.string(fromByteCount: missing, countStyle: .file)) more is needed.")
    }
  }

  static let chunk = 1 << 20

  /// - Parameter fault: Called at every stage, for tests. What it throws stops the copy there.
  static func copy(_ source: URL, to target: URL, fault: ((Stage) throws -> Void)? = nil) throws {
    // Whether it fits, before anything is written.
    let size = Relocation.size(of: source)
    if let space = DriveSpace.of(target.deletingLastPathComponent()), size > space.free { throw NoRoom(drive: space.name, missing: size - space.free) }
    var files: [(url: URL, size: Int64, hash: Data)] = []
    var folders: [URL] = []
    try copyTree(source, target, files: &files, folders: &folders, fault: fault)
    // Folders last, the innermost first, once everything in them is there.
    for folder in folders.reversed() { syncFolder(folder) }
    syncFolder(target.deletingLastPathComponent())
    for file in files { try check(file.url, size: file.size, hash: file.hash, fault: fault) }
  }

  /// Puts a folder's entries on the disk: names that were made, changed or removed in it.
  static func syncFolder(_ url: URL) {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return }
    defer { close(fd) }
    #if os(Android) || os(Linux)
    _ = fsync(fd)
    #else
    // `fsync` only reaches the drive, which may keep it in its own memory a while.
    if fcntl(fd, F_FULLFSYNC) == -1 { _ = fsync(fd) }
    #endif
  }

  // MARK: Inside

  private static func copyTree(_ from: URL, _ to: URL, files: inout [(url: URL, size: Int64, hash: Data)], folders: inout [URL], fault: ((Stage) throws -> Void)?)
    throws
  {
    var details = stat()
    guard lstat(from.path, &details) == 0 else { throw problem(errno, from) }
    switch details.st_mode & 0o170000 {
    case 0o040000:
      // Whatever the original's folder allows, Swirl has to be able to fill it.
      guard mkdir(to.path, (details.st_mode & 0o7777) | 0o700) == 0 else { throw problem(errno, to) }
      folders.append(to)
      for name in try FileManager.default.contentsOfDirectory(atPath: from.path).sorted() {
        try copyTree(from.appending(path: name), to.appending(path: name), files: &files, folders: &folders, fault: fault)
      }
    case 0o100000:
      let (size, hash) = try copyFile(from, to, mode: (details.st_mode & 0o7777) | 0o600, fault: fault)
      files.append((to, size, hash))
    case 0o120000:
      let destination = try FileManager.default.destinationOfSymbolicLink(atPath: from.path)
      try FileManager.default.createSymbolicLink(atPath: to.path, withDestinationPath: destination)
    default:
      // Pipes and devices are nothing a download has.
      break
    }
  }

  private static func copyFile(_ from: URL, _ to: URL, mode: mode_t, fault: ((Stage) throws -> Void)?) throws -> (Int64, Data) {
    let input = open(from.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { throw problem(errno, from) }
    defer { close(input) }
    let output = open(to.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard output >= 0 else { throw problem(errno, to) }
    defer { close(output) }
    #if canImport(Darwin)
    // What's written isn't kept in memory, so that reading it back afterwards comes from the drive.
    _ = fcntl(output, F_NOCACHE, 1)
    #endif
    var before = stat()
    guard fstat(input, &before) == 0 else { throw problem(errno, from) }
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 1 << 14)
    defer { buffer.deallocate() }
    var hasher = SHA256()
    var total: Int64 = 0
    while true {
      let count = read(input, buffer.baseAddress!, chunk)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw problem(errno, from) }
      if count == 0 { break }
      try fault?(.writing(to.lastPathComponent, total))
      let part = UnsafeRawBufferPointer(rebasing: buffer[..<count])
      hasher.update(bufferPointer: part)
      try writeAll(output, part, at: total, to)
      total += Int64(count)
    }
    var after = stat()
    guard fstat(input, &after) == 0, after.st_size == before.st_size, Int64(after.st_size) == total, same(modified(after), modified(before)) else {
      throw Changed(name: from.lastPathComponent)
    }
    // The original's dates go along, which media libraries sort by.
    let times = [accessed(before), modified(before)]
    _ = times.withUnsafeBufferPointer { futimens(output, $0.baseAddress) }
    while fsync(output) == -1 {
      if errno == EINTR { continue }
      throw problem(errno, to)
    }
    return (total, Data(hasher.finalize()))
  }

  /// Reads a copy back from the drive and compares it with what was read from its original.
  private static func check(_ url: URL, size: Int64, hash: Data, fault: ((Stage) throws -> Void)?) throws {
    try fault?(.checking(url.lastPathComponent))
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw problem(errno, url) }
    defer { close(fd) }
    #if os(Android) || os(Linux)
    // What's in memory of it goes, so that it's read from the drive.
    let dontNeed: Int32 = 4
    _ = posix_fadvise(fd, 0, 0, dontNeed)
    #else
    _ = fcntl(fd, F_NOCACHE, 1)
    #endif
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 1 << 14)
    defer { buffer.deallocate() }
    var hasher = SHA256()
    var total: Int64 = 0
    while true {
      let count = read(fd, buffer.baseAddress!, chunk)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw problem(errno, url) }
      if count == 0 { break }
      hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
      total += Int64(count)
    }
    guard total == size, Data(hasher.finalize()) == hash else { throw Mismatch(name: url.lastPathComponent) }
  }

  private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, at offset: Int64, _ url: URL) throws {
    var done = 0
    while done < bytes.count {
      let count = pwrite(fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw problem(count == 0 ? ENOSPC : errno, url) }
      done += count
    }
  }

  private static func problem(_ code: Int32, _ url: URL) -> StorageError { .io(String(cString: strerror(code)), path: url.path) }

  private static func modified(_ details: stat) -> timespec {
    #if canImport(Darwin)
    return details.st_mtimespec
    #else
    return details.st_mtim
    #endif
  }

  private static func same(_ a: timespec, _ b: timespec) -> Bool { a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec }

  private static func accessed(_ details: stat) -> timespec {
    #if canImport(Darwin)
    return details.st_atimespec
    #else
    return details.st_atim
    #endif
  }
}
