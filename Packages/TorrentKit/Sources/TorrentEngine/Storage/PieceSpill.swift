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
import Synchronization

/// Keeps pieces that are too large for memory in encrypted files on this device while they're on their way to the cloud.
/// That's for v1 pieces, whose single hash covers the whole piece, so that none of it can be passed on before all of it
/// is there and checked. v2 pieces are proven block by block instead (`BlockProofs`).
///
/// - Every piece has a file of its own in a folder of the transfer's, which is among the app's caches (`folder`). The
///   space of a piece goes back as soon as it's dropped, and all of it when the spill is closed or goes away. What a
///   forced quit leaves behind goes when the engine starts the next time (`removeLeftovers`).
/// - Each block is sealed with AES-GCM under a key that only exists in memory, so nobody can read what's in the files, not
///   even after a crash, and anything that changed in them is noticed when they're read. A nonce is never used twice: it's
///   made of the piece's number of the moment and the block's place, and each block is written once. A piece that starts
///   again gets a new number, so nothing written for it before can be passed off as its own.
/// - The piece's hash is worked out while its blocks arrive, in order. A block that arrives early is read back when the
///   gap before it closes, so the piece is never read twice and never held in memory.
/// - Only a piece that passed its check can be read.
///
/// It belongs to the storage of one transfer, which uses it like the pieces it keeps in memory: `write` blocks as they
/// arrive, ask for the `verdict`, `read` what's to be sent, `drop` what was sent, and `close` when the transfer stops.
/// Before the transfer starts, `space(for:files:largestInMemory:)` says how much room it needs, and whether there's enough.
final class PieceSpill {
  /// How many pieces it holds at most: the one being sent and the next one, which arrives meanwhile.
  static let capacity = 2
  private static let blockSize = Merkle.blockSize
  /// What AES-GCM adds to each block.
  private static let tagSize = 16
  private static let lockName = "lock"
  /// Marks a folder whose checked pieces are kept for the next start, as a transfer's buffer is.
  private static let keptName = "kept"

  /// Where the spills of all transfers are: a folder of its own among the app's caches, which the system may empty
  /// while the app isn't running.
  static let folder: URL = {
    #if os(Android) || os(Linux)
    // The engine's cache folder, which the app gives it as the temporary one.
    let caches = URL.temporaryDirectory
    #else
    let caches = URL.cachesDirectory
    #endif
    return caches.appending(path: "Swirl Large Pieces", directoryHint: .isDirectory)
  }()

  /// The folders in use in this process. Others are left alone if another process has their lock.
  private static let inUse = Mutex<Set<String>>([])
  /// What each spill of this process may still write, by its folder: the room it was promised less what it has written.
  /// A transfer that starts counts it, so that two of them don't both count on the same free space.
  private static let outstanding = Mutex<[String: Int64]>([:])

  /// What was kept for a piece isn't what was written: the disk damaged it, or something else changed it. Drop the piece
  /// then, so that it's asked for again.
  struct Damaged: Error, LocalizedError {
    var errorDescription: String? { String(localized: "Data that was waiting on this device was damaged, so it’s downloaded again.") }
  }

  /// The disk filled up while pieces were kept.
  struct OutOfSpace: Error, LocalizedError {
    var space: TemporarySpace
    var errorDescription: String? { space.problem }
  }

  /// What's needed to find the checked pieces of a buffer again after the app was closed: its folder, and for each
  /// piece its file and the key it's sealed with, which only the device's key store can open (`KeySealing`). Nothing in
  /// it is trusted: every piece is read and checked against its hash again before it's used.
  struct Saved: Codable, Sendable, Hashable {
    struct Entry: Codable, Sendable, Hashable {
      var generation: UInt64
      /// Which of `keys` it's sealed with.
      var key: Int
    }
    var folder: String
    /// The keys its pieces are sealed with, each sealed in turn by the device. Usually there's one.
    var keys: [Data]
    var pieces: [Int: Entry]
  }

  /// A buffer never holds more pieces than this, however large it may be (`StreamingStorage` makes it no larger), so that
  /// all of it can be kept for the next start while what's saved with the library stays small: about 40 bytes for each.
  /// That's more pieces than most torrents have.
  static let mostKept = 4096

