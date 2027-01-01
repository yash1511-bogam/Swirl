#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Synchronization

/// Reads and hashes a torrent's pieces for a check, beside the storage's actor, so that several pieces can be read at once.
///
/// It opens the files itself, read-only and by the same walk as the storage, which refuses links at every step. Its
/// descriptors tell the system not to keep what's read: a check reads everything once, and would otherwise push the other
/// apps' data out of the system's memory. On Apple's systems that's `F_NOCACHE`, with read-ahead on for drives that read in
/// order. On Android every part is dropped from the system's cache once it's hashed (`POSIX_FADV_DONTNEED`).
final class CheckReader: Sendable {
  struct Place: Sendable, Hashable {
    /// The folder the walk starts in, which may be a link itself, because the person chose it.
    var start: String
    /// The names from there, the file's own last.
    var steps: [String]
  }

  let info: TorrentInfo
  let layout: StorageLayout
  /// How much of a piece is read at once: what a check needs in memory, whatever the size of the piece.
  let chunk: Int
  /// Where each file was when the check began.
  let places: [Place]

  private struct Descriptor {
    /// -1 for a file that isn't there, so that it isn't looked for again with every piece.
    var fd: Int32
    var users = 0
    var used: UInt64 = 0
  }

  private struct Files {
    var open: [Int: Descriptor] = [:]
    var clock: UInt64 = 0
    var isClosed = false
  }

  private let files = Mutex(Files())
  /// How often each piece was read, for the tests.
  private let reads = Mutex<[Int: Int]>([:])
  /// How many files stay open at once. Pieces are read in order, so only a few are needed at a time.
  static let maxOpen = 16

  init(info: TorrentInfo, places: [Place]) {
    self.info = info
    layout = StorageLayout(info: info)
    self.places = places
    chunk = min(DiskStorage.checkChunk, max(info.pieceLength, Merkle.blockSize))
  }

  deinit { closeFiles() }

  /// How often each piece was read so far.
  var piecesRead: [Int: Int] { reads.withLock { $0 } }

  /// Reads a piece into `buffer`, a part at a time, and tells whether it's what the torrent says. False if part of it isn't
  /// on disk, or if `stop` came first.
  func verify(_ piece: Int, in buffer: CheckBuffer, stop: CheckStop) -> Bool {
    reads.withLock { $0[piece, default: 0] += 1 }
    guard var hasher = PieceHasher(info: info, piece: piece) else { return false }
    let size = hasher.size
    var offset = 0
    while offset < size {
      if stop.isSet { return false }
      let part = UnsafeMutableRawBufferPointer(rebasing: buffer.bytes[..<min(buffer.bytes.count, size - offset)])
      guard read(piece: piece, offset: offset, into: part) else { return false }
      hasher.update(bytes: UnsafeRawBufferPointer(part))
      offset += part.count
    }
    return hasher.finish() == true
  }

  /// Reads part of a piece. Padding reads as zeros. False if part of it isn't on disk.
  private func read(piece: Int, offset: Int, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
    var cursor = 0
    for slice in layout.slices(piece: piece, offset: offset, length: buffer.count) {
      let target = buffer.baseAddress! + cursor
      cursor += slice.length
      if slice.isPadding {
        _ = memset(target, 0, slice.length)
        continue
      }
      guard let fd = acquire(slice.fileIndex) else { return false }
      defer { release(slice.fileIndex) }
      var done = 0
      while done < slice.length {
        let count = pread(fd, target + done, slice.length - done, off_t(slice.fileOffset) + off_t(done))
        if count < 0, errno == EINTR { continue }
        // Shorter than it has to be: the rest was never written.
        guard count > 0 else { return false }
        done += count
      }
      #if os(Android) || os(Linux)
      // What was hashed isn't needed again, by this check or anyone else.
      _ = posix_fadvise(fd, off_t(slice.fileOffset), off_t(slice.length), POSIX_FADV_DONTNEED)
      #endif
    }
    return cursor == buffer.count
  }

