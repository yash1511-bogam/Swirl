#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// What a service says about which version of a file it read, with the bytes: a tag, such as an ETag or a revision, when
/// the file last changed, and how large it is, each as the service puts it, and nil where it says nothing of it. A file that
/// was replaced has another one, also when it's as large as before.
public struct DestinationVersion: Sendable, Hashable {
  public var tag: String?
  public var modified: String?
  public var size: Int64?

  public init(tag: String? = nil, modified: String? = nil, size: Int64? = nil) {
    self.tag = tag
    self.modified = modified
    self.size = size
  }

  enum Match: Sendable {
    case same, other, unknown
  }

  /// How this compares with another version of the same file: another one when something both say differs, the same when a
  /// tag or a time both say is the same, and unknown otherwise, because the size alone doesn't tell two files apart.
  func compared(to known: DestinationVersion) -> Match {
    if let size, let other = known.size, size != other { return .other }
    var isSame = false
    for (mine, theirs) in [(tag, known.tag), (modified, known.modified)] {
      guard let mine, let theirs else { continue }
      guard mine == theirs else { return .other }
      isSame = true
    }
    return isSame ? .same : .unknown
  }
}

/// Bytes of a file at a destination, with the version the service said they're from, where it said one.
public struct DestinationBytes: Sendable {
  public var data: Data
  public var version: DestinationVersion?

  public init(data: Data, version: DestinationVersion? = nil) {
    self.data = data
    self.version = version
  }
}

/// What a destination says about a file that's there, for reading it again.
public struct DestinationFile: Sendable, Codable, Hashable {
  /// Where it is, as its sink said or as it was found.
  public var place: String
  public var size: Int64
  /// When the service says it last changed, where it says.
  public var modified: Date?
  /// The service's own name for it, which some of them need for reading.
  public var identifier: String?
  /// Which of several places it's read from, for a group of them.
  public var member: Int?

  public init(place: String, size: Int64, modified: Date? = nil, identifier: String? = nil, member: Int? = nil) {
    self.place = place
    self.size = size
    self.modified = modified
    self.identifier = identifier
    self.member = member
  }
}

/// A destination whose files can be read again: for seeding from it, for playing a transfer's files while they're on
/// their way, and for checking what's there against the torrent. What's read is counted for its account's monthly limit.
public protocol ReadableTorrentDestination: TorrentDestination {
  /// The account the monthly limit for reading counts for. Places in the same account share it.
  var readingAccount: String { get }
  /// What's there now of a file, or nil if nothing is.
  /// - Parameters:
  ///   - path: The folders it's in, starting with the torrent's own, and its name, as `open` was given them.
  ///   - place: Where its sink said it is. Nil to look where `path` says, as for files that may be there already.
  func look(at path: [String], place: String?) async throws -> DestinationFile?
  /// Exactly these bytes of a file, with the version the service said they're from.
  func read(_ file: DestinationFile, range: Range<Int64>) async throws -> DestinationBytes
}

