#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// The drive has no room left for what arrived.
struct DiskFull: Error, LocalizedError, Sendable {
  /// The drive's name.
  var drive: String

  var errorDescription: String? { String(localized: "There’s no room left on “\(drive)”.") }
}

/// Writing failed. What waited in memory for the pieces in `lost` couldn't be written and is gone, so the controller asks
/// for those pieces again from their start (`PiecePicker.forget`). None of them was checked, so nothing that counted is lost.
struct DiskWriteFailure: Error, LocalizedError, Sendable {
  var underlying: any Error
  var lost: [Int]

  var isFull: Bool { underlying is DiskFull }
  var errorDescription: String? { (underlying as? LocalizedError)?.errorDescription ?? underlying.localizedDescription }
}

/// What waits to be written for one storage, and the check of each piece while its bytes arrive.
///
/// Blocks wait in memory, counted in the transfer's account, until their neighbours join them or their piece is complete,
/// and are then written together. Each piece's bytes go into a `PieceHasher` in their order as they arrive, so a complete
/// piece needn't be read again to be checked. A block that comes before the ones ahead of it waits for them; if it had to
/// be written first, the rest of the piece is read back when it's checked. A piece is only checked once all of it is on
/// the disk, so what passes is what peers and players read, and `flush` writes everything that waits before it syncs, so
/// progress never counts anything that isn't on the disk.
struct PendingWrites {
  struct Block {
    var data: Data
    var hold: MemoryHold?
  }

  struct Piece {
    /// Blocks that wait to be written, by where they start in the piece.
    var blocks: [Int: Block] = [:]
    /// Every part of the piece that arrived, written or not, as ranges that don't touch, in order.
    var arrived: [Range<Int>] = []
    var hasher: PieceHasher?
    /// How much of the piece the hasher has, from its start.
    var hashed = 0
    /// Something arrived again for a part that was hashed already, so only the disk can tell now.
    var isStale = false
    /// What waits of it, in bytes.
    var waiting = 0
  }

  var pieces: [Int: Piece] = [:]
  /// Everything that waits, in bytes.
  var waiting = 0
  /// What the pieces are checked against, once the controller said.
  var info: TorrentInfo?
  var memory: TransferMemory?
  var isRotational = false
  /// Pieces whose waiting blocks couldn't be written, and why the last time failed, until the controller asks.
  var lost: Set<Int> = []
  /// The same pieces until they pass a check, so that one that fails because of it blames no peer.
  var dropped: Set<Int> = []
  var problem: (any Error)?
  /// Where neighbours are put together before they're written, kept for the next time.
  var scratch = Data()
  var faults = DiskFaults()
  /// How often something was written, and how many pieces were checked from memory or partly read back.
  var writes = 0
  var checkedInMemory = 0
  var readBack = 0

  /// Neighbours are written together once there are this many bytes of them, or their piece is complete. Drives that spin
  /// collect more, because every write costs them a seek.
  var runSize: Int { isRotational ? 4 << 20 : 1 << 20 }
  /// The most one storage keeps waiting. The memory budget can make it less.
  var limit: Int { isRotational ? 64 << 20 : 32 << 20 }
}

extension PendingWrites.Piece {
  mutating func add(_ range: Range<Int>) {
    var merged = range
    var kept: [Range<Int>] = []
    for part in arrived {
      if part.upperBound < merged.lowerBound || part.lowerBound > merged.upperBound {
        kept.append(part)
      } else {
        merged = min(part.lowerBound, merged.lowerBound)..<max(part.upperBound, merged.upperBound)
      }
    }
    kept.append(merged)
    arrived = kept.sorted { $0.lowerBound < $1.lowerBound }
  }

  func isComplete(_ size: Int) -> Bool { arrived.count == 1 && arrived[0] == 0..<size }
}

/// Problems that tests make happen, as a full drive or one that became read-only would.
struct DiskFaults: Sendable {
  /// Writing fails as on a full drive once this many more bytes were written.
  var fullAfter: Int?
  var isReadOnly = false

  /// The error that writing `count` more bytes meets now, if any.
  mutating func failure(count: Int) -> Int32? {
    if isReadOnly { return EROFS }
    guard let left = fullAfter else { return nil }
    guard left >= count else {
      fullAfter = 0
      return ENOSPC
    }
    fullAfter = left - count
    return nil
  }
}