  private struct Piece {
    let generation: UInt64
    /// What it's sealed with: this spill's own key, or for a piece that was kept from an earlier start, that one's.
    let key: SymmetricKey
    /// The key in its sealed form, once it was sealed or as it was read back.
    var sealedKey: Data?
    let fd: Int32
    let url: URL
    var written: Bitfield
    var hasher: PieceHasher
    /// How many of its blocks went to `hasher`, from the first one on.
    var hashed = 0
    var verdict: Bool?
    /// What its file takes on the disk.
    var bytes: Int64 = 0
    /// Its blocks were proven one by one before they came (`storeChecked`), so it has no verdict of its own.
    var isProvenByBlock = false
  }

  private let info: TorrentInfo
  /// This transfer's folder.
  let directory: URL
  private let lock: Int32
  private let key = SymmetricKey(size: .bits256)
  /// The key in its sealed form, made once when it's first kept for later.
  private var sealedKey: Data?
  private let capacity: Int
  /// The room it was promised on the disk, and what its files take now.
  private let reserved: Int64
  private var onDisk: Int64 = 0
  private var pieces: [Int: Piece] = [:]
  private var generation: UInt64 = 0
  private var isClosed = false

  /// - Parameters:
  ///   - root: The folder that the transfer's own folder is made in.
  ///   - capacity: How many pieces it may hold at once.
  ///   - reserving: The room on the disk it was promised (`TemporarySpace.needed`), which others count until it's closed.
  /// - Parameter saved: A buffer that was kept from an earlier start, whose folder is taken again. Each of its pieces is
  ///   read and checked, and those that are right are held again. The rest goes.
  init(
    info: TorrentInfo, root: URL = PieceSpill.folder, capacity: Int = PieceSpill.capacity, reserving: Int64 = 0, reopening saved: Saved? = nil,
    sealing: KeySealing? = nil
  ) throws {
    self.info = info
    self.capacity = max(capacity, 1)
    reserved = max(reserving, 0)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    #if canImport(Darwin)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var excluded = root
    try? excluded.setResourceValues(values)
    #endif
    // Only a name that this class makes is taken again, so a damaged library can't point anywhere else.
    let reused = saved.flatMap { UUID(uuidString: $0.folder) != nil && sealing != nil ? root.appending(path: $0.folder, directoryHint: .isDirectory) : nil }
    let directory = reused ?? root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    // Made and locked before anyone else can take it for a leftover.
    lock = try Self.inUse.withLock { used -> Int32 in
      guard !used.contains(directory.path) else { throw Self.problem(EBUSY, directory) }
      // A folder that's kept may have been emptied by the system meanwhile, which is no different from a new one.
      if mkdir(directory.path, 0o700) != 0, reused == nil || errno != EEXIST { throw Self.problem(errno, directory) }
      if reused != nil, (try? FileManager.default.attributesOfItem(atPath: directory.path))?[.type] as? FileAttributeType != .typeDirectory {
        throw Self.problem(ENOTDIR, directory)
      }
      let fd = open(directory.appending(path: Self.lockName).path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0, Self.take(fd) else {
        let code = errno
        if fd >= 0 { closeFile(fd) }
        // A folder that another process holds is left to it.
        if reused == nil { try? FileManager.default.removeItem(at: directory) }
        throw Self.problem(code, directory)
      }
      used.insert(directory.path)
      return fd
    }
    self.directory = directory
    if reserved > 0 { Self.outstanding.withLock { $0[directory.path] = reserved } }
    if let saved, reused != nil, let sealing { adopt(saved, sealing: sealing) }
  }

  deinit { close() }

  // MARK: Pieces

  /// How many pieces it holds now, and at most.
  var count: Int { pieces.count }
  var limit: Int { capacity }
  /// The pieces it holds, in no order.
  var pieceNumbers: [Int] { Array(pieces.keys) }

  func contains(piece: Int) -> Bool { pieces[piece] != nil }

  /// Whether a block of `piece` would be taken: it's held already, or there's room for one more.
  func hasRoom(for piece: Int) -> Bool { !isClosed && (pieces[piece] != nil || pieces.count < capacity) }

  /// Keeps a block of a piece. A block that's there already is left as it is, so that what was hashed stays what's kept.
  /// Blocks start every 16 KiB and are 16 KiB long, but for the last one of the piece; others are ignored.
  /// - Returns: False if there's no room for another piece now. Nothing was kept then.
  /// - Throws: `OutOfSpace` if the disk is full, or what else kept it from being written.
  @discardableResult
  func write(piece index: Int, offset: Int, data: Data) throws -> Bool {
    guard !isClosed, index >= 0, index < info.pieceCount, pieces[index]?.isProvenByBlock != true else { return false }
    let size = info.pieceSize(index)
    guard offset >= 0, offset < size, offset % Self.blockSize == 0, data.count == min(Self.blockSize, size - offset) else { return true }
    if pieces[index] == nil {
      guard pieces.count < capacity else { return false }
      pieces[index] = try start(index, size: size)
    }
    let block = offset / Self.blockSize
    guard var piece = pieces[index], !piece.written[block] else { return true }
    do { try seal(data, piece: index, block: block, in: piece) } catch {
      // Part of it may be on the disk, so its nonce is used. The piece starts again with another.
      drop(piece: index)
      throw error
    }
    piece.written[block] = true
    piece.bytes += Int64(data.count + Self.tagSize)
    pieces[index] = piece
    used(Int64(data.count + Self.tagSize))
    // The hash takes the blocks in order: this one if it's next, and the ones that arrived early behind it.
    guard piece.hashed == block else { return true }
    do {
      piece.hasher.update(data)
      piece.hashed += 1
      while piece.hashed < piece.written.count, piece.written[piece.hashed] {
        piece.hasher.update(try unseal(piece: index, block: piece.hashed, in: piece))
        piece.hashed += 1
      }
      // Only v1 and hybrid pieces come here, whose hash is always known.
      if piece.hashed == piece.written.count { piece.verdict = piece.hasher.finish() == true }
    } catch {
      // What's kept can't be trusted anymore.
      piece.verdict = false
      pieces[index] = piece
      throw error
    }
    pieces[index] = piece
    return true
  }

  /// Whether a piece is right: nil until all of it has arrived. One that isn't has to be dropped and asked for again.
  func verdict(of piece: Int) -> Bool? { pieces[piece]?.verdict }

  /// Keeps a block that was proven by itself, as a v2 block of a piece that passes block by block is, while it waits for
  /// a slower upload. Nothing is hashed, and it can be read back with `readChecked` before the rest of its piece is
  /// here. A piece is kept either this way or the other, never both.
  /// - Returns: False if there's no room for another piece now, or the piece is kept the other way. Nothing was kept then.
  /// - Throws: `OutOfSpace` if the disk is full, or what else kept it from being written. The block isn't kept then, and
  ///   it's never written again under the same number: its piece only comes back with a new one.
  func storeChecked(piece index: Int, offset: Int, data: Data) throws -> Bool {
    guard !isClosed, index >= 0, index < info.pieceCount else { return false }
    let size = info.pieceSize(index)
    guard offset >= 0, offset < size, offset % Self.blockSize == 0, data.count == min(Self.blockSize, size - offset) else { return false }
    if pieces[index] == nil {
      guard pieces.count < capacity else { return false }
      var started = try start(index, size: size)
      started.isProvenByBlock = true
      pieces[index] = started
    }
    let block = offset / Self.blockSize
    guard var piece = pieces[index], piece.isProvenByBlock else { return false }
    if piece.written[block] { return true }
    try seal(data, piece: index, block: block, in: piece)
    piece.written[block] = true
    piece.bytes += Int64(data.count + Self.tagSize)
    pieces[index] = piece
    used(Int64(data.count + Self.tagSize))
    return true
  }

  /// A block that was kept with `storeChecked`. Nil if it isn't here.
  /// - Throws: `Damaged` if what's on the disk changed since it was written.
  func readChecked(piece index: Int, offset: Int) throws -> Data? {
    guard let piece = pieces[index], piece.isProvenByBlock, offset >= 0, offset % Self.blockSize == 0, offset < info.pieceSize(index) else { return nil }
    let block = offset / Self.blockSize
    guard piece.written[block] else { return nil }
    return try unseal(piece: index, block: block, in: piece)
  }

  /// Part of a piece that passed its check. Nil if it isn't here or didn't pass: nothing else may leave this device.
  /// - Throws: `Damaged` if what's on the disk changed since it was written.
  func read(piece index: Int, offset: Int, length: Int) throws -> Data? {
    guard let piece = pieces[index], piece.verdict == true, offset >= 0, length >= 0, offset <= info.pieceSize(index) - length else { return nil }
    var output = Data(capacity: length)
    var position = offset
    while position < offset + length {
      let block = position / Self.blockSize, start = block * Self.blockSize
      let plain = try unseal(piece: index, block: block, in: piece)
      let from = position - start, upTo = min(plain.count, offset + length - start)
      output.append(plain[plain.startIndex + from..<plain.startIndex + upTo])
      position = start + upTo
    }
    return output
  }

  /// Forgets a piece and gives its space back: it was sent, or failed its check and is asked for again.
  func drop(piece index: Int) {
    guard let piece = pieces.removeValue(forKey: index) else { return }
    closeFile(piece.fd)
    unlink(piece.url.path)
    used(-piece.bytes)
  }

  /// Removes everything. Done when the transfer stops, and when the spill goes away.
  func close() {
    guard !isClosed else { return }
    isClosed = true
    for index in Array(pieces.keys) { drop(piece: index) }
    try? FileManager.default.removeItem(at: directory)
    _ = Self.outstanding.withLock { $0.removeValue(forKey: directory.path) }
    // The lock goes last, so that nobody takes the folder for a leftover while it's being removed.
    closeFile(lock)
    _ = Self.inUse.withLock { $0.remove(directory.path) }
  }

  // MARK: Keeping it for later

  /// What's needed to take its checked pieces up again after the app was closed. Nil if the key can't be sealed, as on a
  /// device without a key store, or if nothing was checked yet.
  func saved(sealing: KeySealing) -> Saved? {
    guard !isClosed else { return nil }
    if sealedKey == nil { sealedKey = try? sealing.seal(key.withUnsafeBytes { Data($0) }) }
    var keys: [Data] = [], slots: [Data: Int] = [:], entries: [Int: Saved.Entry] = [:]
    for (index, piece) in pieces.sorted(by: { $0.key < $1.key }) where piece.verdict == true {
      // Pieces that were written since it started are sealed with its own key.
      guard entries.count < Self.mostKept, let sealed = piece.sealedKey ?? sealedKey else { continue }
      let slot: Int
      if let known = slots[sealed] {
        slot = known
      } else {
        slot = keys.count
        keys.append(sealed)
        slots[sealed] = slot
      }
      entries[index] = Saved.Entry(generation: piece.generation, key: slot)
    }
    guard !entries.isEmpty else { return nil }
    return Saved(folder: directory.lastPathComponent, keys: keys, pieces: entries)
  }

  /// Lets go of its files without removing the checked pieces, which wait for the next start. What wasn't checked goes.
  /// Its space counts for others again from now on, so `saved` has to be noted first.
  func suspend() {
    guard !isClosed else { return }
    for (index, piece) in pieces where piece.verdict != true { drop(piece: index) }
    guard !pieces.isEmpty else { return close() }
    isClosed = true
    for piece in pieces.values { closeFile(piece.fd) }
    pieces = [:]
    // Marked before the lock goes, so that nobody takes it for a leftover in between.
    _ = FileManager.default.createFile(atPath: directory.appending(path: Self.keptName).path, contents: nil)
    _ = Self.outstanding.withLock { $0.removeValue(forKey: directory.path) }
    closeFile(lock)
    _ = Self.inUse.withLock { $0.remove(directory.path) }
  }

  /// Takes up the pieces of a buffer that was kept: each one is read and checked against its hash before it's held again.
  /// Whatever doesn't pass, and whatever else is in the folder, goes.
  private func adopt(_ saved: Saved, sealing: KeySealing) {
    var keys: [Data: SymmetricKey] = [:]
    var kept = Set<String>([Self.lockName])
    for (index, entry) in saved.pieces.sorted(by: { $0.key < $1.key }).prefix(min(capacity, Self.mostKept))
    where index >= 0 && index < info.pieceCount && saved.keys.indices.contains(entry.key) {
      let sealed = saved.keys[entry.key]
      let opened: SymmetricKey?
      if let known = keys[sealed] {
        opened = known
      } else {
        opened = (try? sealing.open(sealed)).flatMap { $0.count == 32 ? SymmetricKey(data: $0) : nil }
        if let opened { keys[sealed] = opened }
      }
      guard let key = opened, entry.generation > 0, let piece = recheck(index, entry, key: key, sealed: sealed) else { continue }
      pieces[index] = piece
      generation = max(generation, entry.generation)
      kept.insert(String(entry.generation))
      used(piece.bytes)
    }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    for name in names where !kept.contains(name) { unlink(directory.appending(path: name).path) }
  }

  /// A kept piece, if its file is whole and what's in it is what its hash says.
  private func recheck(_ index: Int, _ entry: Saved.Entry, key: SymmetricKey, sealed: Data) -> Piece? {
    let size = info.pieceSize(index)
    let blocks = (size + Self.blockSize - 1) / Self.blockSize
    let url = directory.appending(path: String(entry.generation))
    let fd = open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    guard var hasher = PieceHasher(info: info, piece: index) else {
      closeFile(fd)
      return nil
    }
    var written = Bitfield(count: blocks)
    for block in 0..<blocks { written[block] = true }
    var piece = Piece(generation: entry.generation, key: key, sealedKey: sealed, fd: fd, url: url, written: written, hasher: hasher)
    do {
      for block in 0..<blocks { hasher.update(try unseal(piece: index, block: block, in: piece)) }
    } catch {
      closeFile(fd)
      return nil
    }
    guard hasher.finish() == true, let fresh = PieceHasher(info: info, piece: index) else {
      closeFile(fd)
      return nil
    }
    piece.hasher = fresh
    piece.hashed = blocks
    piece.verdict = true
    piece.bytes = Int64(size) + Int64(blocks * Self.tagSize)
    return piece
  }

  /// Notes that its files take more or less on the disk, so that what it may still write is right for others.
  private func used(_ change: Int64) {
    onDisk = max(onDisk + change, 0)
    guard reserved > 0, !isClosed else { return }
    let rest = max(reserved - onDisk, 0)
    Self.outstanding.withLock { $0[directory.path] = rest }
  }

  private func start(_ index: Int, size: Int) throws -> Piece {
    guard let hasher = PieceHasher(info: info, piece: index) else { throw StorageError.missingData }
    generation += 1
    let url = directory.appending(path: String(generation))
    let fd = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Self.problem(errno, url) }
    return Piece(
      generation: generation, key: key, sealedKey: sealedKey, fd: fd, url: url, written: Bitfield(count: (size + Self.blockSize - 1) / Self.blockSize),
      hasher: hasher)
  }