  /// The descriptor of a file, opened on first use. Nil if the file isn't there or can't be opened.
  private func acquire(_ file: Int) -> Int32? {
    let known: Int32?? = files.withLock { f in
      guard !f.isClosed else { return .some(nil) }
      guard var entry = f.open[file] else { return .none }
      guard entry.fd >= 0 else { return .some(nil) }
      f.clock += 1
      entry.users += 1
      entry.used = f.clock
      f.open[file] = entry
      return .some(entry.fd)
    }
    if let known { return known }
    // Opening takes a few steps, so it's done outside the lock. Whoever comes first keeps theirs.
    let fd = places.indices.contains(file) ? Self.openForReading(places[file]) : -1
    let (result, unused) = files.withLock { f -> (Int32?, [Int32]) in
      var unused: [Int32] = []
      if f.isClosed {
        if fd >= 0 { unused.append(fd) }
        return (nil, unused)
      }
      f.clock += 1
      if var existing = f.open[file] {
        if fd >= 0 { unused.append(fd) }
        guard existing.fd >= 0 else { return (nil, unused) }
        existing.users += 1
        existing.used = f.clock
        f.open[file] = existing
        return (existing.fd, unused)
      }
      f.open[file] = Descriptor(fd: fd, users: fd >= 0 ? 1 : 0, used: f.clock)
      // Those used longest ago that nobody reads from close, so that a torrent of many files doesn't run out of them.
      let real = f.open.filter { $0.value.fd >= 0 }
      if real.count > Self.maxOpen {
        for (index, entry) in real.sorted(by: { $0.value.used < $1.value.used }).prefix(real.count - Self.maxOpen) where entry.users == 0 {
          unused.append(entry.fd)
          f.open[index] = nil
        }
      }
      return (fd >= 0 ? fd : nil, unused)
    }
    for one in unused { close(one) }
    return result
  }

  private func release(_ file: Int) {
    let stale = files.withLock { f -> Int32? in
      guard var entry = f.open[file] else { return nil }
      entry.users = max(entry.users - 1, 0)
      if f.isClosed, entry.users == 0 {
        f.open[file] = nil
        return entry.fd >= 0 ? entry.fd : nil
      }
      f.open[file] = entry
      return nil
    }
    if let stale { close(stale) }
  }

  /// Closes every file, once nothing reads anymore. It can't be used afterwards.
  func closeFiles() {
    let idle = files.withLock { f -> [Int32] in
      f.isClosed = true
      let idle = f.open.filter { $0.value.users == 0 }
      for index in idle.keys { f.open[index] = nil }
      return idle.values.map(\.fd).filter { $0 >= 0 }
    }
    for fd in idle { close(fd) }
  }

  /// Opens a file by going from folder to folder, refusing links at each step, like `DiskStorage` does for its own reads
  /// and writes. -1 if it can't.
  static func openForReading(_ place: Place) -> Int32 {
    guard let name = place.steps.last else { return -1 }
    #if os(Android)
    let passing = O_PATH | O_DIRECTORY | O_CLOEXEC
    #else
    let passing = O_RDONLY | O_DIRECTORY | O_CLOEXEC
    #endif
    var folder = open(place.start, passing)
    guard folder >= 0 else { return -1 }
    for step in place.steps.dropLast() {
      let next = openat(folder, step, passing | O_NOFOLLOW)
      close(folder)
      guard next >= 0 else { return -1 }
      folder = next
    }
    let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    close(folder)
    guard fd >= 0 else { return -1 }
    #if os(Android) || os(Linux)
    _ = posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL)
    #else
    _ = fcntl(fd, F_NOCACHE, 1)
    _ = fcntl(fd, F_RDAHEAD, 1)
    #endif
    return fd
  }
}

