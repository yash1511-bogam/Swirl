#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation

/// The ending that a transfer's files have while they aren't complete, such as ".part", and which of them have it now.
/// A transfer keeps the ending it was added with (`ResumeState.partEnding`), so that its files are always found.
struct PartEndings: Sendable {
  let ending: String?
  /// Whether a file is under its unfinished name, once that was looked up.
  var isPartial: [Int: Bool] = [:]

  init(_ ending: String? = nil) { self.ending = DiskSettings.cleanEnding(ending) }
}

/// What a transfer still needs on its drive, and how much room the drive has.
struct SpaceEstimate: Sendable, Hashable {
  var drive: UInt64
  var driveName: String
  var free: Int64
  /// What its wanted files still take where they aren't on the disk or set aside yet.
  var need: Int64
  /// After the drive said it was full, what has to be free before the transfer tries again.
  var mustExceed: Int64 = 0
}

/// How far reserving space got.
enum ReservationStep: Sendable, Equatable {
  case done
  /// Zeros are still being written, and how much of all of it is there.
  case more(Double)
  /// The drive can't set space aside, such as an exFAT one. Files grow as they download there.
  case unsupported
}

extension DiskStorage {
  private static let zeroPart = [UInt8](repeating: 0, count: 1 << 20)

  // MARK: Endings

  /// The names that lead to a file from the torrent's folder as they are on disk: with the ending while it isn't complete.
  func diskPath(_ index: Int) -> [String] {
    guard isPartial(index), let ending = endings.ending, let last = relativePaths[index].last else { return relativePaths[index] }
    var path = relativePaths[index]
    path[path.count - 1] = last + ending
    return path
  }

  /// Whether a file has its unfinished name. That name wins if it's there, so that a complete file whose ending couldn't go
  /// yet, because something else has the name, keeps it until it can. Empty files never have it.
  func isPartial(_ index: Int) -> Bool {
    guard endings.ending != nil, layout.files.indices.contains(index), layout.files[index].length > 0, !layout.files[index].isPadding else { return false }
    if let known = endings.isPartial[index] { return known }
    let own = logicalURL(index)
    let partial = Relocation.exists(Self.adding(endings.ending, to: own)) || !Relocation.exists(own)
    endings.isPartial[index] = partial
    return partial
  }

  /// Where a file is once it's complete.
  func logicalURL(_ index: Int) -> URL {
    let base = isMultiFile ? saveDirectory.appending(path: torrentName, directoryHint: .isDirectory) : saveDirectory
    return relativePaths[index].reduce(base) { $0.appending(path: $1) }
  }

  /// The place the transfer takes, whatever its files are called while they aren't complete. Two transfers of the same
  /// name are kept apart by it (`Places`), and it gives a transfer its name.
  var placeURL: URL { isMultiFile ? contentURL : logicalURL(0) }

  /// A name as it is on disk, for a file that may have its unfinished name.
  func diskName(_ index: Int, _ name: String) -> String { isPartial(index) ? name + (endings.ending ?? "") : name }

  /// The name of a single file's content without the ending it has on disk while it isn't complete.
  func withoutEnding(_ name: String) -> String {
    guard !isMultiFile, isPartial(0), let ending = endings.ending, name.count > ending.count, name.hasSuffix(ending) else { return name }
    return String(name.dropLast(ending.count))
  }

  /// Whether something has a name, also with the ending of unfinished files.
  func isTaken(_ url: URL) -> Bool { Relocation.exists(url) || (endings.ending != nil && Relocation.exists(Self.adding(endings.ending, to: url))) }

  static func adding(_ ending: String?, to url: URL) -> URL {
    guard let ending else { return url }
    return url.deletingLastPathComponent().appending(path: url.lastPathComponent + ending)
  }

  /// Files that are complete in what was recorded lose their ending. One whose name something else has keeps it, and is
  /// tried again the next time. Nothing is ever replaced.
  func removeEndings(complete have: Data?) {
    guard endings.ending != nil, let have, let pieces = Bitfield(bytes: have, count: layout.pieceCount) else { return }
    for index in layout.files.indices where isPartial(index) {
      guard let range = layout.pieceRange(ofFile: index), range.allSatisfy({ pieces[$0] }) else { continue }
      let from = fileURL(index), to = logicalURL(index)
      guard !crossesLink(index), Relocation.exists(from), !Relocation.exists(to) else { continue }
      // An open descriptor stays with the file under its new name.
      if Self.renameExclusively(from, to) { endings.isPartial[index] = false }
    }
  }

  static func renameExclusively(_ from: URL, _ to: URL) -> Bool {
    #if os(Android)
    // Android's rename that refuses to replace needs a later version than Swirl does, so the name is looked at first, as
    // everywhere else in Swirl.
    guard !Relocation.exists(to) else { return false }
    return rename(from.path, to.path) == 0
    #elseif os(Linux)
    return swirl_rename_exclusive(from.path, to.path) == 0
    #else
    return renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0
    #endif
  }

  // MARK: Room on the drive

  /// The drive's id, which tells transfers on the same drive.
  var drive: UInt64 { executor.drive.id }