/// Reads what peers and players ask for from the place a transfer's files arrived at.
///
/// A piece is read whole, in one request to each file it has bytes in, and checked against its hash before anything of it
/// is sent, so a file that changed at the service is noticed at its first piece and nothing wrong reaches a peer. What was
/// read waits in memory for a little while, counted in the transfer's account, so that the session's cache takes the
/// extents that peers ask for from it and the service isn't asked twice; a piece leaves once all of its blocks were handed
/// out. Pieces larger than `largestWhole` are proven in steps first, and read in extents after that, which are only sent
/// while they're still what was proven: each read says the version of its file that the proof's reads said, or where the
/// service says none, each block is the one whose hash the proof kept. Every read is compared with the version its file's
/// first one said, so that a file that was replaced is noticed at the next read, also a player's, and its pieces aren't
/// offered anymore. Players get a file a few megabytes at a time, with the next step on its way. Pieces that are still on
/// this device on their way to the cloud, in memory, in the buffer, or fetched again for a player, come from the stream
/// instead.
///
/// Everything that's read is counted for the account's month (`CloudReadLedger`). Once its limit is reached nothing more is
/// read for peers; a player and a check that the person started still are.
actor CloudReadStorage: TorrentStorage {
  enum Event: Sendable {
    /// Files that aren't what was sent anymore, true for those that are gone. Their pieces aren't offered anymore.
    case changed([Int: Bool])
    /// The account's limit for this month is reached.
    case limitReached
  }

  /// Pieces up to this size are read whole.
  static let largestWhole = 16 << 20
  /// What's read at once for larger pieces and for players.
  static let step = 4 << 20
  /// How long a piece that was read waits for the rest of its blocks to be asked for.
  static let freshness: Duration = .seconds(30)
  /// The most that waits like that.
  static let freshLimit = 32 << 20
  /// Files that are looked at in one round, so that a torrent of thousands doesn't ask the service thousands of times.
  static let lookRound = 64
  /// The most that the hashes of proven blocks take, for services that don't say which version they read. The proofs used
  /// longest ago go first, and their pieces are proven again when they're asked for.
  static let hashLimit = 1 << 20
  private static let blockSize = 16 << 10
  /// How much of each block's SHA-256 is kept: enough that no other block has it, by chance or made on purpose.
  private static let hashLength = 16

  /// A piece that was read and checked, until the cache took all of it.
  private struct Fresh {
    var data: Data
    var hold: MemoryHold?
    var used: ContinuousClock.Instant
    var taken: Bitfield
  }

  /// How a piece too large to hold was proven. Where each of its reads said the version of its files, later reads have to
  /// say the same, and `hashes` is nil; where one didn't, a short hash of each of its blocks is kept for comparing.
  private struct Proof {
    var hashes: Data?
    var used: ContinuousClock.Instant
  }

  /// What a player gets of a file next, read ahead.
  private struct Window {
    var start: Int64
    var data: Data
    var hold: MemoryHold?
    var end: Int64 { start + Int64(data.count) }
  }

  nonisolated let layout: StorageLayout
  nonisolated let torrent: TorrentID
  private let info: TorrentInfo
  private let largestWhole: Int
  private var destination: any ReadableTorrentDestination
  private(set) var account: String
  private let paths: [[String]]
  private let ledger: CloudReadLedger
  private let memory: TransferMemory?
  private var limit: Int64?
  private let report: @Sendable (Event) -> Void

  /// The files that arrived, with where their sinks said they are.
  private var arrived: [Int: String?] = [:]
  /// What was found of them at the service.
  private var found: [Int: DestinationFile] = [:]
  /// Files that changed or are gone, true for gone.
  private(set) var unusable: [Int: Bool] = [:]
  private var stream: StreamingStorage?
  private var fresh: [Int: Fresh] = [:]
  private var flights: [Int: Task<Data?, Never>] = [:]
  /// Pieces too large to hold that were proven since their files were last found, and the proofs that are on their way.
  private var proven: [Int: Proof] = [:]
  private var proving: [Int: Task<Bool, Never>] = [:]
  /// What each file's reads said its version is since it was found: the one its proofs are tied to.
  private var versions: [Int: DestinationVersion] = [:]
  /// Which of a group's places each file's proofs were read from, -1 for a single place: a copy at another one may differ.
  private var readFrom: [Int: Int] = [:]
  /// Counts each time a file is let go of, so that a read that was on its way then says nothing about it.
  private var generations: [Int: Int] = [:]
  private var windows: [Int: Window] = [:]
  private var upcoming: [Int: Task<Window?, Never>] = [:]
  private var readableCache: Bitfield?
  private var isLimitReached = false
  /// Whether peers may be given what's read here: seeding from the cloud is on. Players and checks may read anyway.
  private var seeds = false
  /// Where the next round of looking starts.
  private var lookCursor = 0
  /// Everything that was read from the service, for tests and for the details.
  private(set) var bytesRead: Int64 = 0

  /// - Parameters:
  ///   - renames: Files' names as they were sent, like `StreamingStorage` has them.
  ///   - memory: The transfer's account, for what's kept. Nil counts nothing, as in tests.
  ///   - limit: How much may be read from the account this month for peers. Nil for no limit.
  ///   - largestWhole: Pieces up to this size are read whole, and larger ones proven first. Smaller in tests.
  init(
    info: TorrentInfo, torrent: TorrentID, destination: any ReadableTorrentDestination, renames: [Int: [String]] = [:], ledger: CloudReadLedger,
    memory: TransferMemory?, limit: Int64?, largestWhole: Int = CloudReadStorage.largestWhole, report: @escaping @Sendable (Event) -> Void
  ) {
    layout = StorageLayout(info: info)
    self.torrent = torrent
    self.info = info
    self.largestWhole = largestWhole
    self.destination = destination
    account = destination.readingAccount
    self.ledger = ledger
    self.memory = memory
    self.limit = limit
    self.report = report
    var paths = info.files.map(\.path)
    for (index, path) in renames where paths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { paths[index] = safe }
    }
    self.paths = info.isMultiFile ? paths.map { [info.name] + $0 } : paths
  }

  // MARK: What's there

  /// What arrived now, where, what's on this device on its way, and whether peers may be given what's read here. Files that
  /// aren't among those that arrived anymore are forgotten, also that they changed, as after they were sent again.
  /// - Parameter changed: Files that were noted before as changed or gone, true for gone. They stay so until they're sent or
  ///   checked again.
  func update(arrived files: [Int: String?], stream: StreamingStorage?, limit: Int64?, seeds: Bool, changed: [Int: Bool]) {
    var isChanged = false
    for index in Array(arrived.keys) where files[index] == nil {
      arrived[index] = nil
      found[index] = nil
      unusable[index] = nil
      forget(file: index)
      isChanged = true
    }
    for (index, place) in files where layout.files.indices.contains(index) {
      if let known = arrived[index] {
        guard known != place else { continue }
        found[index] = nil
        forget(file: index)
      }
      // Assigning an optional through the subscript would remove the file instead.
      arrived.updateValue(place, forKey: index)
      isChanged = true
    }
    for (index, isGone) in changed where arrived[index] != nil && unusable[index] == nil {
      unusable[index] = isGone
      found[index] = nil
      forget(file: index)
      isChanged = true
    }
    self.stream = stream
    if self.limit != limit {
      self.limit = limit
      isLimitReached = false
      isChanged = true
    }
    if self.seeds != seeds {
      self.seeds = seeds
      isChanged = true
    }
    if isChanged { readableCache = nil }
  }

  /// Pieces that can be read at the service now: all of their bytes are in files that arrived and didn't change. None
  /// while the month's limit is reached.
  func readable() -> Bitfield {
    if isLimitReached, ledger.allows(Int64(layout.pieceLength), by: account, limit: limit) {
      // A new month, or another limit.
      isLimitReached = false
      readableCache = nil
    }
    if let readableCache { return readableCache }
    var result = Bitfield(count: layout.pieceCount)
    guard seeds, !isLimitReached else { return result }
    for index in arrived.keys where unusable[index] == nil {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      for piece in range where !result[piece] && isReadable(piece) { result[piece] = true }
    }
    readableCache = result
    return result
  }

  private func isReadable(_ piece: Int) -> Bool {
    layout.slices(piece: piece).allSatisfy { $0.isPadding || $0.length == 0 || (arrived[$0.fileIndex] != nil && unusable[$0.fileIndex] == nil) }
  }

  /// Whether a file arrived and can be read.
  func isUsable(file index: Int) -> Bool { arrived[index] != nil && unusable[index] == nil }

  /// Looks at the next files that arrived, a round at a time, to notice those that changed or are gone.
  /// - Parameter seen: What each looked like the first time, which a change in size is noticed against.
  /// - Returns: What was found of them, for the next time, and the files that changed now, true for those that are gone.
  func look(seen: [Int: DestinationFile]) async -> (found: [Int: DestinationFile], changed: [Int: Bool]) {
    let candidates = arrived.keys.filter { unusable[$0] == nil }.sorted()
    guard !candidates.isEmpty else { return ([:], [:]) }
    let start = lookCursor % candidates.count
    let round = (candidates[start...] + candidates[..<start]).prefix(Self.lookRound)
    lookCursor = start + round.count
    var result: [Int: DestinationFile] = [:], changed: [Int: Bool] = [:]
    for index in round {
      guard let place = arrived[index] else { continue }
      let file: DestinationFile?
      do { file = try await destination.look(at: paths[index], place: place) } catch {
        // Not now: the network, or a sign-in that waits. It's looked at again in the next round.
        continue
      }
      guard let file else {
        changed[index] = true
        continue
      }
      // A service that doesn't list sizes says -1.
      guard file.size < 0 || file.size == layout.files[index].length else {
        changed[index] = false
        continue
      }
      if let before = seen[index] ?? found[index], let then = before.modified, let now = file.modified, then != now {
        // Something touched it. Whole pieces are checked whenever they're read anyway; those proven before are again.
        forget(file: index)
      }
      found[index] = file
      result[index] = file
    }
    if !changed.isEmpty { markUnusable(changed) }
    return (result, changed)
  }

  private func markUnusable(_ files: [Int: Bool]) {
    let new = files.filter { unusable[$0.key] == nil }
    guard !new.isEmpty else { return }
    for (index, isGone) in new {
      unusable[index] = isGone
      found[index] = nil
      forget(file: index)
    }
    readableCache = nil
    report(.changed(new))
  }

  /// Lets go of what was read of a file's pieces, and of the version its proofs were tied to.
  private func forget(file index: Int) {
    versions[index] = nil
    readFrom[index] = nil
    generations[index, default: 0] += 1
    guard let range = layout.pieceRange(ofFile: index) else { return }
    for piece in range {
      proven[piece] = nil
      fresh.removeValue(forKey: piece)?.hold?.release()
    }
    windows.removeValue(forKey: index)?.hold?.release()
    drop(upcoming.removeValue(forKey: index))
  }

  // MARK: For peers

  /// A block a peer asked for: from this device if it's still here, otherwise through the session's cache from the service.
  func block(_ request: BlockRequest, peer: PeerKey, ahead: Int, cache: ReadCache) async -> Data? {
    let piece = request.piece
    guard piece >= 0, piece < layout.pieceCount else { return nil }
    if let stream, let data = try? await stream.read(piece: piece, offset: request.offset, length: request.length) { return data }
    guard readable()[piece] else { return nil }
    return await cache.block(request, of: torrent, peer: peer, ahead: ahead, pieceSize: layout.pieceSize(piece)) { [weak self] offset, length in
      await self?.bytes(of: piece, offset: offset, length: length)
    }
  }

  /// Bytes of a piece: from one that was read a moment ago, or read whole and checked now.
  func bytes(of piece: Int, offset: Int, length: Int) async -> Data? {
    let size = layout.pieceSize(piece)
    guard offset >= 0, length > 0, offset + length <= size else { return nil }
    tidy(now: .now)
    if fresh[piece] != nil { return handOut(piece, offset: offset, length: length) }
    if size > largestWhole {
      if proven[piece] == nil {
        // Peers ask for several extents of a piece at once, and it's read once for all of them.
        let task = proving[piece] ?? Task { await self.prove(piece) }
        proving[piece] = task
        let isProven = await task.value
        if proving[piece] == task { proving[piece] = nil }
        guard isProven else { return nil }
      }
      return await readTrusted(piece, offset: offset, length: length)
    }
    let task = flights[piece] ?? Task { await self.fetch(piece) }
    flights[piece] = task
    let data = await task.value
    // A later read of the same piece may have started another one meanwhile.
    if flights[piece] == task { flights[piece] = nil }
    guard data != nil else { return nil }
    // Someone else who waited for the same piece may have taken all of it already.
    if fresh[piece] != nil { return handOut(piece, offset: offset, length: length) }
    return data.flatMap { Self.slice($0, offset, length) }
  }

  /// Hands out some of a piece that was read, and lets it go once all of its blocks went.
  private func handOut(_ piece: Int, offset: Int, length: Int) -> Data? {
    guard var kept = fresh[piece], let bytes = Self.slice(kept.data, offset, length) else { return nil }
    for block in offset / Self.blockSize...(offset + length - 1) / Self.blockSize where block < kept.taken.count { kept.taken[block] = true }
    kept.used = .now
    if kept.taken.isComplete {
      fresh[piece] = nil
      kept.hold?.release()
    } else {
      fresh[piece] = kept
    }
    return bytes
  }

  /// Reads a whole piece and checks it. What's right waits for the rest of its blocks to be asked for.
  private func fetch(_ piece: Int) async -> Data? {
    let size = layout.pieceSize(piece)
    guard admits(Int64(size)) else { return nil }
    var hold: MemoryHold?
    if let memory {
      // Within what the transfer is promised: it's one piece, as for the pieces on their way.
      guard let room = await memory.take(size, as: .cache) else { return nil }
      hold = room
    }
    guard let data = await read(piece, offset: 0, length: size)?.data else {
      hold?.release()
      return nil
    }
    guard var hasher = PieceHasher(info: info, piece: piece) else {
      hold?.release()
      return nil
    }
    hasher.update(data)
    guard hasher.finish() == true else {
      hold?.release()
      changedPiece(piece)
      return nil
    }
    keep(piece, data, hold)
    return data
  }

  /// Proves a piece too large to hold a few megabytes at a time. Only then is any of it sent: while later reads say the
  /// versions of its files that these said, or where one of these didn't say, while its blocks are those hashed now.
  private func prove(_ piece: Int) async -> Bool {
    let size = layout.pieceSize(piece)
    guard admits(Int64(size)), var hasher = PieceHasher(info: info, piece: piece) else { return false }
    let before = fileGenerations(of: piece)
    var hashes = Data(capacity: (size + Self.blockSize - 1) / Self.blockSize * Self.hashLength)
    var isVouched = true
    var offset = 0
    // Each step but the last is whole blocks, so the hashes are of the blocks peers ask for.
    while offset < size {
      let count = min(Self.step, size - offset)
      let hold = await memory?.take(count, as: .cache)
      if memory != nil, hold == nil { return false }
      guard let part = await read(piece, offset: offset, length: count) else {
        hold?.release()
        return false
      }
      hasher.update(part.data)
      Self.hashBlocks(of: part.data, into: &hashes)
      isVouched = isVouched && part.isVouched
      hold?.release()
      offset += count
    }
    // One of its files was let go of meanwhile: what was read before that says nothing about what's there now.
    guard fileGenerations(of: piece) == before else { return false }
    guard hasher.finish() == true else {
      changedPiece(piece)
      return false
    }
    proven[piece] = Proof(hashes: isVouched ? nil : hashes, used: .now)
    if !isVouched { trimProofs(keeping: piece) }
    return true
  }

  /// Bytes of a piece that was proven, only if they're still what was proven. A read that says no version where the proof's
  /// reads did lets go of the proof, so that the piece is proven again before more of it is sent.
  private func readTrusted(_ piece: Int, offset: Int, length: Int) async -> Data? {
    guard let proof = proven[piece] else { return nil }
    let before = fileGenerations(of: piece)
    guard let hashes = proof.hashes else {
      guard admits(Int64(length)), let part = await read(piece, offset: offset, length: length) else { return nil }
      // One of its files was let go of meanwhile, and the proof with it.
      guard fileGenerations(of: piece) == before else { return nil }
      guard part.isVouched else {
        proven[piece] = nil
        return nil
      }
      return part.data
    }
    // Whole blocks, so that each can be compared with its hash.
    let start = offset / Self.blockSize * Self.blockSize
    let end = min((offset + length + Self.blockSize - 1) / Self.blockSize * Self.blockSize, layout.pieceSize(piece))
    guard admits(Int64(end - start)), let part = await read(piece, offset: start, length: end - start) else { return nil }
    guard Self.matches(part.data, hashes, fromBlock: start / Self.blockSize) else {
      changedPiece(piece)
      return nil
    }
    proven[piece]?.used = .now
    return Self.slice(part.data, offset - start, length)
  }

  /// How often each file of a piece was let go of.
  private func fileGenerations(of piece: Int) -> [Int] {
    layout.slices(piece: piece).filter { !$0.isPadding && $0.length > 0 }.map { generations[$0.fileIndex, default: 0] }
  }

  /// Keeps the hashes of proofs within `hashLimit`: those used longest ago go first.
  private func trimProofs(keeping piece: Int) {
    var total = proven.values.reduce(0) { $0 + ($1.hashes?.count ?? 0) }
    while total > Self.hashLimit, let oldest = proven.filter({ $0.key != piece && $0.value.hashes != nil }).min(by: { $0.value.used < $1.value.used }) {
      proven[oldest.key] = nil
      total -= oldest.value.hashes?.count ?? 0
    }
  }

  /// Appends the short hash of each block of bytes that start where a block does.
  private static func hashBlocks(of data: Data, into hashes: inout Data) {
    var start = data.startIndex
    while start < data.endIndex {
      let end = min(start + blockSize, data.endIndex)
      hashes.append(contentsOf: SHA256.hash(data: data[start..<end]).prefix(hashLength))
      start = end
    }
  }

  /// Whether bytes that start where block `first` does are, block by block, those whose hashes were kept.
  private static func matches(_ data: Data, _ hashes: Data, fromBlock first: Int) -> Bool {
    var start = data.startIndex, at = hashes.startIndex + first * hashLength
    while start < data.endIndex {
      let end = min(start + blockSize, data.endIndex)
      guard at + hashLength <= hashes.endIndex, SHA256.hash(data: data[start..<end]).prefix(hashLength).elementsEqual(hashes[at..<at + hashLength]) else {
        return false
      }
      start = end
      at += hashLength
    }
    return true
  }

  /// Some bytes of a piece, from each file they're in, with padding as zeros, and whether the service said for each that it
  /// read the version its file's proofs are tied to. Nil if they can't be read now.
  private func read(_ piece: Int, offset: Int, length: Int) async -> (data: Data, isVouched: Bool)? {
    var data = Data(capacity: length)
    var isVouched = true
    for slice in layout.slices(piece: piece, offset: offset, length: length) {
      if slice.isPadding {
        data.append(Data(count: slice.length))
        continue
      }
      guard let bytes = await read(file: slice.fileIndex, range: slice.fileOffset..<slice.fileOffset + Int64(slice.length)) else { return nil }
      data.append(bytes.data)
      isVouched = isVouched && bytes.isVouched
    }
    guard data.count == length else { return nil }
    return (data, isVouched)
  }

  /// Bytes of a file at the service, and whether the service said they're of the version the file's proofs are tied to.
  /// Bytes it says are of another version are never handed out: the file changed there, and its pieces aren't offered
  /// anymore. A file that fails is looked at again, to tell one that's gone or changed from one that can't be reached now.
  private func read(file index: Int, range: Range<Int64>) async -> (data: Data, isVouched: Bool)? {
    guard isUsable(file: index), let file = await lookUp(index), isUsable(file: index) else { return nil }
    // Found at another of a group's places than before: nothing proven of the other copy holds for this one.
    let member = file.member ?? -1
    if let before = readFrom[index], before != member { forget(file: index) }
    let generation = generations[index, default: 0]
    do {
      let bytes = try await destination.read(file, range: range)
      counted(bytes.data.count)
      // It was let go of meanwhile, such as after it was sent again, and these bytes say nothing about it now.
      guard generations[index, default: 0] == generation else { return nil }
      guard bytes.data.count == range.count, let isVouched = vouches(bytes.version, for: index) else {
        markUnusable([index: false])
        return nil
      }
      readFrom[index] = member
      return (bytes.data, isVouched)
    } catch {
      found[index] = nil
      if (destination.problem(with: error) ?? .temporary) == .temporary { return nil }
      _ = await lookUp(index)
      return nil
    }
  }

  /// Whether a read's version is the one a file's proofs are tied to: nil if it's another, so that the file isn't what was
  /// sent anymore, and false where that can't be told. The first version since the file was found that tells is the one.
  private func vouches(_ stated: DestinationVersion?, for index: Int) -> Bool? {
    guard let stated else { return false }
    if let size = stated.size, size != layout.files[index].length { return nil }
    guard stated.tag != nil || stated.modified != nil else { return false }
    guard let known = versions[index] else {
      versions[index] = stated
      return true
    }
    switch stated.compared(to: known) {
    case .other: return nil
    case .unknown: return false
    case .same:
      // What only this read says helps to tell the next ones.
      versions[index] = DestinationVersion(tag: known.tag ?? stated.tag, modified: known.modified ?? stated.modified, size: known.size ?? stated.size)
      return true
    }
  }

  /// What's there of a file, looked for the first time it's needed. One that's gone or another size can't be used.
  private func lookUp(_ index: Int) async -> DestinationFile? {
    if let known = found[index] { return known }
    guard let place = arrived[index] else { return nil }
    let file: DestinationFile?
    do { file = try await destination.look(at: paths[index], place: place) } catch { return nil }
    guard let file else {
      markUnusable([index: true])
      return nil
    }
    guard file.size < 0 || file.size == layout.files[index].length else {
      markUnusable([index: false])
      return nil
    }
    found[index] = file
    return file
  }

  /// A piece that was read isn't right. Its files aren't what was sent anymore, or one of them isn't.
  private func changedPiece(_ piece: Int) {
    let files = Set(layout.slices(piece: piece).filter { !$0.isPadding && $0.length > 0 }.map(\.fileIndex))
    markUnusable(Dictionary(uniqueKeysWithValues: files.map { ($0, false) }))
  }

  private func keep(_ piece: Int, _ data: Data, _ hold: MemoryHold?) {
    let blocks = (data.count + Self.blockSize - 1) / Self.blockSize
    fresh[piece] = Fresh(data: data, hold: hold, used: .now, taken: Bitfield(count: max(blocks, 1)))
    var total = fresh.values.reduce(0) { $0 + $1.data.count }
    // The ones used longest ago go first.
    while total > Self.freshLimit, let oldest = fresh.min(by: { $0.value.used < $1.value.used }), oldest.key != piece {
      fresh[oldest.key] = nil
      oldest.value.hold?.release()
      total -= oldest.value.data.count
    }
  }

  private func tidy(now: ContinuousClock.Instant) {
    for (piece, kept) in fresh where now - kept.used > Self.freshness {
      fresh[piece] = nil
      kept.hold?.release()
    }
  }

  /// Whether this much may be read for peers now. Once the month's limit is reached, that's said once.
  private func admits(_ bytes: Int64) -> Bool {
    if ledger.allows(bytes, by: account, limit: limit) { return true }
    if !isLimitReached {
      isLimitReached = true
      readableCache = nil
      report(.limitReached)
    }
    return false
  }

  private func counted(_ count: Int) {
    bytesRead += Int64(count)
    ledger.count(Int64(count), for: account)
  }

  private static func slice(_ data: Data, _ offset: Int, _ length: Int) -> Data? {
    guard offset >= 0, length > 0, offset + length <= data.count else { return nil }
    let start = data.startIndex + offset
    // A copy, so that what the cache keeps doesn't hold on to all of the piece.
    return Data(data[start..<start + length])
  }

  // MARK: For players

  /// Bytes of a file for a player, up to the end of their piece: from this device while they're here, the rest from the
  /// service, a step at a time with the next one on its way, so that the player doesn't notice where one ends and the
  /// other begins. Nil while neither has them.
  func fileBytes(file index: Int, offset: Int64, length: Int) async -> Data? {
    guard layout.files.indices.contains(index), offset >= 0, offset < layout.files[index].length, length > 0 else { return nil }
    let size = layout.files[index].length
    let span = layout.files[index].offset + offset
    let piece = Int(span / Int64(layout.pieceLength)), within = Int(span % Int64(layout.pieceLength))
    let take = Int(min(Int64(min(length, layout.pieceSize(piece) - within)), size - offset))
    if let stream, let data = try? await stream.read(piece: piece, offset: within, length: take) { return data }
    guard isUsable(file: index) else { return nil }
    return await played(index, offset: offset, length: take)
  }

  /// Whether a player can have these bytes now, from this device or from the service.
  func canPlay(file index: Int, offset: Int64, length: Int64) async -> Bool {
    guard layout.files.indices.contains(index), length > 0, offset >= 0 else { return false }
    if isUsable(file: index) { return true }
    guard let stream else { return false }
    let file = layout.files[index], end = min(offset + length, file.length)
    var position = offset
    while position < end {
      let span = file.offset + position
      let piece = Int(span / Int64(layout.pieceLength)), within = Int(span % Int64(layout.pieceLength))
      let take = Int(min(Int64(layout.pieceSize(piece) - within), end - position))
      guard (try? await stream.read(piece: piece, offset: within, length: take)) != nil else { return false }
      position += Int64(take)
    }
    return true
  }

  private func played(_ index: Int, offset: Int64, length: Int) async -> Data? {
    if let window = windows[index], offset >= window.start, offset + Int64(length) <= window.end {
      readAhead(index, after: window, at: offset)
      return Self.slice(window.data, Int(offset - window.start), length)
    }
    // The step that was read ahead, if it's the one.
    if let next = upcoming.removeValue(forKey: index), let window = await next.value {
      if offset >= window.start, offset + Int64(length) <= window.end {
        windows.removeValue(forKey: index)?.hold?.release()
        windows[index] = window
        readAhead(index, after: window, at: offset)
        return Self.slice(window.data, Int(offset - window.start), length)
      }
      // The player went somewhere else.
      window.hold?.release()
    }
    drop(upcoming.removeValue(forKey: index))
    windows.removeValue(forKey: index)?.hold?.release()
    guard let window = await step(index, from: offset, atLeast: length) else { return nil }
    windows[index] = window
    readAhead(index, after: window, at: offset)
    return Self.slice(window.data, Int(offset - window.start), length)
  }

  /// Once the player is half way through a step, the next one is read.
  private func readAhead(_ index: Int, after window: Window, at offset: Int64) {
    guard upcoming[index] == nil, window.end < layout.files[index].length, offset - window.start >= Int64(window.data.count / 2) else { return }
    let start = window.end
    upcoming[index] = Task { await self.step(index, from: start, atLeast: 1) }
  }

  /// A step of a file from the service, held in the transfer's account while there's room, or only what's needed now.
  private func step(_ index: Int, from offset: Int64, atLeast length: Int) async -> Window? {
    let size = layout.files[index].length
    var count = Int(min(Int64(Self.step), size - offset))
    var hold: MemoryHold?
    if let memory {
      hold = memory.takeNow(count, as: .cache)
      if hold == nil { count = min(length, count) }
    }
    guard count > 0, let bytes = await read(file: index, range: offset..<offset + Int64(count))?.data, !Task.isCancelled else {
      hold?.release()
      return nil
    }
    return Window(start: offset, data: bytes, hold: hold)
  }

  /// Stops a step that's read ahead, and gives back what it kept if it got that far.
  private func drop(_ task: Task<Window?, Never>?) {
    guard let task else { return }
    task.cancel()
    Task { await task.value?.hold?.release() }
  }

  // MARK: Stopping

  /// Lets go of everything it keeps, and stops what's on its way.
  func close() {
    for task in flights.values { task.cancel() }
    flights = [:]
    for task in proving.values { task.cancel() }
    proving = [:]
    proven = [:]
    for kept in fresh.values { kept.hold?.release() }
    fresh = [:]
    for task in upcoming.values { drop(task) }
    upcoming = [:]
    for window in windows.values { window.hold?.release() }
    windows = [:]
    stream = nil
  }

  // MARK: Storage, for the session's cache

  // It only ever reads for uploads and players; the transfer's files are kept by its stream.
  var contentURL: URL { URL(filePath: "/") }
  var renames: [Int: [String]] { [:] }
  func fileURL(_ index: Int) -> URL { URL(filePath: "/") }
  func write(piece: Int, offset: Int, data: Data) async throws { throw BlockNotKept() }
  func read(piece: Int, offset: Int, length: Int?) throws -> Data? {
    guard let kept = fresh[piece] else { return nil }
    return Self.slice(kept.data, offset, length ?? kept.data.count - offset)
  }
  func verify(piece: Int, info: TorrentInfo) -> Bool { false }
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield { readable() }
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int] { [] }
  func materializeEmptyFiles(wanted: Set<Int>) {}
  func renameFile(_ index: Int, to newName: String) throws {}
  func renameTorrent(to newName: String) throws {}
  func deleteData() async {}
  func flush() -> SyncResult { SyncResult() }
  func closeAll() async { close() }
}