  // MARK: Sealing

  /// Where a block's sealed bytes are in its piece's file.
  private static func place(of block: Int) -> off_t { off_t(block) * off_t(blockSize + tagSize) }

  /// Unique for every block that's ever sealed with the same key.
  private static func nonce(_ generation: UInt64, _ block: Int) throws -> AES.GCM.Nonce {
    try AES.GCM.Nonce(data: bigEndian(generation) + bigEndian(UInt32(block)))
  }

  /// Ties sealed bytes to their place, so that they can't be passed off as another block's.
  private static func context(_ piece: Int, _ generation: UInt64, _ block: Int, _ length: Int) -> Data {
    Data("Swirl spill".utf8) + bigEndian(UInt64(piece)) + bigEndian(generation) + bigEndian(UInt32(block)) + bigEndian(UInt32(length))
  }

  private func seal(_ data: Data, piece index: Int, block: Int, in piece: Piece) throws {
    let box = try AES.GCM.seal(
      data, using: piece.key, nonce: Self.nonce(piece.generation, block), authenticating: Self.context(index, piece.generation, block, data.count))
    let sealed = box.ciphertext + box.tag
    var done = 0
    while done < sealed.count {
      let count = sealed.withUnsafeBytes { raw in pwrite(piece.fd, raw.baseAddress! + done, raw.count - done, Self.place(of: block) + off_t(done)) }
      let code = errno
      if count < 0, code == EINTR { continue }
      if count < 0, code == ENOSPC || code == EDQUOT { throw outOfSpace() }
      guard count > 0 else { throw Self.problem(count < 0 ? code : EIO, piece.url) }
      done += count
    }
  }