  /// What the wanted files still take on the drive where they aren't on the disk or set aside yet, and how much room the
  /// drive has. Nil if the drive can't be asked, such as one that isn't connected.
  func spaceEstimate(wanted: Set<Int>) -> SpaceEstimate? {
    guard let space = executor.scheduler.space(for: saveDirectory) else { return nil }
    var need: Int64 = 0
    for index in wanted where layout.files.indices.contains(index) && !layout.files[index].isPadding && layout.files[index].length > 0 {
      let length = layout.files[index].length
      var details = stat()
      // Links aren't followed: what's behind one isn't this transfer's room.
      let isFile = lstat(fileURL(index).path, &details) == 0 && details.st_mode & 0o170000 == 0o100000
      let allocated = isFile ? Int64(details.st_blocks) * 512 : 0
      need += max(length - min(allocated, length), 0)
    }
    return SpaceEstimate(drive: drive, driveName: space.name, free: space.free, need: need)
  }

  /// Forgets what the drive said about its room, after much was written or set aside.
  func spaceChanged() { executor.scheduler.spaceChanged(for: saveDirectory) }

  /// How much room the drive has now, asked at most every two seconds.
  func freeSpace() -> DriveSpace? { executor.scheduler.space(for: saveDirectory) }

  // MARK: Reserving space

  /// Sets the rest of the files' space aside the quick way: the drive is told, and nothing is written. Files whose space is
  /// there already are left alone.
  /// - Throws: `DiskFull` where there isn't room for them.
  func reserveQuickly(_ files: [Int]) throws -> ReservationStep {
    for index in files where layout.files.indices.contains(index) && layout.files[index].length > 0 && !layout.files[index].isPadding {
      let length = layout.files[index].length
      let fd = try descriptor(for: index, writable: true)
      var details = stat()
      guard fstat(fd, &details) == 0 else { continue }
      let allocated = Int64(details.st_blocks) * 512
      guard allocated < length else { continue }
      let code = Self.preallocate(fd, length: length, allocated: allocated, size: Int64(details.st_size))
      if code == ENOSPC || code == EDQUOT { throw DiskFull(drive: DriveSpace.of(saveDirectory)?.name ?? saveDirectory.lastPathComponent) }
      // A drive that can't do it for one file can't for the others either.
      if code != 0 { return .unsupported }
      hasNewData = true
    }
    return .done
  }

  /// Writes zeros from where files end up to their length, a part at a time, so that others on the drive get their turns in
  /// between. Nothing of the transfer is downloaded meanwhile, so zeros never land where its data is.
  /// - Parameter budget: How much is written in one call at most.
  /// - Throws: `DiskFull` where there isn't room, and other errors of writing.
  func reserveFully(_ files: [Int], budget: Int = 64 << 20) throws -> ReservationStep {
    var left = budget
    var total: Int64 = 0, done: Int64 = 0
    for index in files where layout.files.indices.contains(index) && layout.files[index].length > 0 && !layout.files[index].isPadding {
      let length = layout.files[index].length
      total += length
      let fd = try descriptor(for: index, writable: true)
      var details = stat()
      guard fstat(fd, &details) == 0 else { continue }
      var size = Int64(details.st_size)
      try Self.zeroPart.withUnsafeBytes { zeros in
        while size < length, left > 0 {
          let count = Int(min(Int64(zeros.count), length - size, Int64(left)))
          try writeAll(fd, UnsafeRawBufferPointer(rebasing: zeros[..<count]), at: size, file: index)
          size += Int64(count)
          left -= count
          hasNewData = true
        }
      }
      done += min(size, length)
    }
    return left > 0 ? .done : .more(Double(done) / Double(max(total, 1)))
  }

  /// Asks the drive for the rest of a file's space without writing it.
  /// - Returns: 0 if that worked, or the error.
  static func preallocate(_ fd: Int32, length: Int64, allocated: Int64, size: Int64) -> Int32 {
    #if os(Android) || os(Linux)
    // The length stays as it is, so that what was written can still be told by it after an interruption.
    let keepsSize: Int32 = 0x01
    while allocate(fd, keepsSize, 0, off_t(length)) == -1 {
      if errno == EINTR { continue }
      return errno
    }
    return 0
    #else
    var store = fstore_t(
      fst_flags: UInt32(F_ALLOCATECONTIG | F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: off_t(length - allocated), fst_bytesalloc: 0)
    if fcntl(fd, F_PREALLOCATE, &store) == -1 {
      // Not in one piece, then in several.
      store.fst_flags = UInt32(F_ALLOCATEALL)
      if fcntl(fd, F_PREALLOCATE, &store) == -1 { return errno }
    }
    // What's set aside past a file's end can go when it's closed, so the file gets its length.
    if size < length, ftruncate(fd, off_t(length)) == -1 { return errno }
    return 0
    #endif
  }
}

#if os(Android) || os(Linux)
/// `fallocate`, which glibc only declares for programs that ask for GNU's additions.
private func allocate(_ fd: Int32, _ mode: Int32, _ offset: off_t, _ length: off_t) -> Int32 {
  #if os(Android)
  return fallocate(fd, mode, offset, length)
  #else
  return swirl_fallocate(fd, mode, offset, length)
  #endif
}
#endif