extension DiskStorage {
  private static let zeros = [UInt8](repeating: 0, count: 1 << 14)

  /// Tells the storage what it needs to collect blocks and check pieces as they arrive. Until then, and for whatever the
  /// memory budget has no room for, blocks are written as they come.
  func prepareWriting(info: TorrentInfo, memory: TransferMemory?) {
    writing.info = info
    writing.memory = memory
    writing.isRotational = executor.drive.isRotational
  }

  /// Keeps a block that arrived: see `PendingWrites`.
  /// - Throws: `DiskWriteFailure` if something couldn't be written, which says which pieces have to come again.
  func receive(piece: Int, offset: Int, data: Data) throws {
    guard piece >= 0, piece < layout.pieceCount, offset >= 0, !data.isEmpty, offset + data.count <= layout.pieceSize(piece) else {
      return try writeThrough(piece: piece, offset: offset, data: data)
    }
    var entry = writing.pieces.removeValue(forKey: piece) ?? PendingWrites.Piece()
    var isStored = false
    do {
      let range = offset..<(offset + data.count)
      if range.lowerBound < entry.hashed { entry.isStale = true }
      // The same block again, such as from two peers at the end: the newer one is what the disk gets, as before.
      if let same = entry.blocks.removeValue(forKey: offset) { settle(same, in: &entry) }
      let older = Set(entry.blocks.keys.filter { $0 < range.upperBound && $0 + (entry.blocks[$0]?.data.count ?? 0) > range.lowerBound })
      if !older.isEmpty {
        // Only blocks that aren't the usual ones overlap. The older ones go first, so that the newer bytes win.
        entry.isStale = true
        try write(piece, &entry) { start, length in older.contains { $0 >= start && $0 < start + length } }
      }
      let hold = writing.memory?.takeNow(data.count, as: .writes)
      entry.blocks[offset] = PendingWrites.Block(data: data, hold: hold)
      entry.waiting += data.count
      writing.waiting += data.count
      entry.add(range)
      advance(&entry, piece: piece)
      if entry.isComplete(layout.pieceSize(piece)) {
        // All of it is on the disk before it's checked.
        try write(piece, &entry) { _, _ in true }
      } else if hold == nil {
        // There's no room to keep it: it goes now, with the neighbours that wait.
        try write(piece, &entry) { start, length in start <= offset && offset < start + length }
      } else {
        // What the hasher still needs stays, unless nothing is hashed.
        let hashed = entry.hasher == nil || entry.isStale ? Int.max : entry.hashed
        let runSize = writing.runSize
        try write(piece, &entry) { start, length in length >= runSize && start + length <= hashed }
      }
      writing.pieces[piece] = entry
      isStored = true
      if writing.waiting > writing.limit { try makeRoom() }
    } catch {
      // Once it was stored, `makeRoom` may have dropped it already.
      discard(piece, isStored ? nil : entry)
      throw DiskWriteFailure(underlying: error, lost: takeWriteProblems().lost)
    }
  }

  /// The verdict on a piece whose bytes were hashed as they arrived. Nil if they weren't, and then the whole piece is read.
  func finishReceived(piece: Int, info: TorrentInfo) -> Bool? {
    guard var entry = writing.pieces.removeValue(forKey: piece) else { return nil }
    if !entry.blocks.isEmpty {
      do { try write(piece, &entry) { _, _ in true } } catch {
        discard(piece, entry)
        writing.problem = error
        return nil
      }
    }
    let size = layout.pieceSize(piece)
    guard entry.isComplete(size), !entry.isStale, var hasher = entry.hasher, info.pieceCount == layout.pieceCount else { return nil }
    if entry.hashed < size {
      // Part of it went to the disk before its turn to be hashed came, and is read back from there.
      guard feed(&hasher, piece: piece, fromDiskAt: entry.hashed) else { return nil }
      writing.readBack += 1
    } else {
      writing.checkedInMemory += 1
    }
    let verdict = hasher.finish()
    if verdict == true { writing.dropped.remove(piece) }
    return verdict
  }

  /// Whether some of what arrived for a piece was dropped because it couldn't be written. Asked once its check failed.
  func wasDropped(_ piece: Int) -> Bool { writing.dropped.remove(piece) != nil }