  /// A block of a piece as it arrived.
  private func unseal(piece index: Int, block: Int, in piece: Piece) throws -> Data {
    let length = min(Self.blockSize, info.pieceSize(index) - block * Self.blockSize)
    var sealed = Data(count: length + Self.tagSize)
    var done = 0
    while done < sealed.count {
      let count = sealed.withUnsafeMutableBytes { raw in pread(piece.fd, raw.baseAddress! + done, raw.count - done, Self.place(of: block) + off_t(done)) }
      let code = errno
      if count < 0, code == EINTR { continue }
      if count < 0 { throw Self.problem(code, piece.url) }
      // Shorter than what was written.
      guard count > 0 else { throw Damaged() }
      done += count
    }
    do {
      let box = try AES.GCM.SealedBox(nonce: Self.nonce(piece.generation, block), ciphertext: sealed.prefix(length), tag: sealed.suffix(Self.tagSize))
      return try AES.GCM.open(box, using: piece.key, authenticating: Self.context(index, piece.generation, block, length))
    } catch {
      throw Damaged()
    }
  }

  // MARK: Space

  private func outOfSpace() -> OutOfSpace {
    let still = pieces.values.reduce(Int64(0)) { total, piece in
      total + Int64(piece.written.count - piece.written.setCount) * Int64(Self.blockSize + Self.tagSize)
    }
    return OutOfSpace(space: TemporarySpace(needed: max(still, Int64(Self.blockSize + Self.tagSize)), available: 0))
  }

