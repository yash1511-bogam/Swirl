#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Synchronization

/// A file that's being downloaded, in the folder it ends up in, under a name that says it isn't finished. Several
/// connections write to it at once, each at its own place. Nothing that's already there is ever replaced: not when it's
/// made, and not when it gets its final name.
final class PartFile: Sendable {
  /// What an unfinished file's name ends with.
  static let ending = "part"

  /// The destination, and the path inside it with the part file's name last.
  let folder: URL
  let path: [String]
  private let descriptors: Mutex<(folder: Int32, file: Int32)>

  private init(folder: URL, path: [String], folderDescriptor: Int32, fileDescriptor: Int32) {
    self.folder = folder
    self.path = path
    descriptors = Mutex((folderDescriptor, fileDescriptor))
  }

  deinit {
    let (folderDescriptor, fileDescriptor) = descriptors.withLock { $0 }
    if fileDescriptor >= 0 { close(fileDescriptor) }
    if folderDescriptor >= 0 { close(folderDescriptor) }
  }

  var url: URL { path.reduce(folder) { $0.appending(path: $1, directoryHint: .notDirectory) } }
  /// Where it is inside the destination, as the saved state keeps it.
  var relativePath: String { path.joined(separator: "/") }

  /// Makes a new part file for a download called `name`, which may lead into folders. A name that's taken, finished or not,
  /// gets a number, so the final file's name is free when it's made.
  static func create(in folder: URL, for name: [String]) throws -> (file: PartFile, finalName: String) {
    guard let wanted = name.last else { throw DownloadError.file(reason: String(cString: strerror(EINVAL))) }
    let (folderDescriptor, inside) = try openFolders(folder, name.dropLast(), creating: true)
    for number in 1..<10_000 {
      let final = DownloadNames.numbered(wanted, number)
      let part = DownloadNames.shortened(final + "." + ending)
      guard !exists(final, in: folderDescriptor) else { continue }
      let file = openat(folderDescriptor, part, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
      if file >= 0 {
        return (PartFile(folder: folder, path: inside + [part], folderDescriptor: folderDescriptor, fileDescriptor: file), final)
      }
      let code = errno
      if code == EEXIST { continue }
      close(folderDescriptor)
      throw failure(code)
    }
    close(folderDescriptor)
    throw DownloadError.file(reason: String(cString: strerror(EEXIST)))
  }

  /// Opens a part file that was made before, to go on with it. Nil if it isn't there any more.
  static func reopen(in folder: URL, path relative: String) -> PartFile? {
    let parts = relative.split(separator: "/").map(String.init)
    guard let last = parts.last, !parts.contains(".."), !parts.contains("."), last.hasSuffix("." + ending) else { return nil }
    guard let opened = try? openFolders(folder, parts.dropLast(), creating: false) else { return nil }
    let (folderDescriptor, inside) = opened
    let file = openat(folderDescriptor, last, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else {
      close(folderDescriptor)
      return nil
    }
    // Only a plain file of its own, not something that was put in its place.
    var details = stat()
    guard fstat(file, &details) == 0, details.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
      close(file)
      close(folderDescriptor)
      return nil
    }
    return PartFile(folder: folder, path: inside + [last], folderDescriptor: folderDescriptor, fileDescriptor: file)
  }

  /// Opens the folders a name leads through, without following links that could lead out of the destination.
  private static func openFolders(_ folder: URL, _ names: ArraySlice<String>, creating: Bool) throws -> (Int32, [String]) {
    if creating { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    // The person chose this folder, so it may be a link itself.
    var current = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard current >= 0 else { throw failure(errno) }
    var inside: [String] = []
    for name in names {
      if creating, mkdirat(current, name, 0o755) == -1, errno != EEXIST {
        let code = errno
        close(current)
        throw failure(code)
      }
      let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      let code = errno
      close(current)
      guard next >= 0 else { throw failure(code) }
      current = next
      inside.append(name)
    }
    return (current, inside)
  }

  private static func exists(_ name: String, in folder: Int32) -> Bool {
    var details = stat()
    return fstatat(folder, name, &details, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
  }

  /// What the system says, as one of DownloadKit's errors.
  static func failure(_ code: Int32) -> DownloadError {
    if code == ENOSPC || code == EDQUOT { return .diskFull }
    return .file(reason: String(cString: strerror(code)))
  }

  // MARK: Reading and writing

  func write(_ data: Data, at offset: Int64) throws {
    try descriptors.withLock { descriptors in
      guard descriptors.file >= 0 else { throw DownloadError.file(reason: String(cString: strerror(EBADF))) }
      var done = 0
      while done < data.count {
        let written = data.withUnsafeBytes { raw in
          pwrite(descriptors.file, raw.baseAddress! + done, data.count - done, off_t(offset + Int64(done)))
        }
        if written < 0 {
          if errno == EINTR { continue }
          throw Self.failure(errno)
        }
        if written == 0 { throw DownloadError.diskFull }
        done += written
      }
    }
  }

  /// Up to `count` bytes from `offset`, fewer at the end of the file.
  func read(_ count: Int, at offset: Int64) throws -> Data {
    try descriptors.withLock { descriptors in
      guard descriptors.file >= 0 else { throw DownloadError.file(reason: String(cString: strerror(EBADF))) }
      var data = Data(count: count)
      var done = 0
      while done < count {
        let read = data.withUnsafeMutableBytes { raw in
          pread(descriptors.file, raw.baseAddress! + done, count - done, off_t(offset + Int64(done)))
        }
        if read < 0 {
          if errno == EINTR { continue }
          throw Self.failure(errno)
        }
        if read == 0 { break }
        done += read
      }
      return done == count ? data : data.prefix(done)
    }
  }

  /// Hands everything written so far to the drive, so that saved progress never claims more than a power cut leaves.
  func sync() throws {
    try descriptors.withLock { descriptors in
      guard descriptors.file >= 0 else { return }
      while fsync(descriptors.file) == -1 {
        if errno == EINTR { continue }
        throw Self.failure(errno)
      }
    }
  }

  var length: Int64 {
    descriptors.withLock { descriptors in
      var details = stat()
      return descriptors.file >= 0 && fstat(descriptors.file, &details) == 0 ? Int64(details.st_size) : 0
    }
  }

  /// Cuts it to `size`, such as to nothing when the file changed on the server.
  func truncate(to size: Int64) throws {
    try descriptors.withLock { descriptors in
      guard descriptors.file >= 0, ftruncate(descriptors.file, off_t(size)) == 0 else { throw Self.failure(errno) }
    }
  }

  // MARK: Finishing

  /// Gives the finished file its name, or the first free one with a number, without replacing anything that appeared in the
  /// meantime. The part file is gone afterwards.
  func finish(as name: String) throws -> URL {
    let inside = path.dropLast().reduce(folder) { $0.appending(path: $1, directoryHint: .isDirectory) }
    let part = path[path.count - 1]
    return try descriptors.withLock { descriptors in
      guard descriptors.file >= 0, descriptors.folder >= 0 else { throw DownloadError.file(reason: String(cString: strerror(EBADF))) }
      while fsync(descriptors.file) == -1 {
        if errno == EINTR { continue }
        throw Self.failure(errno)
      }
      close(descriptors.file)
      descriptors.file = -1
      for number in 1..<10_000 {
        let final = DownloadNames.numbered(name, number)
        if try Self.move(part, to: final, in: descriptors.folder) { return inside.appending(path: final, directoryHint: .notDirectory) }
      }
      throw DownloadError.file(reason: String(cString: strerror(EEXIST)))
    }
  }

  /// Renames without replacing. False if `final` is taken.
  private static func move(_ part: String, to final: String, in folder: Int32) throws -> Bool {
    #if canImport(Darwin)
    if renameatx_np(folder, part, folder, final, UInt32(RENAME_EXCL)) == 0 { return true }
    let code = errno
    if code == EEXIST { return false }
    // Some file systems, such as those of memory cards, can't rename this way.
    guard code == ENOTSUP || code == EINVAL || code == ENOSYS else { throw failure(code) }
    #endif
    if linkat(folder, part, folder, final, 0) == 0 {
      unlinkat(folder, part, 0)
      return true
    }
    if errno == EEXIST { return false }
    // Without links, the name is taken first, so that whatever appears there meanwhile isn't replaced.
    let reserved = openat(folder, final, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    if reserved < 0 {
      let code = errno
      if code == EEXIST { return false }
      throw failure(code)
    }
    close(reserved)
    guard renameat(folder, part, folder, final) == 0 else {
      let code = errno
      unlinkat(folder, final, 0)
      throw failure(code)
    }
    return true
  }

  /// Removes the part file, such as when its download is removed or starts over.
  func remove() {
    let part = path[path.count - 1]
    descriptors.withLock { descriptors in
      if descriptors.file >= 0 {
        close(descriptors.file)
        descriptors.file = -1
      }
      if descriptors.folder >= 0 { unlinkat(descriptors.folder, part, 0) }
    }
  }

  /// The free space where a file is saved, as the system counts it for files people want to keep.
  static func freeSpace(in folder: URL) -> Int64? {
    #if os(Android) || os(Linux)
    var details = statvfs()
    guard statvfs(folder.path, &details) == 0 else { return nil }
    return Int64(details.f_bavail) * Int64(details.f_frsize)
    #else
    let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
    #endif
  }
}