  /// Writes everything that waits, in the order of its place on the disk. What can't be written is dropped, and its pieces
  /// are asked for again (`takeWriteProblems`).
  func writeWaiting() {
    for piece in writing.pieces.keys.sorted() where writing.pieces[piece]?.blocks.isEmpty == false {
      guard var entry = writing.pieces.removeValue(forKey: piece) else { continue }
      do {
        try write(piece, &entry) { _, _ in true }
        writing.pieces[piece] = entry
      } catch {
        discard(piece, entry)
        writing.problem = error
      }
    }
  }

  /// Forgets what waits, for files that are deleted.
  func dropWaiting() {
    for entry in writing.pieces.values {
      for block in entry.blocks.values { block.hold?.release() }
    }
    writing.pieces = [:]
    writing.waiting = 0
  }

  /// Pieces whose waiting blocks couldn't be written, and why that failed the last time, since this was last asked.
  func takeWriteProblems() -> (lost: [Int], problem: (any Error)?) {
    defer {
      writing.lost = []
      writing.problem = nil
    }
    return (writing.lost.sorted(), writing.problem)
  }

  /// How often something was written, and how many pieces were checked from memory or partly read back, for tests.
  var writeStatistics: (writes: Int, checkedInMemory: Int, readBack: Int, waiting: Int) {
    (writing.writes, writing.checkedInMemory, writing.readBack, writing.waiting)
  }

  /// Makes writing fail as on a full or read-only drive, for tests.
  func simulate(_ faults: DiskFaults) { writing.faults = faults }

  /// Writes bytes of a piece to its files at once. Padding is never written.
  func writeThrough(piece: Int, offset: Int, data: Data) throws {
    var cursor = data.startIndex
    for slice in layout.slices(piece: piece, offset: offset, length: data.count) {
      defer { cursor += slice.length }
      if slice.isPadding { continue }
      let fd = try descriptor(for: slice.fileIndex, writable: true)
      hasNewData = true
      try data[cursor..<(cursor + slice.length)].withUnsafeBytes { raw in try writeAll(fd, raw, at: Int64(slice.fileOffset), file: slice.fileIndex) }
      writing.writes += 1
    }
  }

  // MARK: Inside

  /// Hands the hasher the blocks that follow what it has, in their order.
  private func advance(_ entry: inout PendingWrites.Piece, piece: Int) {
    guard !entry.isStale, let info = writing.info, info.pieceCount == layout.pieceCount else { return }
    if entry.hasher == nil {
      guard entry.hashed == 0, entry.blocks[0] != nil, let new = PieceHasher(info: info, piece: piece) else { return }
      entry.hasher = new
    }
    guard var hasher = entry.hasher else { return }
    // Out of the piece while it's fed, so that nothing of it is copied.
    entry.hasher = nil
    while let block = entry.blocks[entry.hashed] {
      feed(&hasher, piece: piece, offset: entry.hashed, data: block.data)
      entry.hashed += block.data.count
    }
    entry.hasher = hasher
  }

  /// Bytes of a piece for its hasher, with zeros for padding, which is what the disk holds there.
  private func feed(_ hasher: inout PieceHasher, piece: Int, offset: Int, data: Data) {
    let slices = layout.slices(piece: piece, offset: offset, length: data.count)
    data.withUnsafeBytes { raw in
      var cursor = 0
      for slice in slices {
        defer { cursor += slice.length }
        guard !slice.isPadding else {
          Self.feedZeros(&hasher, slice.length)
          continue
        }
        hasher.update(bytes: UnsafeRawBufferPointer(rebasing: raw[cursor..<(cursor + slice.length)]))
      }
    }
  }

  private static func feedZeros(_ hasher: inout PieceHasher, _ count: Int) {
    zeros.withUnsafeBytes { zeros in
      var left = count
      while left > 0 {
        let part = min(left, zeros.count)
        hasher.update(bytes: UnsafeRawBufferPointer(rebasing: zeros[..<part]))
        left -= part
      }
    }
  }

