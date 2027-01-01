#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// A move of a transfer's files to another folder, maybe under another name. It's noted in the library before anything
/// is moved, so that an app that's closed in the middle finishes it or knows that nothing happened.
///
/// On the same disk the file or folder is renamed, which happens at once or not at all. Between disks it's copied under
/// a hidden name first, made durable, and only then given its name, so a complete copy is the only thing that ever has
/// that name; the original is removed after that.
struct Relocation: Codable, Sendable, Hashable {
  var id: String
  var from: String
  var name: String
  var to: String
  var newName: String
  /// The hidden name of a copy between disks, beside where it goes.
  var work: String
  /// Nothing of it was on the disk when the move began, so what has its name at the new place wasn't moved there by Swirl:
  /// files the person moved by hand, or someone else's. Its check finds out, as when it's added. Nil in earlier notes.
  var hadNothing: Bool?

  var source: URL { URL(filePath: from, directoryHint: .isDirectory).appending(path: name) }
  var target: URL { URL(filePath: to, directoryHint: .isDirectory).appending(path: newName) }
  var workURL: URL { URL(filePath: to, directoryHint: .isDirectory).appending(path: work) }

  init(id: TorrentID, from: URL, name: String, to: URL, newName: String) {
    self.id = id.rawValue
    self.from = from.path
    self.name = name
    self.to = to.path
    self.newName = newName
    // At most 64 bytes of the name, so that the hidden one stays within the 255 bytes a name may have on every disk.
    work = ".\(String(decoding: newName.utf8.prefix(64), as: UTF8.self)).swirl-moving-\(id.rawValue.prefix(12))"
  }

  /// Whether this changes anything at all.
  var isNeeded: Bool { URL(filePath: from).standardizedFileURL != URL(filePath: to).standardizedFileURL || name != newName }

  /// Moves the files. Throws if the place is taken, and then nothing changed.
  func perform() throws {
    // A test that makes the app crash in the middle copies the folders between these steps, never during one (CrashPoints.swift).
    let hold = CrashPoints.writing(at: to)
    defer { hold?.end() }
    let fm = FileManager.default
    try fm.createDirectory(at: URL(filePath: to, directoryHint: .isDirectory), withIntermediateDirectories: true)
    guard Self.exists(source) else { return }
    // Changing only capital letters is the same file on most disks. On a disk that tells them apart, another file with
    // that name stays where it is.
    let isSame = source.path.lowercased() == target.path.lowercased() && (!Self.exists(target) || Self.isSameItem(source, target))
    if !isSame, Self.exists(target) { throw StorageError.nameTaken(target) }
    // Tests on a single disk can have it copied as between two.
    let isAnotherDisk = !isSame && CrashPoints.isAnotherDisk(to)
    if !isAnotherDisk, rename(source.path, target.path) == 0 { return }
    guard isAnotherDisk || errno == EXDEV else { throw StorageError.io(String(cString: strerror(errno)), path: source.path) }
    if Self.exists(workURL) { try fm.removeItem(at: workURL) }
    do {
      // Links are copied as links, and not followed. The copy is on the disk and was read back and compared with the
      // original before it gets its name (VerifiedCopy.swift), and that name is on the disk before the original goes.
      try VerifiedCopy.copy(source, to: workURL)
      CrashPoints.reach(.moveCopied, at: to)
      try fm.moveItem(at: workURL, to: target)
      VerifiedCopy.syncFolder(target.deletingLastPathComponent())
    } catch {
      try? fm.removeItem(at: workURL)
      throw error
    }
    CrashPoints.reach(.moveNamed, at: to)
    // The copy is complete and has its name. Should removing the original fail halfway, what's left is removed after
    // the next start, when the library already knows the new place.
    try? fm.removeItem(at: source)
    CrashPoints.reach(.moveOriginalRemoved, at: to)
  }

  enum Outcome: Equatable {
    /// The files are still where they were, or never were anywhere.
    case notMoved
    /// They're at the new place.
    case moved
  }

  /// Finishes or forgets a move that an interruption stopped.
  /// - Parameter isRecorded: The library already has the new place.
  func recover(isRecorded: Bool) -> Outcome {
    let fm = FileManager.default
    // A copy that didn't finish never got its name.
    if Self.exists(workURL) { try? fm.removeItem(at: workURL) }
    let atSource = Self.exists(source), atTarget = Self.exists(target)
    if isRecorded {
      // What's left of the original, if the copy that has its name is as large.
      if atSource, atTarget, source.path.lowercased() != target.path.lowercased(), Self.size(of: source) == Self.size(of: target) {
        try? fm.removeItem(at: source)
      }
      return .moved
    }
    guard atTarget else { return .notMoved }
    guard atSource, source.path.lowercased() != target.path.lowercased() else { return .moved }
    // Both are there: the copy was complete, as only a complete one gets its name, and the original wasn't removed yet.
    // Should their sizes differ, the one at the new place isn't this one's, and nothing is touched.
    guard Self.size(of: source) == Self.size(of: target) else { return .notMoved }
    try? fm.removeItem(at: source)
    return .moved
  }

  /// Without following a link.
  static func exists(_ url: URL) -> Bool {
    var details = stat()
    return lstat(url.path, &details) == 0
  }

  /// Whether both are the same file or folder on the disk, as "Film" and "film" are where capital letters don't count.
  static func isSameItem(_ first: URL, _ second: URL) -> Bool {
    var one = stat(), other = stat()
    guard lstat(first.path, &one) == 0, lstat(second.path, &other) == 0 else { return false }
    return one.st_dev == other.st_dev && one.st_ino == other.st_ino
  }

  /// Of everything in a folder, or of a file.
  static func size(of url: URL) -> Int64 {
    let fm = FileManager.default
    var isFolder: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { return -1 }
    func length(_ path: String) -> Int64 { ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0 }
    guard isFolder.boolValue else { return length(url.path) }
    var total: Int64 = 0
    for path in fm.enumerator(atPath: url.path)?.allObjects as? [String] ?? [] {
      let full = url.appending(path: path).path
      if (try? fm.attributesOfItem(atPath: full))?[.type] as? FileAttributeType == .typeRegular { total += length(full) }
    }
    return total
  }

  /// Puts everything that was copied on the disk before the original goes.
  static func makeDurable(_ url: URL) throws {
    let fm = FileManager.default
    var paths = [url.path]
    var isFolder: ObjCBool = false
    if fm.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
      for path in fm.enumerator(atPath: url.path)?.allObjects as? [String] ?? [] { paths.append(url.appending(path: path).path) }
    }
    for path in paths {
      let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      // Links and what can't be opened have nothing to write.
      guard fd >= 0 else { continue }
      defer { close(fd) }
      while fsync(fd) == -1 {
        if errno == EINTR { continue }
        // Folders on some disks can't be synced, which is no reason to stop.
        if errno == EINVAL || errno == EISDIR { break }
        throw StorageError.io(String(cString: strerror(errno)), path: path)
      }
    }
    #if canImport(Darwin)
    // `fsync` only reaches the drive, which may keep it in its own memory a while.
    let folder = open(URL(filePath: url.path).deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
    if folder >= 0 {
      _ = fcntl(folder, F_FULLFSYNC)
      close(folder)
    }
    #endif
  }
}