/// What checks need from a torrent's storage: where its files are, what they looked like at the last safe point, and which
/// pieces may have arrived after it.
extension DiskStorage {
  /// A reader for a check, with where every file is now.
  func checkReader(info: TorrentInfo) -> CheckReader { CheckReader(info: info, places: checkPlaces()) }

  /// Where every file is now, for reading beside this actor.
  func checkPlaces() -> [CheckReader.Place] {
    let root = saveDirectory.pathComponents
    return layout.files.indices.map { index -> CheckReader.Place in
      let url = fileURL(index), parts = url.pathComponents
      if parts.count > root.count, Array(parts.prefix(root.count)) == root {
        return CheckReader.Place(start: saveDirectory.path, steps: Array(parts.dropFirst(root.count)))
      }
      // Somewhere else the storage keeps it, such as a folder for unfinished downloads.
      return CheckReader.Place(start: url.deletingLastPathComponent().path, steps: [url.lastPathComponent])
    }
  }

  /// What the files that can still change look like now: those with a piece that isn't verified yet. Files that changed
  /// shortly before `settled`, the moment the progress to be saved was taken, aren't noted, and nor are those beyond
  /// `FileStamps.most`: after a crash they're read as before.
  func stamps(have: Bitfield, settled: Date) -> FileStamps {
    var stamps = FileStamps()
    var looked = 0
    let limit = settled.timeIntervalSince1970 - FileStamps.settling
    for index in layout.files.indices where !layout.files[index].isPadding && layout.files[index].length > 0 {
      guard looked < FileStamps.most, let range = layout.pieceRange(ofFile: index), range.contains(where: { !have[$0] }) else { continue }
      looked += 1
      guard let stamp = Self.stamp(of: fileURL(index).path), Double(stamp.seconds) + Double(stamp.nanoseconds) / 1e9 < limit else { continue }
      stamps.files[index] = stamp
    }
    return stamps
  }

  /// A file's size and the time it was last changed, as the file system says. Nil if it isn't there.
  static func stamp(of path: String) -> FileStamp? {
    var details = stat()
    guard lstat(path, &details) == 0 else { return nil }
    #if os(Android) || os(Linux)
    let time = details.st_mtim
    #else
    let time = details.st_mtimespec
    #endif
    return FileStamp(size: Int64(details.st_size), seconds: Int64(time.tv_sec), nanoseconds: Int64(time.tv_nsec))
  }

  /// The files whose content may be different from when `stamps` were taken: those that weren't noted, and those whose
  /// size or time of change isn't the same now.
  func changedFiles(since stamps: FileStamps?) -> Set<Int> {
    var changed = Set<Int>()
    for index in layout.files.indices where !layout.files[index].isPadding && layout.files[index].length > 0 {
      if let old = stamps?.files[index], let now = Self.stamp(of: fileURL(index).path), now == old { continue }
      changed.insert(index)
    }
    return changed
  }

  /// What a check after an interruption reads: pieces that aren't verified, whose files are long enough to hold them, and
  /// that are in a file which changed since the last safe point. Everything else looks as it did then, when it was known.
  func recoveryCandidates(have: Bitfield, stamps: FileStamps?) -> Bitfield {
    let changed = changedFiles(since: stamps)
    let sizes = layout.files.indices.map { index -> Int64 in
      guard !layout.files[index].isPadding else { return .max }
      return Self.stamp(of: fileURL(index).path)?.size ?? -1
    }
    var wanted = Bitfield(count: layout.pieceCount)
    for piece in 0..<layout.pieceCount where !have[piece] {
      let slices = layout.slices(piece: piece)
      guard slices.contains(where: { !$0.isPadding && changed.contains($0.fileIndex) }) else { continue }
      if slices.allSatisfy({ $0.isPadding || sizes[$0.fileIndex] >= $0.fileOffset + Int64($0.length) }) { wanted[piece] = true }
    }
    return wanted
  }
}