  /// What a piece takes on disk at most: its blocks, the tag of each, and a little for how disks round.
  static func space(ofPiece size: Int) -> Int64 {
    let blocks = Int64((size + blockSize - 1) / blockSize)
    return Int64(size) + blocks * Int64(tagSize) + Int64(blockSize)
  }

  /// How much room a transfer straight to the cloud needs on this device, if its pieces are too large for memory: nil if
  /// they aren't, and for v2 torrents, whose blocks are proven one by one and passed on at once.
  /// - Parameters:
  ///   - files: The ones that are wanted, by their index among the torrent's files. All of them if nil.
  ///   - largestInMemory: The largest piece that's kept in memory as a whole (`MemoryBudget.largestPieceInMemory`).
  ///   - free: What's free on the disk of a folder, which tests choose.
  static func space(
    for info: TorrentInfo, files: Set<Int>? = nil, largestInMemory: Int, root: URL = PieceSpill.folder,
    free: (URL) -> Int64? = PieceSpill.availableSpace(at:)
  ) -> TemporarySpace? {
    guard info.version != .v2, let largest = largestPiece(of: info, files: files), largest > largestInMemory else { return nil }
    // What other transfers' spills may still write is as good as taken.
    let taken = promised(in: root)
    return TemporarySpace(needed: Int64(capacity) * space(ofPiece: largest), available: free(root).map { max($0 - taken, 0) })
  }