  /// The rest of a piece for its hasher, read from the disk. False if some of it isn't there.
  private func feed(_ hasher: inout PieceHasher, piece: Int, fromDiskAt start: Int) -> Bool {
    let size = layout.pieceSize(piece)
    var offset = start
    while offset < size {
      let length = min(Self.checkChunk, size - offset)
      guard let data = try? read(piece: piece, offset: offset, length: length) else { return false }
      hasher.update(data)
      offset += length
    }
    return true
  }

  /// Writes the runs of neighbouring blocks of a piece that `include` picks by their start and length, each run at once.
  private func write(_ piece: Int, _ entry: inout PendingWrites.Piece, where include: (Int, Int) -> Bool) throws {
    let offsets = entry.blocks.keys.sorted()
    var first = 0
    while first < offsets.count {
      var last = first
      var length = entry.blocks[offsets[first]]?.data.count ?? 0
      while last + 1 < offsets.count, offsets[last + 1] == offsets[first] + length {
        last += 1
        length += entry.blocks[offsets[last]]?.data.count ?? 0
      }
      let run = offsets[first...last]
      if include(offsets[first], length) {
        try writeRun(piece, start: offsets[first], run.compactMap { entry.blocks[$0]?.data })
        for offset in run {
          if let block = entry.blocks.removeValue(forKey: offset) { settle(block, in: &entry) }
        }
      }
      first = last + 1
    }
  }

  private func writeRun(_ piece: Int, start: Int, _ blocks: [Data]) throws {
    guard blocks.count > 1 else { return try writeThrough(piece: piece, offset: start, data: blocks.first ?? Data()) }
    writing.scratch.removeAll(keepingCapacity: true)
    for block in blocks { writing.scratch.append(block) }
    try writeThrough(piece: piece, offset: start, data: writing.scratch)
  }

  /// Too much waits: it goes to the disk until half of the limit is left.
  private func makeRoom() throws {
    let target = writing.limit / 2
    // On a drive that spins in the order of their place on it, and otherwise the largest first.
    let order = writing.isRotational
      ? writing.pieces.keys.sorted() : writing.pieces.keys.sorted { (writing.pieces[$0]?.waiting ?? 0) > (writing.pieces[$1]?.waiting ?? 0) }
    for piece in order where writing.waiting > target {
      guard var entry = writing.pieces.removeValue(forKey: piece) else { continue }
      do {
        try write(piece, &entry) { _, _ in true }
        writing.pieces[piece] = entry
      } catch {
        discard(piece, entry)
        throw error
      }
    }
  }

  /// A block that was written or replaced gives its memory back.
  private func settle(_ block: PendingWrites.Block, in entry: inout PendingWrites.Piece) {
    block.hold?.release()
    entry.waiting -= block.data.count
    writing.waiting -= block.data.count
  }

  /// Drops what waits of a piece that couldn't be written, so that it's asked for again.
  /// - Parameter fallback: The piece's state while it isn't among `writing.pieces`.
  private func discard(_ piece: Int, _ fallback: PendingWrites.Piece?) {
    writing.lost.insert(piece)
    writing.dropped.insert(piece)
    guard let entry = writing.pieces.removeValue(forKey: piece) ?? fallback else { return }
    for block in entry.blocks.values { block.hold?.release() }
    writing.waiting -= entry.waiting
  }

  func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, at offset: Int64, file index: Int) throws {
    // A test that makes the app crash here copies the folder between writes, never during one (CrashPoints.swift).
    let hold = CrashPoints.writing(at: saveDirectory.path)
    defer { hold?.end() }
    var done = 0
    while done < bytes.count {
      if let code = writing.faults.failure(count: bytes.count - done) { throw writeError(code, file: index) }
      let count = pwrite(fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
      if count < 0, errno == EINTR { continue }
      // A drive that takes nothing more is full, also when it doesn't say so.
      guard count > 0 else { throw writeError(count == 0 ? ENOSPC : errno, file: index) }
      done += count
    }
    CrashPoints.reach(.blocksWritten, at: saveDirectory.path)
  }

  private func writeError(_ code: Int32, file index: Int) -> any Error {
    guard code == ENOSPC || code == EDQUOT else { return StorageError.io(String(cString: strerror(code)), path: fileURL(index).path) }
    return DiskFull(drive: DriveSpace.of(saveDirectory)?.name ?? saveDirectory.lastPathComponent)
  }
}