  /// The largest piece that one of the files has bytes in.
  static func largestPiece(of info: TorrentInfo, files: Set<Int>?) -> Int? {
    let layout = StorageLayout(info: info)
    var largest: Int?
    for index in info.files.indices where !info.files[index].isPadding && files?.contains(index) != false {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      // Every piece but the torrent's last one is as large as they get.
      largest = max(largest ?? 0, info.pieceSize(range.lowerBound), info.pieceSize(range.upperBound))
    }
    return largest
  }

  /// What's free on the disk of a folder, or of the nearest one above it that's there. Nil if the system doesn't say.
  static func availableSpace(at folder: URL) -> Int64? {
    var url = folder
    while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url = url.deletingLastPathComponent() }
    #if os(Android) || os(Linux)
    return (try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize].flatMap { ($0 as? NSNumber)?.int64Value }
    #else
    // What may be used for something the person asked for, which includes what the system would clear for it.
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
    return values?.volumeAvailableCapacity.map(Int64.init)
    #endif
  }

  // MARK: Leftovers

  /// Removes what transfers left behind when the app ended before they could, such as by a crash or a forced quit.
  /// Folders in use, in this process or another one, stay.
  /// - Parameter keeping: The folders of buffers that transfers in the library kept for later. Nil while the library
  ///   isn't read yet, which leaves every kept one alone; a set removes the kept ones that aren't in it.
  static func removeLeftovers(in root: URL = PieceSpill.folder, keeping: Set<String>? = nil) {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
    inUse.withLock { used in
      for name in names {
        let url = root.appending(path: name)
        guard !used.contains(url.path), !isLocked(url) else { continue }
        if FileManager.default.fileExists(atPath: url.appending(path: keptName).path), keeping?.contains(name) != false { continue }
        try? FileManager.default.removeItem(at: url)
      }
    }
  }

  /// Removes a kept buffer that won't be taken up again, unless something holds it.
  static func remove(_ saved: Saved, in root: URL = PieceSpill.folder) {
    guard UUID(uuidString: saved.folder) != nil else { return }
    let url = root.appending(path: saved.folder, directoryHint: .isDirectory)
    inUse.withLock { used in
      guard !used.contains(url.path), !isLocked(url) else { return }
      try? FileManager.default.removeItem(at: url)
    }
  }

  /// What's free where spills are kept, less what other transfers' spills may still write there.
  static func freeForBuffers(root: URL = PieceSpill.folder, free: (URL) -> Int64? = PieceSpill.availableSpace(at:)) -> Int64? {
    let taken = promised(in: root)
    return free(root).map { max($0 - taken, 0) }
  }

  /// What the spills made in a folder may still write. Spills elsewhere, as in tests, don't count against it.
  private static func promised(in root: URL) -> Int64 {
    let prefix = root.path + "/"
    return outstanding.withLock { $0.reduce(Int64(0)) { $1.key.hasPrefix(prefix) ? $0 + $1.value : $0 } }
  }

  /// Whether another process holds a folder's lock.
  private static func isLocked(_ folder: URL) -> Bool {
    let fd = open(folder.appending(path: lockName).path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return false }
    defer { closeFile(fd) }
    return !take(fd)
  }

  /// Takes the lock of a file if nobody else has it. It goes when the file is closed or the process ends, however it ends.
  private static func take(_ fd: Int32) -> Bool {
    var request = flock()
    request.l_type = Int16(F_WRLCK)
    request.l_whence = Int16(SEEK_SET)
    return fcntl(fd, F_SETLK, &request) == 0
  }

  private static func problem(_ code: Int32, _ url: URL) -> StorageError { .io(String(cString: strerror(code)), path: url.path) }
}

/// The system's own, which `PieceSpill.close()` hides inside the class.
private func closeFile(_ fd: Int32) { _ = close(fd) }

private func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

/// What a torrent whose pieces are too large for memory needs on this device on its way straight to the cloud: its pieces
/// wait there, encrypted, until they're checked and sent.
public struct TemporarySpace: Sendable, Hashable {
  /// The most it takes at once, in bytes.
  public var needed: Int64
  /// What's free there now, if the system says.
  public var available: Int64?

  public init(needed: Int64, available: Int64?) {
    self.needed = needed
    self.available = available
  }

  /// What's missing, or 0 if there's enough.
  public var missing: Int64 { available.map { max(needed - $0, 0) } ?? 0 }
  public var isEnough: Bool { missing == 0 }

  /// What to say before the transfer is added.
  public var note: String {
    String(localized: "This torrent has very large pieces. Swirl needs up to \(Self.format(needed)) of temporary space on this device.")
  }

  /// What to say when there isn't enough space, so that it can't start. Nil if there is.
  public var problem: String? {
    guard missing > 0 else { return nil }
    return String(localized: "There isn’t enough free space on this device: \(Self.format(missing)) more is needed.")
  }

  static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

extension TorrentSession {
  /// What a torrent needs on this device on its way straight to the cloud. Nil if its pieces fit in memory, and for v2
  /// torrents, which never need it.
  /// - Parameter files: The ones that are wanted, by their index among the torrent's files. All of them if nil.
  public nonisolated func temporarySpace(for info: TorrentInfo, files: Set<Int>? = nil) -> TemporarySpace? {
    PieceSpill.space(for: info, files: files, largestInMemory: memoryBudget.largestPieceInMemory)
  }
}
