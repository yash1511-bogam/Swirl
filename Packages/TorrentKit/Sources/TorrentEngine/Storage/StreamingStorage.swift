import Foundation

/// Somewhere other than this Mac that a torrent's files go to, such as cloud storage.
public protocol TorrentDestination: Sendable {
  /// Starts a file, or continues it from a checkpoint.
  /// - Parameter path: The folders it's in, starting with the torrent's own, and its name.
  func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink
  /// Deletes a file that arrived earlier. One that's gone already is fine.
  /// - Parameter place: What its sink said about where it is, or nil if it arrived before that was noted.
  func delete(_ path: [String], size: Int64, place: String?) async throws
  /// What kind of problem an error is, for destinations that know better than the `isTemporary` they come with:
  /// see CloudTransfers.swift, which also has the standard that leaves it to `isTemporary`.
  func problem(with error: any Error) -> DestinationProblem?
  /// How many files it takes at once, side by side, each from its first byte to its last, as CloudStorage's
  /// `filesAtOnce` says for a service.
  var filesAtOnce: Int { get }
}

extension TorrentDestination {
  /// One after the other, which every destination can take.
  public var filesAtOnce: Int { 1 }
}

/// Thrown by a sink when what it had sent of its file is gone, such as after the service has thrown it away. The file starts again.
public struct UnfinishedFileIsGone: Error, LocalizedError {
  public init(_ reason: any Error) { errorDescription = reason.localizedDescription }
  /// For a file that goes to several places: what the others need to go on, so that only the one that forgot it starts again.
  init(_ reason: any Error, remaining: Data?) {
    self.init(reason)
    self.remaining = remaining
  }
  public var errorDescription: String?
  var remaining: Data?
}

/// Takes one file from its first byte to its last.
public protocol TorrentFileSink: Sendable {
  /// Where the first bytes belong when a file is continued. That's its end if all of it has arrived.
  var start: Int64 { get async }
  func write(_ data: Data) async throws
  /// Like `write`, for bytes whose memory is counted in the budget already. The sink keeps `hold` for as long as it keeps
  /// the bytes, and gives back as many as have safely arrived or were dropped, so nothing is counted twice on the way.
  /// `data` is handed over as it was kept, so its indices needn't start at zero, and `hold` can count a little more than
  /// `data` has, which goes back when the sink lets go of the hold.
  func write(_ data: Data, counted hold: MemoryHold) async throws
  /// How many bytes it has to be able to keep in memory at least, to get on.
  var memoryNeed: Int { get }
  func finish() async throws
  /// Gives up and removes what was sent.
  func cancel() async
  /// What's needed to continue later, if that's possible.
  func checkpoint() async -> Data?
  /// Where the file is, which can be another name than the one that was asked for.
  var place: String { get }
  /// How sure it is that the file arrived whole. Read once `finish()` has returned.
  var check: FileCheck { get }
}

/// What a torrent's content is kept in.
protocol TorrentStorage: Actor {
  var contentURL: URL { get }
  var renames: [Int: [String]] { get }
  func fileURL(_ index: Int) -> URL
  /// Keeps a block that arrived. A storage that checks blocks one by one throws `WrongBlock` for one that isn't right, and
  /// `BlockNotKept` for one it can't keep now.
  func write(piece: Int, offset: Int, data: Data) async throws
  func read(piece: Int, offset: Int, length: Int?) throws -> Data?
  func verify(piece: Int, info: TorrentInfo) -> Bool
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int]
  func materializeEmptyFiles(wanted: Set<Int>)
  func renameFile(_ index: Int, to newName: String) throws
  func renameTorrent(to newName: String) throws
  func deleteData() async
  func flush() -> SyncResult
  func closeAll() async
}

/// How often data couldn't be put on the disk so far, and why it failed last.
struct SyncResult: Sendable {
  var failures = 0
  var problem: StorageError?
}

extension DiskStorage: TorrentStorage {}

/// Which files have arrived at a destination, and how far the one after them got.
struct StreamProgress: Codable, Sendable, Equatable {
  var finished: Set<Int> = []
  var current: Int?
  var checkpoint: Data?
  /// Where the finished ones are. Files from before this was noted aren't in it.
  var places: [Int: String]?
  /// How sure the destination is that each finished one arrived whole.
  var checks: [Int: FileCheck]?
  /// The checked pieces that wait in the buffer on this device, kept for the next start.
  var buffer: PieceSpill.Saved?
  /// Files on their way beside `current`, where the destination takes several at once, with what each needs to go on
  ///. Earlier versions only know `current`, and send these again from their start.
  var alongside: [Int: Data]?
}

extension StreamProgress {
  /// The files on their way that are known: `current`, and those beside it that can go on from where they got to.
  var onTheirWay: Set<Int> {
    var files = Set(alongside?.keys.map { $0 } ?? [])
    if let current { files.insert(current) }
    return files
  }

  /// What a file on its way needs to go on, if anything.
  func checkpoint(of file: Int) -> Data? { file == current ? checkpoint : alongside?[file] }

  /// Notes a file as on its way, with what it needs to go on. The first one is `current`, as earlier versions know it.
  mutating func note(_ file: Int, checkpoint data: Data?) {
    if current == nil || current == file {
      current = file
      checkpoint = data
      alongside?[file] = nil
    } else if let data {
      alongside = (alongside ?? [:]).merging([file: data]) { $1 }
    } else {
      alongside?[file] = nil
    }
    if alongside?.isEmpty == true { alongside = nil }
  }

  /// A file that isn't on its way anymore, because it arrived. One beside it takes the place of `current`.
  mutating func forget(_ file: Int) {
    if current == file {
      current = alongside?.keys.min()
      checkpoint = nil
      if let next = current { checkpoint = alongside?.removeValue(forKey: next) }
    } else {
      alongside?[file] = nil
    }
    if alongside?.isEmpty == true { alongside = nil }
  }
}

/// Sends a torrent's files somewhere else while it downloads, without writing any of it to this Mac.
///
/// Uploads go from the first byte to the last, so pieces are asked for in that order. A piece is only asked for once room
/// for it was taken, and room is taken in the order the pieces are needed in, never for one after a piece that didn't get
/// any: what's kept can then always be sent, so a transfer never keeps room that it can't give back, and two transfers
/// never wait for each other. When the upload is slower than the download, the download waits for it. Nothing that wasn't
/// checked is ever sent. How a piece passes depends on its size (`Passage`):
///
/// - Pieces that fit in memory are kept whole, in parts, one for each file they belong to. Each part goes to its file's
///   sink as it is, with its room: nothing is copied on the way, and the room goes back once the destination has the part.
///   While the system is very short of memory, or the lowered limit can't hold a whole piece next to what the sink
///   needs, a piece that doesn't get room waits in the spill instead, which is made for the moment if there's none.
/// - Larger v1 pieces wait in an encrypted file on this device (`PieceSpill`), the one being sent and the next one, until
///   their SHA-1 says they're right. Memory only holds what's read from there for the sink, a megabyte at a time.
/// - Larger v2 and hybrid pieces pass block by block: each block is checked against its own hash, which peers prove
///   (`BlockProofs`), and goes to the sink as soon as it's its turn. Room is taken for runs of blocks in order, and only
///   blocks with room are asked for, so those that arrive early wait within it. No piece is ever held whole. A hybrid
///   piece whose blocks nobody can prove goes through the spill with its SHA-1 instead.
///
/// With a buffer on this device, checked pieces that have to wait for a slower upload move from memory to the spill,
/// which is as large as the buffer then, so that the window reaches further ahead and the download keeps going while the
/// upload catches up. What waits there stays when sending fails, so a retry needs nothing again, and when the transfer
/// stops it's kept for the next start if its key can be sealed with the device's key store. Every piece is read and
/// checked against its hash again before it's used then. Blocks of pieces that pass block by block wait there too once
/// they're proven, each by itself, but they're asked for again after sending failed or the transfer stopped: without
/// what was proven of their piece, they couldn't be trusted.
///
/// Where the destination takes several files at once (`filesAtOnce`), up to that many go side by side, each to its own
/// sink and each from its first byte to its last. Their pieces take turns in the window, one of each at a time, and
/// each file's pieces still get room in its own order, so a file that's slow keeps only its own share, and never holds
/// up what the others send next. The first file waits until what it needs can be promised; one beside it only opens while
/// that can be promised at once, next to room for another transfer, and while the system isn't short of memory.
actor StreamingStorage: TorrentStorage {
  enum Event: Sendable {
    /// It started, and knows which pieces it doesn't need.
    case began
    /// Something was sent, so there's room for more pieces.
    case advanced
    case finished
    /// It stopped. `isTemporary` problems are worth trying again after a while.
    case failed(message: String, isTemporary: Bool)
    /// It waits until there's memory for what the next file needs, and goes on by itself then.
    case waitingForMemory(String)
    /// Its pieces can't pass through this device's memory, so it can't go on.
    case piecesTooLarge(String)
    /// Its pieces wait on this device on their way, and there isn't room there for them. It stopped, and can go on once
    /// there's room.
    case waitingForSpace(String)
  }

  /// How a torrent's pieces can pass through memory on their way to a destination. This is the one place where it's
  /// decided whether they fit.
  enum Route: Equatable {
    /// Each piece is kept whole until it's checked and sent. The transfer's account has to be promised `need` bytes.
    case memory(need: Int)
    /// v1 pieces that are too large for memory wait in an encrypted file on this device until they're checked.
    case spill(need: Int)
    /// v2 and hybrid pieces that are too large for memory pass block by block.
    case blocks(need: Int)
    /// Not even a few blocks fit next to what the destination needs, so the transfer waits.
    case tooLarge

    /// What the transfer's account has to be promised, or nil if its pieces can't pass at all.
    var need: Int? {
      switch self {
      case .memory(let need), .spill(let need), .blocks(let need): need
      case .tooLarge: nil
      }
    }
  }

  /// How pieces pass, by their size.
  enum Passage: Equatable {
    /// Kept whole in memory.
    case whole
    /// v1 pieces larger than that: in the spill, until their SHA-1 says they're right.
    case spill
    /// v2 and hybrid pieces larger than that: block by block.
    case blocks
  }

  static func passage(pieceLength: Int, version: TorrentVersion, in budget: MemoryBudget) -> Passage {
    guard pieceLength > budget.largestPieceInMemory else { return .whole }
    return version == .v1 ? .spill : .blocks
  }

  /// What a transfer's account has to be promised: room for its peers and what its sink keeps, next to a whole piece, or
  /// next to the blocks that pass through when pieces are larger than memory can take.
  static func need(_ passage: Passage, pieceLength: Int, sink need: Int) -> Int {
    TransferNeeds.destination(pieceLength: passage == .whole ? pieceLength : passing, sink: need)
  }

  static func route(pieceLength: Int, version: TorrentVersion = .v1, sink need: Int = TransferNeeds.sink, in budget: MemoryBudget) -> Route {
    let kind = Self.passage(pieceLength: pieceLength, version: version, in: budget)
    let promise = Self.need(kind, pieceLength: pieceLength, sink: need)
    guard promise <= budget.largestPromise else { return .tooLarge }
    switch kind {
    case .whole: return .memory(need: promise)
    case .spill: return .spill(need: promise)
    case .blocks: return .blocks(need: promise)
    }
  }

  /// How a torrent's pieces pass, for the files that are still to be sent: only the pieces they have bytes in count.
  static func route(for info: TorrentInfo, files: Set<Int>, sink need: Int = TransferNeeds.sink, in budget: MemoryBudget) -> Route {
    route(pieceLength: largestPiece(of: info, files: files, in: budget), version: info.version, sink: need, in: budget)
  }

  /// What a transfer's account has to be promised now. While the limit can't hold a whole piece next to what the sink
  /// needs, as when the system is very short of memory, pieces that would be kept whole wait on this device instead, so
  /// that a transfer can still start and get on: only what passes through memory has to be promised then.
  static func needNow(_ route: Route, version: TorrentVersion, sink need: Int = TransferNeeds.sink, in budget: MemoryBudget) -> Int? {
    // Only pieces with a SHA-1 can wait there: the hashes of v2 pieces can arrive after the transfer began.
    guard case .memory(let whole) = route, whole > budget.limit, version != .v2 else { return route.need }
    return min(whole, Self.need(.spill, pieceLength: 0, sink: need))
  }

  /// The largest piece that these files have bytes in, which is what has to pass. Only worked out when it matters.
  static func largestPiece(of info: TorrentInfo, files: Set<Int>, in budget: MemoryBudget) -> Int {
    guard info.pieceLength > budget.largestPieceInMemory else { return info.pieceLength }
    return PieceSpill.largestPiece(of: info, files: files) ?? info.pieceLength
  }

  /// What the blocks of pieces that are too large for memory need at least on their way: what's read from the spill
  /// for the sink, or the blocks that wait for their turn.
  static let passing = 4 << 20
  /// What's read from the spill at once.
  static let chunk = 1 << 20
  /// Blocks that pass one by one take their room in runs of this many, a megabyte.
  static let run = 64
  /// How long a block waits for the hashes that prove it, before it's let go and asked for again.
  static let proofPatience = BlockProofs.patience * 2
  private static let blockSize = Merkle.blockSize

  /// Why a transfer to a destination waits for memory, in the words people see.
  static var waitingNotice: String { String(localized: "Other transfers are using the memory it needs.") }
  static var tooLargeNotice: String {
    String(localized: "Its pieces are too large for this device’s memory. Choose a folder on this device for it instead.")
  }

  private enum Keeping {
    case whole, spilled, blocks
  }

  /// A piece that has room, in memory or in the spill. Its bytes are only made once its first block arrives.
  private struct Piece {
    let size: Int
    var keeping = Keeping.whole
    /// A whole piece's room for all of it. Parts that go to their sink take their share along.
    var hold: MemoryHold?
    /// A whole piece's parts, one for each file the piece belongs to, padding included, in their order. Empty until a
    /// block arrived.
    var parts: [Part] = []
    /// It passed its check, or for one that passes block by block, all of its blocks arrived and are right.
    var isVerified = false
    /// Changes whenever a piece is taken again, so that a block that waited for its proof can tell.
    var serial: UInt64 = 0
    var blocks: Blocks?
  }

  private struct Part {
    /// Where it starts within the piece.
    let offset: Int
    let file: Int
    /// Nil once it went to its file's sink.
    var data: Data?
  }

  /// A piece that passes block by block.
  private struct Blocks {
    /// Its blocks with data. What follows them is only padding, which isn't needed.
    let count: Int
    /// The first one that's still needed. Those before it were passed on, or weren't needed when it was taken.
    var first: Int
    /// Blocks from `first` up to here have room, and may be asked for.
    var end: Int
    /// The room of those blocks, by run.
    var room: [Int: MemoryHold] = [:]
    /// Blocks that are right and wait for their turn.
    var ready: [Int: Data] = [:]
    /// Blocks that are right and wait for their turn in the buffer on this device, and what they take there.
    var stored = Set<Int>()
    var storedBytes = 0
    var arrived: Bitfield
    /// When it was taken, or when a block of it last arrived.
    var lastProgress = ContinuousClock.now

    init(count: Int, first: Int) {
      self.count = count
      self.first = min(max(first, 0), count)
      end = self.first
      arrived = Bitfield(count: count)
    }
  }

  /// A block that waits for its proof.
  private struct Waiter {
    let deadline: ContinuousClock.Instant
    let continuation: CheckedContinuation<Bool, Never>
  }

  /// Its pieces can't pass through this device's memory.
  private struct TooLarge: Error {}
  /// The transfer stopped while this waited for memory, or it was closed before a file was opened.
  private struct Stopped: Error {}
  /// An error of one file on its way, which says which one it was.
  private struct Failure: Error {
    let file: Int
    let error: any Error
  }

  /// A file on its way: where it got to, its sink, and what sends to it.
  private struct Lane {
    var position: Int64
    let sink: any TorrentFileSink
    /// What its sink needs at least, which is promised next to what the others' need.
    let need: Int
    var sender: Task<Void, Never>?
  }

  /// Never more files at once than this, whatever a destination says.
  static let mostAtOnce = 4

  let layout: StorageLayout
  private let info: TorrentInfo
  private var destination: any TorrentDestination
  private var name: String
  private let isMultiFile: Bool
  private var paths: [[String]]
  private var isTemporary: @Sendable (any Error) -> Bool
  private let report: @Sendable (Event) -> Void
  /// The transfer's account. Without one, as when only deleting, nothing is counted.
  private let memory: TransferMemory?
  /// What proves single blocks, for pieces that pass block by block. It's the controller's, which asks peers.
  private let proofs: BlockProofs?
  /// Where the spill is made, and what's free there.
  private let spillRoot: URL
  private let freeSpace: @Sendable (URL) -> Int64?
  /// How large the buffer on this device may be, between the download and the upload. Nil without one.
  let bufferSize: Int64?
  /// Seals the buffer's key when what waits in it is kept for the next start.
  private let sealing: KeySealing?
  /// A buffer that was kept from an earlier start, until it's taken up again or dropped.
  private var keptBuffer: PieceSpill.Saved?
  /// The limits for what goes to the cloud.
  private let limiter: LimiterChain?
  /// What went to the destination, for how fast the upload goes.
  private var meter = SpeedMeter()
  /// What stopped it last, until it begins again.
  private(set) var problem: DestinationProblem?
  /// It stopped for good and can't be begun again, so that a new one reads what was saved.
  private(set) var isClosed = false
  /// When what waits in the buffer was last noted in the progress.
  private var bufferNoted = ContinuousClock.now - .seconds(60)

  private var wanted: Set<Int> = []
  private(set) var progress: StreamProgress
  /// The files on their way, by their number, each with its own sink.
  private var lanes: [Int: Lane] = [:]
  /// Files that are being opened at the destination, and what opens those that go beside the others.
  private var opening: Set<Int> = []
  private var opener: Task<Void, Never>?
  /// What sent files that can't be continued without it before sending stopped, so that they can be given up.
  private var idleSinks: [Int: any TorrentFileSink] = [:]
  /// Pieces that have room: some are arriving, some are complete and wait to be sent.
  private var pieces: [Int: Piece] = [:]
  /// Changes whenever sending starts afresh, so an older attempt notices that it's over.
  private var generation = 0
  /// Whether the next file waits until what its sink needs can be promised.
  private(set) var isWaitingForMemory = false
  /// How its pieces pass, worked out afresh whenever it begins.
  private(set) var passage = Passage.whole
  /// The largest piece the files still to be sent have bytes in, which decides how pieces pass.
  private var largest = 0
  /// Where pieces that are too large for memory wait while they're checked, when some of them do.
  private var spill: PieceSpill?
  private var serials: UInt64 = 0
  /// Blocks that wait for their proofs, by piece.
  private var waiters: [Int: [Waiter]] = [:]
  /// What was sent block by block since the window was last looked at again.
  private var sentSinceAnnounce = 0
  /// What the last sink that was opened needs, which decides whether a whole piece fits next to it, and what's promised
  /// for the next one before it's open.
  private var sinkNeed = TransferNeeds.sink
  /// The spill was only made because whole pieces didn't fit in memory for a while, and goes once nothing waits in it.
  private var isMakeshiftSpill = false
  /// Giving up a file that couldn't be continued when the transfer stopped, which has to be over before it's opened again.
  private var givingUp: Task<Void, Never>?
  /// Sinks that were given up while sending went on, by file, such as one opened beside the others that then got no room.
  /// The file is only opened again once its sink has ended: services remove what a sink sent by the file's name, which a
  /// new sink of the file can have too.
  private var endings: [Int: Task<Void, Never>] = [:]
  /// How many openings of each file at the destination are under way, also of attempts that are over. The file is only
  /// opened again once they've ended: one of an attempt that's over gives up what it opened first.
  private var openings: [Int: Int] = [:]
  /// What waits for the openings of a file to end.
  private var whenOpened: [Int: [CheckedContinuation<Void, Never>]] = [:]
  /// Waits for memory of files that are opened as the only one on their way. They end as soon as sending stops, so that what
  /// was opened of a file is given up then, rather than once there's memory.
  private var memoryWaits: Set<Task<Bool, Never>> = []
  /// What the stream it took the place of still ends at the destination (`stillEnding`). Nothing is opened before that's over.
  private var inherited: Task<Void, Never>?
  /// Pieces fetched again for a player, which the upload doesn't keep (ReplayPieces.swift).
  nonisolated let replay = ReplayPieces()

  /// - Parameters:
  ///   - proofs: What proves single blocks of v2 and hybrid pieces that are too large for memory.
  ///   - spillRoot: Where pieces that are too large for memory wait.
  ///   - freeSpace: What's free on the disk of a folder, which tests choose.
  ///   - buffer: How large the buffer on this device may be, or nil for none.
  ///   - sealing: Seals the buffer's key, so that what waits in it is kept for the next start.
  ///   - limiter: The limits for what goes to the cloud.
  ///   - earlier: What the stream it takes the place of still ends at the destination (`stillEnding`), which it waits for
  ///     before it opens anything there.
  init(
    info: TorrentInfo, destination: any TorrentDestination, progress: StreamProgress, renames: [Int: [String]] = [:], memory: TransferMemory? = nil,
    proofs: BlockProofs? = nil, spillRoot: URL = PieceSpill.folder, freeSpace: @escaping @Sendable (URL) -> Int64? = { PieceSpill.availableSpace(at: $0) },
    buffer: Int64? = nil, sealing: KeySealing? = nil, limiter: LimiterChain? = nil, after earlier: Task<Void, Never>? = nil,
    isTemporary: @escaping @Sendable (any Error) -> Bool, report: @escaping @Sendable (Event) -> Void
  ) {
    layout = StorageLayout(info: info)
    self.info = info
    self.destination = destination
    self.progress = progress
    inherited = earlier
    self.isTemporary = isTemporary
    self.report = report
    self.memory = memory
    self.proofs = proofs
    self.spillRoot = spillRoot
    self.freeSpace = freeSpace
    bufferSize = buffer
    self.sealing = sealing
    self.limiter = limiter
    keptBuffer = progress.buffer
    name = info.name
    isMultiFile = info.isMultiFile
    paths = info.files.map(\.path)
    for (index, path) in renames where paths.indices.contains(index) {
      let safe = PathSanitizer.path(path)
      if !safe.isEmpty { paths[index] = safe }
    }
  }

  // MARK: Sending

  /// Opens the next files and works out what's needed. Whatever was in memory or in the spill is dropped, but for the
  /// checked pieces that wait in the buffer.
  func begin(wanted: Set<Int>) async {
    // One that was closed stays closed: the controller let it go, maybe for a new stream in its place, and a call that
    // reaches it late, such as when hashes arrive, mustn't open its files beside that one's.
    guard !isClosed else { return }
    generation += 1
    let current = generation
    // Attempts that are still under way end by themselves, and mustn't keep the next one from starting.
    stopSending()
    problem = nil
    // What waits in the buffer is still checked, and most likely still wanted.
    dropAll(keepingBuffer: bufferSize != nil)
    if bufferSize == nil { closeSpill() }
    idleSinks = [:]
    self.wanted = wanted
    if let memory {
      largest = Self.largestPiece(of: info, files: wanted.subtracting(progress.finished), in: memory.budget)
      passage = Self.passage(pieceLength: largest, version: info.version, in: memory.budget)
    } else {
      largest = layout.pieceLength
      passage = .whole
    }
    // Blocks that wait for their proofs are checked again as soon as more hashes arrive.
    if passage == .blocks { proofs?.whenProven { [weak self] piece in Task { await self?.proven(piece) } } }
    do {
      // Before anything is opened at the destination: without room on this device for its pieces, it can't go on.
      try openSpill()
      try await openFirst(current)
      guard generation == current, !isClosed else { return }
      if isDone { closeSpill() }
      settleBuffer()
      report(isDone ? .finished : .began)
      // More files beside the first, where the destination takes them.
      fill()
    } catch {
      await stopped(by: error, current)
    }
  }

  /// Other files were chosen. Those being sent are finished first.
  func change(wanted: Set<Int>) async {
    guard !isClosed else { return }
    self.wanted = wanted
    if lanes.isEmpty, opening.isEmpty { return await begin(wanted: wanted) }
    fill()
    report(.advanced)
  }

  private func announce() { report(isDone ? .finished : .advanced) }

  /// Whether every wanted file has arrived, and nothing is on its way or being opened.
  private var isDone: Bool { lanes.isEmpty && opening.isEmpty && nextToOpen == nil }

  /// Sending stops where it is: what sends to each file, what opens more of them, and what waits for memory to open one.
  /// Each ends by itself.
  private func stopSending() {
    for lane in lanes.values { lane.sender?.cancel() }
    opener?.cancel()
    opener = nil
    for wait in memoryWaits { wait.cancel() }
    memoryWaits = []
    lanes = [:]
    opening = []
  }

  /// Makes the spill for a transfer whose pieces wait on this device, once it's clear that there's room there for them.
  /// - Throws: `PieceSpill.OutOfSpace` if there isn't, which says how much is missing.
  private func openSpill() throws {
    guard let memory else { return }
    let usesSpill = passage == .spill || passage == .blocks && info.version == .hybrid
    // The buffer, for whole pieces and for blocks that were proven by themselves.
    let buffers = bufferSize != nil
    guard usesSpill || buffers else {
      closeSpill()
      dropKeptBuffer()
      return
    }
    // One that's open already keeps what waits in it.
    if spill != nil { return }
    let files = wanted.subtracting(progress.finished)
    let space = PieceSpill.space(for: info, files: files, largestInMemory: memory.budget.largestPieceInMemory, root: spillRoot, free: freeSpace)
    // Large pieces need their two places in any case, the rest of the buffer only where there's room.
    if let space, !space.isEnough { throw PieceSpill.OutOfSpace(space: space) }
    if buffers, let bufferSize {
      let each = PieceSpill.space(ofPiece: largest)
      // As many pieces as its size allows, but never more than are kept for the next start.
      let capacity = max(PieceSpill.capacity, Int(min(bufferSize / max(each, 1), Int64(PieceSpill.mostKept))))
      let saved = keptBuffer
      keptBuffer = nil
      // A kept buffer is only taken up again with the key store that sealed it. Otherwise what's in it can't be read.
      var made = saved.flatMap { saved in
        sealing.flatMap { try? PieceSpill(info: info, root: spillRoot, capacity: capacity, reserving: Int64(capacity) * each, reopening: saved, sealing: $0) }
      }
      if made == nil, let saved { PieceSpill.remove(saved, in: spillRoot) }
      if made == nil { made = try? PieceSpill(info: info, root: spillRoot, capacity: capacity, reserving: Int64(capacity) * each) }
      if let made {
        spill = made
        return
      }
    } else {
      dropKeptBuffer()
    }
    guard let space else { return }
    spill = try PieceSpill(info: info, root: spillRoot, reserving: space.needed)
  }

  /// Removes the spill's files at once, also what waits in the buffer.
  private func closeSpill() {
    isMakeshiftSpill = false
    guard let spill else { return }
    spill.close()
    self.spill = nil
    progress.buffer = nil
  }

  /// A buffer kept from an earlier start that won't be taken up again goes.
  private func dropKeptBuffer() {
    if let keptBuffer { PieceSpill.remove(keptBuffer, in: spillRoot) }
    keptBuffer = nil
    if spill == nil { progress.buffer = nil }
  }

  /// After it began: checked pieces that wait in the buffer and are still needed count as here, the others go.
  private func settleBuffer() {
    guard let spill else { return }
    var needed = Set<Int>()
    walk { piece, _ in
      needed.insert(piece)
      return true
    }
    for piece in spill.pieceNumbers {
      if !needed.contains(piece) {
        release(piece)
        spill.drop(piece: piece)
      } else if pieces[piece] == nil {
        guard spill.verdict(of: piece) == true else {
          spill.drop(piece: piece)
          continue
        }
        serials += 1
        pieces[piece] = Piece(size: layout.pieceSize(piece), keeping: .spilled, isVerified: true, serial: serials)
      }
    }
  }

  /// What waits in the buffer stays on this device for the next start, if its key can be sealed, and is noted in the
  /// progress. Without that it goes with the rest.
  private func keepBuffer() {
    guard let spill, bufferSize != nil, let sealing, let saved = spill.saved(sealing: sealing) else { return }
    progress.buffer = saved
    spill.suspend()
    self.spill = nil
    for (index, kept) in pieces where kept.keeping == .spilled { pieces[index] = nil }
  }

  /// The destination can be reached in another way now, such as after its connection was renewed. Sending stops, and
  /// `begin` goes on from where it got to, with what waits in the buffer.
  func reconnect(_ destination: any TorrentDestination, isTemporary: @escaping @Sendable (any Error) -> Bool) async {
    await remember()
    generation += 1
    for (index, lane) in lanes where progress.checkpoint(of: index) == nil { idleSinks[index] = lane.sink }
    stopSending()
    self.destination = destination
    self.isTemporary = isTemporary
  }

  /// Opens files until one is on its way, waiting for what it needs if it has to, or until nothing is left to send.
  private func openFirst(_ current: Int) async throws {
    while generation == current, lanes.isEmpty, let next = nextToOpen {
      do { _ = try await open(next, current, waiting: true) } catch { throw Failure(file: next, error: error) }
    }
  }

  /// Opens files beside those on their way while the destination takes more, and what they need can be promised at once.
  private func openBeside(_ current: Int) async {
    do {
      while generation == current, !lanes.isEmpty, lanes.count < filesAtOnce, let next = nextToOpen {
        let isOpen: Bool
        do { isOpen = try await open(next, current, waiting: false) } catch { throw Failure(file: next, error: error) }
        guard isOpen else { break }
        announce()
      }
      // The others may all have arrived meanwhile. Then the next one waits for its room, as the first one does.
      if generation == current, lanes.isEmpty, nextToOpen != nil {
        try await openFirst(current)
        if generation == current { announce() }
      }
    } catch {
      await stopped(by: error, current)
    }
  }

  /// Opens more files beside those on their way, one task at a time, where the destination takes more of them at once.
  private func fill() {
    guard !isClosed, opener == nil, opening.isEmpty, !lanes.isEmpty, lanes.count < filesAtOnce, nextToOpen != nil else { return }
    let current = generation
    opener = Task(priority: .utility) {
      await openBeside(current)
      if generation == current { opener = nil }
    }
  }

  /// How many files go at once.
  private var filesAtOnce: Int { min(max(destination.filesAtOnce, 1), Self.mostAtOnce) }

  /// The next file to open: one that was on its way already, so that it goes on from where it got to, or else the first
  /// that's still to be sent.
  private var nextToOpen: Int? {
    let left = wanted.subtracting(progress.finished).subtracting(lanes.keys).subtracting(opening)
    return progress.onTheirWay.intersection(left).min() ?? left.min()
  }

  /// Opens a file at the destination and puts it on its way, once what its sink needs can be promised next to what the
  /// others' need.
  /// - Parameter waiting: Whether it waits for that, as the only file on its way does. One beside others only opens while
  ///   it can be promised at once (`promiseBeside`).
  /// - Returns: Whether it's on its way now, or had arrived already. False if there's no room for it now, or sending
  ///   started afresh meanwhile.
  private func open(_ next: Int, _ current: Int, waiting: Bool) async throws -> Bool {
    // What a sink needs is only known once it's open, so meanwhile what the last one needed is promised for it.
    if !waiting, !promiseBeside(sinkNeed) { return false }
    opening.insert(next)
    defer { if generation == current { opening.remove(next) } }
    // A sink of the file that was given up ends first, so that what it removes can't be what the new one sends. So does an
    // opening of the file by an attempt that's over, which gives up what it opened.
    await ended(next)
    guard generation == current else { return false }
    // It may have been closed meanwhile, and then opens nothing anymore (`begin`).
    guard !isClosed else { throw Stopped() }
    // Until this one is over, the file isn't opened again, also not by a later attempt or by the stream after this one.
    openings[next, default: 0] += 1
    defer { openingEnded(next) }
    let checkpoint = progress.checkpoint(of: next)
    let size = layout.files[next].length
    let target = path(of: next)
    let sink: any TorrentFileSink
    do {
      // The destination counts what it keeps for the file in the transfer's account.
      sink = try await TransferMemoryScope.$current.withValue(memory) {
        try await destination.open(target, size: size, resuming: checkpoint)
      }
    } catch {
      if !waiting { repromise() }
      throw error
    }
    // Sending started afresh meanwhile. A file that was only just begun isn't left behind at the destination.
    guard generation == current else {
      if checkpoint == nil { giveUp(next, sink) }
      return false
    }
    let start = await sink.start
    guard generation == current else {
      if checkpoint == nil { giveUp(next, sink) }
      return false
    }
    if start >= size {
      try await sink.finish()
      guard generation == current else { return false }
      arrived(next, at: sink.place, check: sink.check)
      if !waiting { repromise() }
      return true
    }
    do {
      if waiting {
        try await promise(for: sink, current)
      } else if !promiseBeside(sink.memoryNeed) {
        // It needs more than the last one did, and that isn't there now. A file that was only just begun isn't left
        // behind at the destination.
        if checkpoint == nil { giveUp(next, sink) }
        repromise()
        return false
      }
    } catch {
      // A file that was only just begun isn't left behind at the destination. One that's continued keeps its checkpoint.
      if checkpoint == nil { giveUp(next, sink) }
      throw error
    }
    guard generation == current else { return false }
    sinkNeed = sink.memoryNeed
    lanes[next] = Lane(position: min(start, size), sink: sink, need: sink.memoryNeed)
    progress.note(next, checkpoint: checkpoint)
    sendWhatIsReady()
    return true
  }

  /// Gives up a file's sink while sending goes on. Until that's over, the file isn't opened again (`ended`).
  private func giveUp(_ file: Int, _ sink: any TorrentFileSink) {
    let earlier = endings[file]
    endings[file] = Task {
      await earlier?.value
      await sink.cancel()
    }
  }

  /// Waits until the sinks of a file that were given up have ended, those given up when it last stopped, and what the stream
  /// before this one still had to end. Openings of the file by attempts that are over end first, and give up what they opened.
  private func ended(_ file: Int) async {
    if let inherited {
      await inherited.value
      if self.inherited == inherited { self.inherited = nil }
    }
    if let giving = givingUp {
      await giving.value
      if givingUp == giving { givingUp = nil }
    }
    while true {
      if openings[file] != nil {
        await withCheckedContinuation { whenOpened[file, default: []].append($0) }
      } else if let ending = endings[file] {
        await ending.value
        if endings[file] == ending { endings[file] = nil }
      } else {
        return
      }
    }
  }

  /// An opening of a file ended. Once it was the last one, what waits for them goes on.
  private func openingEnded(_ file: Int) {
    let left = (openings[file] ?? 1) - 1
    openings[file] = left > 0 ? left : nil
    guard left <= 0 else { return }
    for waiter in whenOpened.removeValue(forKey: file) ?? [] { waiter.resume() }
  }

  /// What still ends of its files at the destination: sinks that were given up, files that were being opened, and what the
  /// stream before it left. Nil if nothing does. A stream that takes its place waits for it before it opens anything there
  /// (`TorrentController.openStream`), because services remove what a sink sent by the file's name, which the new
  /// stream's sinks have too.
  func stillEnding() -> Task<Void, Never>? {
    guard inherited != nil || givingUp != nil || !openings.isEmpty || !endings.isEmpty else { return nil }
    return Task { await settle() }
  }

  /// Waits until nothing of its files ends at the destination anymore.
  private func settle() async {
    while true {
      if let inherited {
        await inherited.value
        if self.inherited == inherited { self.inherited = nil }
      } else if let giving = givingUp {
        await giving.value
        if givingUp == giving { givingUp = nil }
      } else if let file = openings.keys.first {
        await withCheckedContinuation { whenOpened[file, default: []].append($0) }
      } else if let file = endings.keys.first, let ending = endings[file] {
        await ending.value
        if endings[file] == ending { endings[file] = nil }
      } else {
        return
      }
    }
  }

  /// What the sink needs has to be promised next to room for a piece, or for the blocks that pass through, before it gets
  /// anything. Otherwise the sink could keep all the room while it waits for the rest of a part, and the next piece could
  /// wait for room forever.
  private func promise(for sink: any TorrentFileSink, _ current: Int) async throws {
    guard let memory else { return }
    let budget = memory.budget
    sinkNeed = sink.memoryNeed
    guard Self.need(passage, pieceLength: largest, sink: sinkNeed) <= budget.largestPromise else { throw TooLarge() }
    // Next to what the sinks of other files on their way need, if there are any.
    let need = promised(sinks: lanesNeed + sinkNeed, in: budget)
    // Less than before gives the rest to others.
    if budget.open(memory.owner, guaranteed: need, creating: false) { return }
    guard budget.isOpen(memory.owner) else { throw Stopped() }
    isWaitingForMemory = true
    defer { isWaitingForMemory = false }
    report(.waitingForMemory(Self.waitingNotice))
    // In a task of its own, which ends as soon as sending stops (`stopSending`): until then, what was opened of the file
    // couldn't be given up, and the file couldn't be opened again.
    let owner = memory.owner
    let wait = Task { await budget.openWhenPossible(owner, guaranteed: need, creating: false) }
    memoryWaits.insert(wait)
    let isOpen = await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
    memoryWaits.remove(wait)
    guard isOpen, generation == current else { throw Stopped() }
  }

  /// What the account has to be promised for sinks that need this much together: room for one piece next to them, or for
  /// the blocks that pass through. While the limit can't hold a whole piece next to them, as when the system is very short
  /// of memory, pieces that would be kept whole wait on this device instead, so only what passes through memory has to be
  /// promised until there's room again.
  private func promised(sinks: Int, in budget: MemoryBudget) -> Int {
    let whole = Self.need(passage, pieceLength: largest, sink: sinks)
    guard passage == .whole, whole > budget.limit, info.version != .v2 else { return whole }
    return Self.need(.spill, pieceLength: largest, sink: sinks)
  }

  /// Promises what one more file beside those on their way needs, if that fits at once next to room for another transfer
  /// like this one, while the system isn't short of memory and whole pieces fit. Without an account nothing is
  /// counted, and it always fits.
  private func promiseBeside(_ need: Int) -> Bool {
    guard let memory else { return true }
    let budget = memory.budget
    guard budget.pressure == .normal, !budget.isLowOnFreeMemory, !isCramped else { return false }
    let total = promised(sinks: lanesNeed + need, in: budget)
    guard total <= budget.largestPromise else { return false }
    return budget.open(memory.owner, guaranteed: total, creating: false, leaving: Self.need(passage, pieceLength: largest, sink: need))
  }

  /// What's promised follows the files on their way: less once fewer of them are, so that the rest goes to others.
  private func repromise() {
    guard let memory, !lanes.isEmpty else { return }
    memory.budget.open(memory.owner, guaranteed: promised(sinks: lanesNeed, in: memory.budget), creating: false)
  }

  /// What the sinks of the files on their way need together.
  private var lanesNeed: Int { lanes.values.reduce(0) { $0 + $1.need } }

  /// What decides whether a whole piece fits next to the sinks: theirs, or the last one's between files.
  private var sinksNeed: Int { lanes.isEmpty ? sinkNeed : lanesNeed }

  private func path(of index: Int) -> [String] { isMultiFile ? [name] + paths[index] : paths[index] }

  private func arrived(_ index: Int, at place: String, check: FileCheck) {
    progress.forget(index)
    progress.finished.insert(index)
    progress.places = (progress.places ?? [:]).merging([index: place]) { $1 }
    progress.checks = (progress.checks ?? [:]).merging([index: check]) { $1 }
  }

  /// Goes through the pieces in the order they're needed: the rest of each file on its way, one piece of each in turn, and
  /// once all of them have room, the files that come after them. A piece that two files share comes once. When `visit`
  /// says no, the file it was visited for gets no further, and the files after them get nothing.
  /// - Parameter visit: Also told the file on its way that the piece is visited for, or nil for one that comes after them.
  private func walk(_ visit: (_ piece: Int, _ file: Int?) -> Bool) {
    guard !lanes.isEmpty else { return }
    // Where each file on its way got to, and its last piece.
    var cursors: [(file: Int, next: Int, last: Int)] = lanes.keys.sorted().compactMap { file -> (file: Int, next: Int, last: Int)? in
      guard let range = layout.pieceRange(ofFile: file), let lane = lanes[file] else { return nil }
      let next = layout.piece(forFile: file, offset: min(lane.position, layout.files[file].length - 1))
      return (file: file, next: next, last: range.upperBound)
    }
    var seen = Set<Int>(), refused = Set<Int>(), isComplete = true
    while !cursors.isEmpty {
      var index = 0
      while index < cursors.count {
        var cursor = cursors[index]
        // A piece shared with a file that was visited before is taken care of there, unless it got no room there.
        while cursor.next <= cursor.last, seen.contains(cursor.next), !refused.contains(cursor.next) { cursor.next += 1 }
        guard cursor.next <= cursor.last, !refused.contains(cursor.next) else {
          if cursor.next <= cursor.last { isComplete = false }
          cursors.remove(at: index)
          continue
        }
        let piece = cursor.next
        seen.insert(piece)
        cursor.next += 1
        cursors[index] = cursor
        if visit(piece, cursor.file) {
          index += 1
        } else {
          refused.insert(piece)
          isComplete = false
          cursors.remove(at: index)
        }
      }
    }
    guard isComplete else { return }
    for next in wanted.subtracting(progress.finished).subtracting(lanes.keys).sorted() {
      guard let range = layout.pieceRange(ofFile: next) else { continue }
      for piece in range where seen.insert(piece).inserted {
        if !visit(piece, nil) { return }
      }
    }
  }

  /// Whether a piece still has bytes to send: for a file on its way, where it got to or after, or for one still to come.
  private func isNeeded(_ piece: Int) -> Bool {
    layout.slices(piece: piece).contains { slice in
      let index = slice.fileIndex
      // A file on its way needs it while it hasn't got past it, also if it isn't wanted anymore: it's finished first.
      if let lane = lanes[index] { return layout.piece(forFile: index, offset: min(lane.position, layout.files[index].length - 1)) <= piece }
      return wanted.contains(index) && !progress.finished.contains(index)
    }
  }

  /// How much may wait in memory for this transfer: as much as fits the window of earlier versions, or less while
  /// memory is short, but always one piece, or for larger ones what passes through.
  private var windowLimit: Int {
    let budget = memory.map { $0.budget.limit / 4 } ?? .max
    return max(passage == .whole ? largest : Self.passing, min(48 << 20, budget))
  }

  /// Takes room for the next pieces, in order, as long as there's some and the window isn't full. While the system is
  /// short of memory it takes no more than one piece at a time, or what passes through, so that nothing new is asked for
  /// but what keeps it going.
  /// - Returns: Whether it took any.
  @discardableResult
  func grow() -> Bool {
    expireWaits(now: .now)
    promiseWholeAgain()
    // A spill that was only made while whole pieces didn't fit goes once nothing waits in it.
    if isMakeshiftSpill, !isCramped, !pieces.values.contains(where: { $0.keeping == .spilled }) { closeSpill() }
    // More files beside those on their way, once there's room for them.
    fill()
    var held = 0, spilled = 0, isGrown = false
    // What each file on its way has in memory so far.
    var own: [Int: Int] = [:]
    let isShort = (memory?.budget.pressure ?? .normal) > .normal
    walk { piece, file in
      let mine = file.map { own[$0, default: 0] }
      if pieces[piece] == nil {
        // Never for a piece after one that didn't get room: what's kept has to be what's sent next.
        guard let new = take(piece, held: held, own: mine, spilled: spilled, isShort: isShort) else { return false }
        pieces[piece] = new
        if new.keeping == .blocks, !widen(piece, held: held, own: mine, isShort: isShort) {
          pieces[piece] = nil
          return false
        }
        isGrown = true
      } else if pieces[piece]?.keeping == .blocks, widen(piece, held: held, own: mine, isShort: isShort) {
        isGrown = true
      }
      guard let kept = pieces[piece] else { return false }
      let inMemory: Int
      switch kept.keeping {
      case .whole: inMemory = kept.size
      case .spilled:
        // It waits on the disk, not in memory.
        spilled += 1
        return true
      case .blocks:
        guard let blocks = kept.blocks else { return false }
        inMemory = Self.inMemory(kept.size, blocks)
      }
      held += inMemory
      if let file { own[file, default: 0] += inMemory }
      // The next piece of a file only once this one has room for all that's left of it.
      return kept.blocks.map { $0.end == $0.count } ?? true
    }
    return isGrown
  }

  /// Room for a piece that has none yet, the way it passes: all of it in memory, a place in the spill, or nothing yet for
  /// one that passes block by block, which `widen` takes room for. Nil if there isn't any.
  /// - Parameter own: What the file on its way that it's taken for has in memory already, or nil for a file after them.
  private func take(_ piece: Int, held: Int, own: Int?, spilled: Int, isShort: Bool) -> Piece? {
    guard let way = keeping(of: piece) else { return nil }
    let size = layout.pieceSize(piece)
    serials += 1
    switch way {
    case .whole:
      // Each file on its way gets a piece also when the window is full, so that none of them waits for another.
      guard held == 0 || (!isShort && (own == 0 || held + size <= windowLimit)) else { return nil }
      guard let memory else { return Piece(size: size, serial: serials) }
      // Behind one that waits on this device, it would take the room that one needs to pass through memory, and neither
      // would ever get on.
      if spilled > 0, isCramped { return makeshiftPlace(for: piece, size: size, spilled: spilled) }
      if let hold = memory.takeNow(size, as: .pieces) { return Piece(size: size, hold: hold, serial: serials) }
      return isCramped ? makeshiftPlace(for: piece, size: size, spilled: spilled) : nil
    case .spilled:
      guard let spill, spilled < spill.limit else { return nil }
      // A place that a piece needed later took, kept from an earlier start, goes to the one that's needed sooner.
      guard spill.hasRoom(for: piece) || evictLater(than: piece) else { return nil }
      return Piece(size: size, keeping: .spilled, serial: serials)
    case .blocks:
      guard let place = info.v2Place(ofPiece: piece), place.blocks > 0 else { return nil }
      return Piece(size: size, keeping: .blocks, serial: serials, blocks: Blocks(count: place.blocks, first: firstBlock(of: piece)))
    }
  }

  /// Drops the checked piece in the buffer that's needed last, if that's after this one, so that this one gets its place.
  private func evictLater(than piece: Int) -> Bool {
    var order: [Int] = []
    walk { next, _ in
      order.append(next)
      return true
    }
    guard let at = order.firstIndex(of: piece),
      let last = order[(at + 1)...].last(where: { pieces[$0]?.keeping == .spilled && pieces[$0]?.isVerified == true })
    else { return false }
    release(last)
    return true
  }

  /// Whether room for a whole piece can't be counted on now next to what the sink keeps: while the system is very
  /// short of memory, while the limit is lower than that, or while the account is promised less. A piece that doesn't get
  /// room in memory then waits on this device instead, and passes through memory a megabyte at a time, so that one
  /// transfer always gets on within the lowered limit, as long as that holds what its sink needs and a few megabytes.
  /// Only pieces with a SHA-1 wait there, which the spill can always check: the hashes of v2 pieces can arrive after the
  /// transfer began.
  private var isCramped: Bool {
    guard let memory, passage == .whole, info.version != .v2 else { return false }
    let whole = Self.need(.whole, pieceLength: largest, sink: sinksNeed)
    return memory.budget.pressure == .critical || memory.budget.limit < whole || (memory.guaranteed ?? 0) < whole
  }

  /// A place in the spill for a piece that can't wait whole in memory now. Without a spill, one is made for the moment if
  /// this device has room for two pieces.
  private func makeshiftPlace(for piece: Int, size: Int, spilled: Int) -> Piece? {
    if spill == nil {
      let needed = Int64(PieceSpill.capacity) * PieceSpill.space(ofPiece: largest)
      if let free = PieceSpill.freeForBuffers(root: spillRoot, free: freeSpace), free < needed { return nil }
      guard let made = try? PieceSpill(info: info, root: spillRoot, reserving: needed) else { return nil }
      spill = made
      isMakeshiftSpill = true
    }
    guard let spill, spilled < spill.limit, spill.hasRoom(for: piece) || evictLater(than: piece) else { return nil }
    return Piece(size: size, keeping: .spilled, serial: serials)
  }

  /// Promises room for a whole piece next to the sink again once the limit allows it, after less was promised while
  /// memory was short. Until then, pieces that don't get room wait on this device.
  private func promiseWholeAgain() {
    guard let memory, passage == .whole, !lanes.isEmpty, memory.budget.pressure < .critical else { return }
    let whole = Self.need(.whole, pieceLength: largest, sink: lanesNeed)
    guard let promised = memory.guaranteed, promised < whole, whole <= memory.budget.limit else { return }
    memory.budget.open(memory.owner, guaranteed: whole, creating: false)
  }

  /// How a piece passes, decided when it's taken. Nil while that can't be said yet.
  private func keeping(of piece: Int) -> Keeping? {
    switch passage {
    case .whole: return .whole
    case .spill: return .spilled
    case .blocks:
      let isInTree = info.v2Place(ofPiece: piece) != nil
      guard info.version == .hybrid else { return isInTree ? .blocks : nil }
      // A hybrid piece whose blocks nobody can prove has its SHA-1 checked in the spill, like one whose halves don't line
      // up. While it isn't known who has it, it waits, so that it isn't put on the disk for nothing.
      guard isInTree else { return .spilled }
      return proofs?.mayProve(piece).map { $0 ? Keeping.blocks : Keeping.spilled }
    }
  }

  /// The block a file on its way got to, if it's in this piece, or else the piece's first.
  private func firstBlock(of piece: Int) -> Int { blockAtPosition(in: piece) ?? 0 }

  /// The block a file on its way got to, if it's in this piece. Pieces that pass block by block belong to one file.
  private func blockAtPosition(in piece: Int) -> Int? {
    let start = Int64(piece) * Int64(layout.pieceLength), end = start + Int64(layout.pieceSize(piece))
    for (file, lane) in lanes {
      let at = layout.files[file].offset + lane.position
      if at >= start, at < end { return Int(at - start) / Self.blockSize }
    }
    return nil
  }

  /// The pieces the files on their way got to, which they send now.
  private var piecesAtPositions: Set<Int> {
    Set(lanes.map { file, lane in layout.piece(forFile: file, offset: min(lane.position, max(layout.files[file].length - 1, 0))) })
  }

  /// Takes room for more blocks of a piece that passes block by block, a run at a time, in order, as long as there's some
  /// and the window isn't full.
  /// - Parameters:
  ///   - held: What the pieces before it have in memory.
  ///   - own: What the file on its way that it's taken for has of that, or nil for a file after them.
  /// - Returns: Whether it took any.
  private func widen(_ piece: Int, held: Int, own: Int?, isShort: Bool) -> Bool {
    guard var kept = pieces[piece], var blocks = kept.blocks else { return false }
    var isWider = false
    while blocks.end < blocks.count {
      let next = min((blocks.end / Self.run + 1) * Self.run, blocks.count)
      let size = Self.bytes(kept.size, blocks.end..<next)
      let mine = Self.inMemory(kept.size, blocks) + size
      let total = held + mine
      // What passes through is there for each file on its way, also when the window is full, unless memory is short.
      let isOwnShare = own.map { $0 + mine <= Self.passing } ?? false
      guard total <= Self.passing || (!isShort && (total <= windowLimit || isOwnShare)) else { break }
      if let memory {
        guard let room = memory.takeNow(size, as: .spill) else { break }
        blocks.room[blocks.end / Self.run] = room
      }
      blocks.end = next
      isWider = true
    }
    kept.blocks = blocks
    pieces[piece] = kept
    return isWider
  }

  /// What some blocks of a piece of `size` bytes take: 16 KiB each, the piece's last one less.
  private static func bytes(_ size: Int, _ blocks: Range<Int>) -> Int {
    guard !blocks.isEmpty else { return 0 }
    return min(blocks.upperBound * blockSize, size) - blocks.lowerBound * blockSize
  }

  /// What a piece that passes block by block has room for in memory: its blocks from `first` to `end`, but for those that
  /// wait in the buffer, which are always among them.
  private static func inMemory(_ size: Int, _ blocks: Blocks) -> Int { max(bytes(size, blocks.first..<blocks.end) - blocks.storedBytes, 0) }

  /// The pieces to ask for now, the next ones first: those that have room and haven't arrived yet. For those that pass
  /// block by block, also which of their blocks.
  func plan() -> (pieces: [Int], blocks: [Int: BlockWindow]) {
    grow()
    var result: [Int] = [], windows: [Int: BlockWindow] = [:]
    walk { piece, _ in
      guard let kept = pieces[piece] else { return false }
      if !kept.isVerified { result.append(piece) }
      if let blocks = kept.blocks { windows[piece] = BlockWindow(needed: blocks.first..<blocks.count, allowed: blocks.first..<blocks.end) }
      return true
    }
    // What a player needs that the upload doesn't have, after it.
    for piece in replay.wanted where pieces[piece] == nil && !result.contains(piece) { result.append(piece) }
    return (result, windows)
  }

  /// Checked pieces that can be sent to peers from here now: those that wait whole in memory, and those in the buffer.
  /// Not those that are being sent to the destination, which leave in a moment.
  func offerable() -> Bitfield {
    var result = Bitfield(count: layout.pieceCount)
    let current = piecesAtPositions
    for (piece, kept) in pieces where kept.isVerified && !current.contains(piece) {
      switch kept.keeping {
      case .whole: if !kept.parts.isEmpty, kept.parts.allSatisfy({ $0.data != nil }) { result[piece] = true }
      case .spilled: if spill?.verdict(of: piece) == true { result[piece] = true }
      case .blocks: break
      }
    }
    return result
  }

  /// The pieces to ask for now, the next ones first.
  func window() -> [Int] { plan().pieces }

  /// Whether a piece has room, so that what arrives for it is kept.
  func holds(_ piece: Int) -> Bool { pieces[piece] != nil || replay.holds(piece) }

  /// Pieces that don't have to be downloaded: they arrived, or are here waiting to be sent.
  func have() -> Bitfield {
    var have = sent()
    for (piece, kept) in pieces where kept.isVerified { have[piece] = true }
    return have
  }

  /// Pieces whose wanted parts have all arrived at the destination.
  func sent() -> Bitfield {
    var result = Bitfield(count: layout.pieceCount)
    for index in layout.files.indices where !layout.files[index].isPadding && layout.files[index].length > 0 {
      guard let range = layout.pieceRange(ofFile: index), progress.finished.contains(index) || lanes[index] != nil else { continue }
      if progress.finished.contains(index) {
        for piece in range { result[piece] = true }
      } else if let lane = lanes[index] {
        let next = layout.piece(forFile: index, offset: min(lane.position, layout.files[index].length - 1))
        for piece in range where piece < next { result[piece] = true }
      }
    }
    // A piece shared with a file that's still to come is needed again for that one.
    for index in wanted.subtracting(progress.finished) {
      guard let range = layout.pieceRange(ofFile: index) else { continue }
      if let lane = lanes[index] {
        let next = layout.piece(forFile: index, offset: min(lane.position, layout.files[index].length - 1))
        for piece in range where piece >= next { result[piece] = false }
      } else {
        for piece in range { result[piece] = false }
      }
    }
    return result
  }

  /// A piece passed its check, so it can be sent as soon as it's its turn.
  func accept(piece: Int) {
    guard let kept = pieces[piece] else { return replay.accept(piece) }
    switch kept.keeping {
    case .whole: guard !kept.parts.isEmpty else { return }
    case .spilled: guard spill?.verdict(of: piece) == true else { return }
    case .blocks: guard let blocks = kept.blocks, Self.allArrived(blocks) else { return }
    }
    pieces[piece]?.isVerified = true
    park(piece)
    sendWhatIsReady()
  }

  /// A checked piece that has to wait for the upload moves to the buffer on this device, so that its memory goes to the
  /// next pieces and the download keeps going. Only once the window in memory is half full, which means the upload
  /// is slower than the download, and never the piece that's being sent. The spill hashes it again as it's written, so
  /// only what's right is kept. If the disk can't take it, it waits in memory as it would without a buffer.
  private func park(_ piece: Int) {
    guard bufferSize != nil, let spill, let kept = pieces[piece], kept.keeping == .whole, kept.isVerified, !kept.parts.isEmpty,
      kept.parts.allSatisfy({ $0.data != nil }), !piecesAtPositions.contains(piece), memoryHeld * 2 >= windowLimit, spill.hasRoom(for: piece)
    else { return }
    do {
      var offset = 0
      while offset < kept.size {
        let length = min(Self.blockSize, kept.size - offset)
        guard try spill.write(piece: piece, offset: offset, data: bytes(of: kept, at: offset, length: length)) else { return spill.drop(piece: piece) }
        offset += length
      }
    } catch {
      return spill.drop(piece: piece)
    }
    guard spill.verdict(of: piece) == true, var moved = pieces[piece], moved.serial == kept.serial else { return spill.drop(piece: piece) }
    moved.hold?.release()
    moved.hold = nil
    moved.parts = []
    moved.keeping = .spilled
    pieces[piece] = moved
  }

  /// Some bytes of a whole piece, from its parts.
  private func bytes(of kept: Piece, at offset: Int, length: Int) -> Data {
    var result = Data(capacity: length)
    for part in kept.parts {
      guard let data = part.data else { continue }
      let start = max(offset, part.offset), end = min(offset + length, part.offset + data.count)
      guard start < end else { continue }
      result.append(data[(data.startIndex + start - part.offset)..<(data.startIndex + end - part.offset)])
    }
    return result
  }

  /// What whole pieces keep in memory.
  private var memoryHeld: Int { pieces.values.reduce(0) { $0 + ($1.keeping == .whole ? $1.size : 0) } }

  private static func allArrived(_ blocks: Blocks) -> Bool { (blocks.first..<blocks.count).allSatisfy { blocks.arrived[$0] } }

  /// Each file on its way that isn't being sent to now is, from where it got to, as far as its pieces are here.
  private func sendWhatIsReady() {
    let current = generation
    for (file, lane) in lanes where lane.sender == nil {
      lanes[file]?.sender = Task(priority: .utility) {
        do { try await send(file, current) } catch { await stopped(by: error, current, file: file) }
        if generation == current { lanes[file]?.sender = nil }
      }
    }
  }

  private func send(_ file: Int, _ current: Int) async throws {
    while generation == current, let lane = lanes[file] {
      let length = layout.files[file].length
      let piece = layout.piece(forFile: file, offset: min(lane.position, length - 1))
      guard let kept = pieces[piece] else { return }
      // Where the file got to within the piece.
      let within = Int(layout.files[file].offset + lane.position - Int64(piece) * Int64(layout.pieceLength))
      let sent: Int?
      switch kept.keeping {
      case .whole: sent = try await sendWhole(piece, kept, file: file, at: lane.position, within: within, to: lane.sink)
      case .spilled: sent = try await sendSpilled(piece, file: file, within: within, to: lane.sink, current)
      case .blocks: sent = try await sendBlock(piece, file: file, at: lane.position, within: within, to: lane.sink, current)
      }
      guard let count = sent, generation == current, var moved = lanes[file] else { return }
      moved.position += Int64(count)
      lanes[file] = moved
      if moved.position >= length {
        try await moved.sink.finish()
        guard generation == current else { return }
        arrived(file, at: moved.sink.place, check: moved.sink.check)
        lanes[file] = nil
        if !isNeeded(piece) { release(piece) }
        // The next file takes its place: as the only one on its way it waits for its room, beside others it opens while
        // there's room for it. One that's being opened beside them already goes on as the first if it has to.
        if lanes.isEmpty, opener == nil { try await openFirst(current) } else { repromise(); fill() }
        guard generation == current else { return }
        // Everything has arrived, so nothing waits on this device anymore.
        if isDone { closeSpill() }
        return announce()
      }
      let next = layout.piece(forFile: file, offset: min(moved.position, length - 1))
      if next != piece, !isNeeded(piece) { release(piece) }
      // A block is too little to look at the window again for each time.
      sentSinceAnnounce += count
      if kept.keeping != .blocks || next != piece || sentSinceAnnounce >= Self.chunk {
        sentSinceAnnounce = 0
        announce()
      }
    }
  }

  /// The part of a whole piece that belongs to the file goes with its room. Nil if it isn't checked yet.
  /// - Parameter position: Where the file got to.
  private func sendWhole(_ piece: Int, _ kept: Piece, file: Int, at position: Int64, within: Int, to sink: any TorrentFileSink) async throws -> Int? {
    guard kept.isVerified else { return nil }
    guard let index = kept.parts.firstIndex(where: { $0.file == file }), let data = kept.parts[index].data else {
      // Nothing of the file is left in it, which shouldn't happen. It's asked for again rather than sent with a gap.
      pieces.removeValue(forKey: piece)?.hold?.release()
      announce()
      return nil
    }
    // Where the file got to within its part, which is after the part's start only when the file was continued.
    let skip = min(max(within - kept.parts[index].offset, 0), data.count)
    let count = Int(min(Int64(data.count - skip), layout.files[file].length - position))
    // The part leaves with its room: the sink gives that back once the destination has it.
    pieces[piece]?.parts[index].data = nil
    let room = kept.hold?.split(data.count, as: .uploads)
    if count > 0 {
      let bytes = skip == 0 && count == data.count ? data : data[(data.startIndex + skip)..<(data.startIndex + skip + count)]
      try await pass(bytes, room: room, to: sink)
    }
    return max(count, 0)
  }

  /// The next megabyte of the file from a piece in the spill, read only once the piece passed its check, with room that
  /// goes along to the sink. Nil if it hasn't passed yet.
  private func sendSpilled(_ piece: Int, file: Int, within: Int, to sink: any TorrentFileSink, _ current: Int) async throws -> Int? {
    guard pieces[piece]?.isVerified == true, spill != nil else { return nil }
    let fileEnd = layout.files[file].offset + layout.files[file].length - Int64(piece) * Int64(layout.pieceLength)
    let count = min(Self.chunk, Int(min(Int64(layout.pieceSize(piece)), fileEnd)) - within)
    guard count > 0 else {
      // Nothing of the file is left in it, which shouldn't happen. It's asked for again rather than sent with a gap.
      release(piece)
      announce()
      return nil
    }
    var room: MemoryHold?
    if let memory {
      // Taken while it's read and sent: what a slow sink still keeps comes back first.
      guard let taken = await memory.take(count, as: .spill) else { throw Stopped() }
      room = taken
    }
    guard generation == current, pieces[piece]?.isVerified == true, let spill else {
      room?.release()
      return nil
    }
    let bytes: Data
    do {
      guard let read = try spill.read(piece: piece, offset: within, length: count) else {
        room?.release()
        return nil
      }
      bytes = read
    } catch is PieceSpill.Damaged {
      // What waited on the disk changed since it was checked. It's downloaded again rather than sent.
      room?.release()
      reload(piece)
      return nil
    }
    try await pass(bytes, room: room.map { $0.split($0.bytes, as: .uploads) }, to: sink)
    return count
  }

  /// Hands bytes to the sink within the limit for what goes to the cloud, and counts them for the upload's speed. With a
  /// limit, they go in steps that it lets through at once, each with its share of the room.
  private func pass(_ bytes: Data, room: MemoryHold?, to sink: any TorrentFileSink) async throws {
    guard let limiter, let rate = limiter.limiters.compactMap(\.rate).min() else {
      if let room { try await sink.write(bytes, counted: room) } else { try await sink.write(bytes) }
      meter.record(bytes.count)
      return
    }
    let step = max(min(Self.chunk, rate), 1)
    var offset = 0
    while offset < bytes.count {
      let count = min(step, bytes.count - offset)
      let part = bytes[(bytes.startIndex + offset)..<(bytes.startIndex + offset + count)]
      await limiter.acquire(count)
      let isLast = offset + count == bytes.count
      if let room { try await sink.write(part, counted: isLast ? room : room.split(count)) } else { try await sink.write(part) }
      meter.record(count)
      offset += count
    }
    if bytes.isEmpty { room?.release() }
  }

  /// The block the file got to, as soon as it's here, with its room. Nil until then. One that waits in the buffer is read
  /// from there, with room that's taken for it again.
  private func sendBlock(_ piece: Int, file: Int, at position: Int64, within: Int, to sink: any TorrentFileSink, _ current: Int) async throws -> Int? {
    guard let kept = pieces[piece], let waiting = kept.blocks else { return nil }
    let block = within / Self.blockSize
    var room: MemoryHold?
    let data: Data
    if waiting.stored.contains(block) {
      guard let read = try await stored(block, of: piece, serial: kept.serial, current) else { return nil }
      data = read.data
      room = read.room
    } else {
      guard let ready = waiting.ready[block] else { return nil }
      data = ready
    }
    guard var now = pieces[piece], now.serial == kept.serial, var blocks = now.blocks else {
      room?.release()
      return nil
    }
    blocks.ready[block] = nil
    if blocks.stored.remove(block) != nil { blocks.storedBytes -= data.count }
    // Only after the start of the block when the file was continued, and only up to the end of the file.
    let skip = min(within - block * Self.blockSize, data.count)
    let count = Int(min(Int64(data.count - skip), layout.files[file].length - position))
    let run = block / Self.run
    if room == nil { room = blocks.room[run]?.split(data.count, as: .uploads) }
    // A run that's all on its way gives back whatever is left of its room.
    if block + 1 == blocks.count || (block + 1) % Self.run == 0 { blocks.room.removeValue(forKey: run)?.release() }
    blocks.first = max(blocks.first, block + 1)
    now.blocks = blocks
    pieces[piece] = now
    if count > 0 {
      let bytes = skip == 0 && count == data.count ? data : data[(data.startIndex + skip)..<(data.startIndex + skip + count)]
      try await pass(bytes, room: room, to: sink)
    } else {
      room?.release()
    }
    return max(count, 0)
  }

  /// A block that waits in the buffer, read once room for it was taken again. Nil if that's no use anymore. If it changed
  /// on the disk since it was proven, its piece is asked for again from where the file got to.
  private func stored(_ block: Int, of piece: Int, serial: UInt64, _ current: Int) async throws -> (data: Data, room: MemoryHold?)? {
    let length = Self.bytes(layout.pieceSize(piece), block..<block + 1)
    var room: MemoryHold?
    if let memory {
      // Taken while it's read and sent: what a slow sink still keeps comes back first.
      guard let taken = await memory.take(length, as: .spill) else { throw Stopped() }
      room = taken
    }
    guard generation == current, let kept = pieces[piece], kept.serial == serial, kept.blocks?.stored.contains(block) == true, let spill else {
      room?.release()
      return nil
    }
    let data: Data?
    do { data = try spill.readChecked(piece: piece, offset: block * Self.blockSize) } catch is PieceSpill.Damaged { data = nil }
    guard let data, data.count == length else {
      room?.release()
      release(piece)
      announce()
      return nil
    }
    return (data, room.map { $0.split($0.bytes, as: .uploads) })
  }

  /// Stops sending after an error.
  /// - Parameter file: The file on its way it came from, if it's known, for one that the destination forgot.
  private func stopped(by failure: any Error, _ current: Int, file: Int? = nil) async {
    guard generation == current else { return }
    let error = (failure as? Failure)?.error ?? failure
    let failed = (failure as? Failure)?.file ?? file
    if error is Stopped { return }
    if error is TooLarge { return report(.piecesTooLarge(Self.tooLargeNotice)) }
    let problem = DestinationProblem.of(error, at: destination, isTemporary: isTemporary)
    let gone = problem == .lost ? failed : nil
    // Only the places that forgot the file start it again: what others have of it stays theirs, and so does what the
    // other files on their way have.
    await remember(except: gone)
    guard generation == current else { return }
    if let gone { progress.note(gone, checkpoint: (error as? UnfinishedFileIsGone)?.remaining) }
    generation += 1
    self.problem = problem
    // With a checkpoint a file can be continued or removed without its sink, and whatever that kept is let go.
    for (index, lane) in lanes where index != gone && progress.checkpoint(of: index) == nil { idleSinks[index] = lane.sink }
    stopSending()
    let full = error as? PieceSpill.OutOfSpace
    // What waits in the buffer is there for the next try, unless this device has no room for it.
    dropAll(keepingBuffer: bufferSize != nil && full == nil)
    if bufferSize == nil || full != nil { closeSpill() }
    if let full { return report(.waitingForSpace(full.errorDescription ?? error.localizedDescription)) }
    // Problems that wait for someone aren't the end of it either: they're tried again, and explained meanwhile.
    ProblemLog.note(.cloud, error)
    report(.failed(message: error.localizedDescription, isTemporary: problem != .permanent))
  }

  /// Notes how far the files on their way safely got.
  @discardableResult
  func remember() async -> StreamProgress {
    await remember(except: nil)
    return progress
  }

  /// The same, but for one file whose checkpoint isn't any use anymore.
  private func remember(except skipped: Int?) async {
    let current = generation
    for (index, lane) in lanes where index != skipped {
      guard let checkpoint = await lane.sink.checkpoint() else { continue }
      // It may have arrived meanwhile, or sending started afresh.
      guard generation == current, lanes[index] != nil else { continue }
      progress.note(index, checkpoint: checkpoint)
    }
    // What waits in the buffer, so that it's taken up again if the app ends now. Not more often than every few seconds,
    // because this is asked whenever something was sent; what's noted a little late is checked at the next start anyway.
    if let spill, bufferSize != nil, let sealing, ContinuousClock.now - bufferNoted >= .seconds(10) {
      progress.buffer = spill.saved(sealing: sealing)
      bufferNoted = .now
    }
  }

  // MARK: Pieces on their way

  func write(piece: Int, offset: Int, data: Data) async throws {
    // What arrives for a piece without room was asked for before its room was given back, and isn't kept, unless a player
    // waits for it.
    guard let kept = pieces[piece] else {
      replay.write(piece: piece, offset: offset, data: data)
      return
    }
    switch kept.keeping {
    case .whole: writeWhole(piece, offset: offset, data: data)
    case .spilled: try await writeSpilled(piece, offset: offset, data: data)
    case .blocks: try await writeBlock(piece, offset: offset, data: data)
    }
  }

  private func writeWhole(_ piece: Int, offset: Int, data: Data) {
    guard var kept = pieces[piece], !kept.isVerified, offset >= 0, offset + data.count <= kept.size else { return }
    pieces[piece] = nil  // Leaves one copy to change.
    if kept.parts.isEmpty { kept.parts = parts(of: piece) }
    for index in kept.parts.indices {
      let start = max(offset, kept.parts[index].offset), end = min(offset + data.count, kept.parts[index].offset + (kept.parts[index].data?.count ?? 0))
      guard start < end else { continue }
      let from = data.startIndex + start - offset, at = start - kept.parts[index].offset
      kept.parts[index].data?.replaceSubrange(at..<at + end - start, with: data[from..<from + end - start])
    }
    pieces[piece] = kept
  }

  /// A part for each file a piece belongs to, so that each can go to its own sink and be let go of by itself.
  private func parts(of piece: Int) -> [Part] {
    var offset = 0
    return layout.slices(piece: piece).map { slice in
      defer { offset += slice.length }
      return Part(offset: offset, file: slice.fileIndex, data: Data(count: slice.length))
    }
  }

  /// A block of a piece that waits on the disk. The spill hashes it as the blocks come.
  private func writeSpilled(_ piece: Int, offset: Int, data: Data) async throws {
    guard let spill, pieces[piece]?.isVerified == false else { return }
    let isKept: Bool
    do {
      isKept = try spill.write(piece: piece, offset: offset, data: data)
    } catch is PieceSpill.Damaged {
      // What was kept of it can't be trusted. It's asked for again from the start, and nobody is blamed for it.
      spill.drop(piece: piece)
      pieces[piece] = nil
      announce()
      return
    } catch {
      // Without room on this device it waits until there's some. Anything else stops it.
      await stopped(by: error, generation)
      throw BlockNotKept()
    }
    // No more pieces are taken than the spill holds, so this shouldn't happen.
    if !isKept { throw BlockNotKept() }
  }

  /// A block of a piece that passes block by block. It's checked against its proof, and passed on as soon as it's its
  /// turn. One whose proof hasn't arrived waits for it, for a while at most, within the room it has.
  /// - Throws: `WrongBlock` if it isn't the piece's, `BlockNotKept` if it couldn't be kept.
  private func writeBlock(_ piece: Int, offset: Int, data: Data) async throws {
    guard let kept = pieces[piece], let blocks = kept.blocks else { return }
    guard offset >= 0, offset < kept.size, offset % Self.blockSize == 0, data.count == min(Self.blockSize, kept.size - offset) else { throw WrongBlock() }
    let block = offset / Self.blockSize
    // Padding after the blocks with data isn't needed, and blocks that were passed on already aren't either.
    guard block < blocks.count, block >= blocks.first, !blocks.arrived[block] else { return }
    guard block < blocks.end, let proofs else { throw BlockNotKept() }
    let serial = kept.serial, deadline = ContinuousClock.now + Self.proofPatience
    var verdict = proofs.check(piece: piece, offset: offset, block: data)
    while verdict == .unknown {
      guard await waitForProof(of: piece, until: deadline) else { throw BlockNotKept() }
      // Anything may have changed meanwhile.
      guard let again = pieces[piece], again.serial == serial, let still = again.blocks, block >= still.first, block < still.end else { throw BlockNotKept() }
      if still.arrived[block] { return }
      verdict = proofs.check(piece: piece, offset: offset, block: data)
    }
    guard verdict == .right else { throw WrongBlock() }
    guard var now = pieces[piece], now.serial == serial, var current = now.blocks, !current.arrived[block] else { return }
    current.arrived[block] = true
    current.ready[block] = data
    current.lastProgress = .now
    now.blocks = current
    pieces[piece] = now
    // Sending only goes on once the block it waits for is here. One that has to wait may wait in the buffer.
    if blockAtPosition(in: piece) == block { sendWhatIsReady() } else { parkBlock(block, of: piece) }
  }

  /// A checked block that has to wait for a slower upload moves to the buffer on this device, as whole pieces do, so that
  /// its room goes to the blocks after it and the download keeps going. Only once the blocks in memory fill half the
  /// window, which means the upload is slower than the download, and only while the buffer has room for its piece. If the
  /// disk can't take it, it waits in memory.
  private func parkBlock(_ block: Int, of piece: Int) {
    guard bufferSize != nil, let spill, var kept = pieces[piece], var blocks = kept.blocks, let data = blocks.ready[block],
      blocksHeld * 2 >= windowLimit, (try? spill.storeChecked(piece: piece, offset: block * Self.blockSize, data: data)) == true
    else { return }
    blocks.ready[block] = nil
    blocks.stored.insert(block)
    blocks.storedBytes += data.count
    // Its share of its run's room goes back, and is taken again when it's sent.
    blocks.room[block / Self.run]?.release(data.count)
    kept.blocks = blocks
    pieces[piece] = kept
  }

  /// What pieces that pass block by block have room for in memory.
  private var blocksHeld: Int { pieces.values.reduce(0) { total, kept in total + (kept.blocks.map { Self.inMemory(kept.size, $0) } ?? 0) } }

  /// Waits until more of a piece's hashes are known. False if it's no use waiting anymore: the time is up, or the piece's
  /// room was given back.
  private func waitForProof(of piece: Int, until deadline: ContinuousClock.Instant) async -> Bool {
    await withCheckedContinuation { continuation in
      waiters[piece, default: []].append(Waiter(deadline: deadline, continuation: continuation))
    }
  }

  /// More of a piece's hashes arrived, so the blocks that waited for them are checked again.
  func proven(_ piece: Int) { resumeWaiters(of: piece, with: true) }

  /// How many blocks wait for their proofs now.
  var waitingBlocks: Int { waiters.values.reduce(0) { $0 + $1.count } }

  private func resumeWaiters(of piece: Int, with answer: Bool) {
    for waiter in waiters.removeValue(forKey: piece) ?? [] { waiter.continuation.resume(returning: answer) }
  }

  /// Blocks whose proofs didn't come in time are let go, and asked for again.
  func expireWaits(now: ContinuousClock.Instant) {
    for (piece, list) in waiters where list.contains(where: { $0.deadline <= now }) {
      let rest = list.filter { $0.deadline > now }
      waiters[piece] = rest.isEmpty ? nil : rest
      for waiter in list where waiter.deadline <= now { waiter.continuation.resume(returning: false) }
    }
  }

  func read(piece: Int, offset: Int, length: Int?) throws -> Data? {
    guard let kept = pieces[piece], kept.isVerified, offset >= 0, offset <= kept.size else {
      return replay.read(piece: piece, offset: offset, length: length)
    }
    let end = min(offset + max(length ?? kept.size - offset, 0), kept.size)
    switch kept.keeping {
    // Its blocks went on one by one.
    case .blocks: return nil
    case .spilled: return try spill?.read(piece: piece, offset: offset, length: end - offset)
    case .whole:
      var result = Data(capacity: end - offset)
      for part in kept.parts {
        let start = max(offset, part.offset)
        guard let data = part.data, start < min(end, part.offset + data.count) else { continue }
        let stop = min(end, part.offset + data.count)
        result.append(data[(data.startIndex + start - part.offset)..<(data.startIndex + stop - part.offset)])
      }
      // A part that went to its sink isn't here any more.
      return result.count == end - offset ? result : nil
    }
  }

  func verify(piece: Int, info: TorrentInfo) -> Bool {
    guard let kept = pieces[piece] else {
      // One that passes block by block may have been sent already, which it only is once all of it arrived and was right.
      return replay.verify(piece: piece, info: info) ?? (passage == .blocks && sent()[piece])
    }
    switch kept.keeping {
    case .whole:
      guard !kept.parts.isEmpty, var hasher = PieceHasher(info: info, piece: piece) else { return false }
      for part in kept.parts { if let data = part.data { hasher.update(data) } }
      let passed = hasher.finish() == true
      // It's asked for again, so it keeps its room.
      if !passed { pieces[piece]?.parts = [] }
      return passed
    case .spilled:
      let passed = spill?.verdict(of: piece) == true
      // It's asked for again, and keeps its place in the spill.
      if !passed { spill?.drop(piece: piece) }
      return passed
    case .blocks:
      // Each block was checked as it arrived.
      return kept.blocks.map(Self.allArrived) ?? false
    }
  }

  /// A piece in the spill turned out damaged after it was checked: it's dropped, and asked for again.
  private func reload(_ piece: Int) {
    spill?.drop(piece: piece)
    pieces[piece]?.isVerified = false
    announce()
  }

  /// Lets go of a piece that the files have moved past: its room, its file in the spill, and what was proven of it.
  private func release(_ piece: Int) {
    guard let kept = pieces.removeValue(forKey: piece) else { return }
    kept.hold?.release()
    if let blocks = kept.blocks { for room in blocks.room.values { room.release() } }
    switch kept.keeping {
    case .whole: break
    case .spilled: spill?.drop(piece: piece)
    case .blocks:
      // Also what of it waits in the buffer.
      spill?.drop(piece: piece)
      proofs?.forget(piece)
      resumeWaiters(of: piece, with: false)
    }
  }

  /// Gives back room for every piece, and the spill's space. Blocks that wait for their proofs are let go.
  /// - Parameter keepingBuffer: Checked pieces that wait in the buffer stay, with their place there.
  private func dropAll(keepingBuffer: Bool = false) {
    for (index, kept) in pieces {
      if keepingBuffer, kept.keeping == .spilled, kept.isVerified, spill?.verdict(of: index) == true { continue }
      kept.hold?.release()
      if let blocks = kept.blocks { for room in blocks.room.values { room.release() } }
      // Blocks that wait in the buffer go too: they only count with the rest of their piece's state.
      if kept.keeping != .whole { spill?.drop(piece: index) }
      pieces[index] = nil
    }
    for piece in Array(waiters.keys) { resumeWaiters(of: piece, with: false) }
  }

  // MARK: Hybrid pieces

  /// Hybrid pieces that pass block by block, whose blocks lack proofs and haven't got on for a while.
  func stalledBlocks(now: ContinuousClock.Instant = .now) -> [Int] {
    guard info.version == .hybrid else { return [] }
    return pieces.compactMap { piece, kept -> Int? in
      guard let blocks = kept.blocks, now - blocks.lastProgress >= BlockProofs.patience, proofs?.isProven(piece) != true else { return nil }
      return piece
    }.sorted()
  }

  /// Lets a hybrid piece whose blocks nobody can prove pass through the spill with its SHA-1 instead. All of it is
  /// downloaded then, also what was passed on of it already, which the SHA-1 needs.
  /// - Returns: Whether it does now, so that what was asked for it is forgotten.
  func fallBackToSpill(_ piece: Int) -> Bool {
    guard info.version == .hybrid, let spill, let kept = pieces[piece], let blocks = kept.blocks,
      pieces.values.count(where: { $0.keeping == .spilled }) < spill.limit,
      // Blocks that wait in the buffer can fill the spill too.
      spill.contains(piece: piece) || spill.count < spill.limit
    else { return false }
    for room in blocks.room.values { room.release() }
    resumeWaiters(of: piece, with: false)
    proofs?.forget(piece)
    // Blocks of it that waited in the buffer are downloaded again with the rest, for its SHA-1.
    spill.drop(piece: piece)
    serials += 1
    pieces[piece] = Piece(size: kept.size, keeping: .spilled, serial: serials)
    return true
  }

  // MARK: When memory is short

  /// The pieces with room, in the order they're needed.
  private var keptOrder: [Int] {
    var result: [Int] = []
    walk { piece, _ in
      guard pieces[piece] != nil else { return false }
      result.append(piece)
      return true
    }
    return result
  }

  /// The pieces whose room can be given back now, the last ones of the window. Room is only given back from the end,
  /// so that what stays is still what's sent next.
  /// - Parameters:
  ///   - started: Pieces something was asked for.
  ///   - checking: Pieces whose blocks have all arrived and are being checked, which have to stay.
  /// At a warning only pieces nothing was asked for go. At a serious one everything goes but what's sent next. Pieces in
  /// the spill take no memory, and stay.
  func droppable(_ pressure: MemoryBudget.Pressure, started: Set<Int>, checking: Set<Int>) -> Set<Int> {
    guard pressure > .normal else { return [] }
    let kept = keptOrder
    var next = pressure == .critical ? kept.prefix { pieces[$0]?.isVerified == true }.count : 0
    // The pieces that are being sent block by block stay, so that sending goes on. They're among the first of the window.
    let sending = piecesAtPositions
    if let last = kept.lastIndex(where: { sending.contains($0) && pieces[$0]?.keeping == .blocks }) { next = max(next, last + 1) }
    var result = Set<Int>()
    for piece in kept.dropFirst(next).reversed() {
      // What waits in the buffer takes no memory either.
      guard let held = pieces[piece], held.keeping != .spilled, held.blocks?.stored.isEmpty != false, !checking.contains(piece) else { break }
      if pressure == .warning, started.contains(piece) || held.isVerified || !held.parts.isEmpty || held.blocks?.ready.isEmpty == false { break }
      result.insert(piece)
    }
    return result
  }

  /// Gives back the room of these pieces, from the end of the window, and drops what arrived of them.
  /// - Returns: The pieces that were dropped. They're asked for again once there's room.
  @discardableResult
  func drop(_ candidates: Set<Int>) -> [Int] {
    var dropped: [Int] = []
    for piece in keptOrder.reversed() {
      guard candidates.contains(piece), let kept = pieces.removeValue(forKey: piece) else { break }
      kept.hold?.release()
      if let blocks = kept.blocks { for room in blocks.room.values { room.release() } }
      if kept.keeping != .whole { spill?.drop(piece: piece) }
      resumeWaiters(of: piece, with: false)
      dropped.append(piece)
    }
    return dropped
  }

  // MARK: Stopping

  /// Stops sending and forgets what's in memory and in the spill. What arrived stays, and is continued next time.
  func closeAll() async {
    // Before anything waits here, so that a call that reaches it meanwhile opens nothing anymore (`begin`).
    isClosed = true
    // A file that was given up when it stopped before is gone at the destination before anything opens it again.
    let earlier = givingUp
    await remember()
    generation += 1
    // With a checkpoint, a file is continued or removed without its sink, so whatever that kept can go. Without one it
    // starts again next time anyway: it's given up now, so that what its sink keeps doesn't stay in memory that's no
    // longer counted once the transfer's account is closed, and what it sent of it doesn't stay at the destination.
    var unfinished = lanes.filter { progress.checkpoint(of: $0.key) == nil }.map { $0.value.sink }
    unfinished += idleSinks.filter { lanes[$0.key] == nil && progress.checkpoint(of: $0.key) == nil }.map { $0.value }
    if !unfinished.isEmpty {
      givingUp = Task { [unfinished] in
        await earlier?.value
        for sink in unfinished { await sink.cancel() }
      }
    }
    idleSinks = [:]
    stopSending()
    keepBuffer()
    dropAll()
    closeSpill()
    replay.clear()
    await earlier?.value
  }

  /// Removes the unfinished files. Finished ones stay where the person wanted them.
  func deleteData() async {
    generation += 1
    isClosed = true
    let sinks = lanes.mapValues { $0.sink }.merging(idleSinks) { lane, _ in lane }
    stopSending()
    await givingUp?.value
    for sink in sinks.values { await sink.cancel() }
    // Those that were sent before the app was last opened.
    for index in progress.onTheirWay.subtracting(sinks.keys).sorted() where layout.files.indices.contains(index) {
      guard let checkpoint = progress.checkpoint(of: index) else { continue }
      await (try? destination.open(path(of: index), size: layout.files[index].length, resuming: checkpoint))?.cancel()
    }
    progress.current = nil
    progress.checkpoint = nil
    progress.alongside = nil
    idleSinks = [:]
    dropAll()
    closeSpill()
    replay.clear()
    // A buffer kept from an earlier start goes too.
    if let kept = keptBuffer ?? progress.buffer { PieceSpill.remove(kept, in: spillRoot) }
    keptBuffer = nil
    progress.buffer = nil
  }

  // MARK: Between the download and the upload

  /// What waits for the upload, and how much may wait at most: the window in memory and the buffer together.
  func level() -> (waiting: Int64, capacity: Int64) {
    let waiting = pieces.values.reduce(Int64(0)) { total, kept in
      // Of a piece that passes block by block, only the blocks that have room are on their way or wait.
      total + Int64(kept.blocks.map { Self.bytes(kept.size, $0.first..<$0.end) } ?? kept.size)
    }
    let buffer = bufferSize != nil ? Int64(spill?.limit ?? 0) * Int64(largest) : 0
    // Each file beside the first may keep a piece of its own beyond the window, or what passes through.
    let beside = Int64(max(lanes.count - 1, 0)) * Int64(passage == .whole ? largest : Self.passing)
    return (waiting, Int64(windowLimit) + beside + buffer)
  }

  /// What arrived at the destination of the wanted files, out of how much, and how fast it goes now.
  func sending() -> (sent: Int64, total: Int64, rate: Double) {
    var sent: Int64 = 0, total: Int64 = 0
    for index in wanted where layout.files.indices.contains(index) {
      let length = layout.files[index].length
      total += length
      if progress.finished.contains(index) { sent += length } else if let lane = lanes[index] { sent += min(lane.position, length) }
    }
    return (sent, total, meter.rate())
  }

  /// How many checked pieces wait in the buffer now.
  var buffered: Int { pieces.values.count(where: { $0.keeping == .spilled && $0.isVerified }) }

  /// Deletes the finished files from where they were sent. If that fails, the ones that are left are still known.
  func deleteFinished() async throws {
    for index in progress.finished.sorted() where layout.files.indices.contains(index) {
      try await destination.delete(path(of: index), size: layout.files[index].length, place: progress.places?[index])
      progress.finished.remove(index)
      progress.places?[index] = nil
      progress.checks?[index] = nil
    }
  }

  // MARK: Things that only make sense on a disk

  var contentURL: URL { URL(filePath: "/") }
  func fileURL(_ index: Int) -> URL { URL(filePath: "/") }
  var renames: [Int: [String]] {
    Dictionary(uniqueKeysWithValues: layout.files.indices.filter { paths[$0] != layout.files[$0].path }.map { ($0, paths[$0]) })
  }
  /// Nothing is read: what arrived at the destination is known, and what's on its way was checked. So it takes the same
  /// memory for every piece size, which is none.
  func recheck(info: TorrentInfo, progress: @Sendable (Double) -> Void) async -> Bitfield { have() }
  func recoverMissing(info: TorrentInfo, have: Bitfield, progress: @Sendable (Double) -> Void) async -> [Int] { [] }
  func materializeEmptyFiles(wanted: Set<Int>) {}
  func flush() -> SyncResult { SyncResult() }

  /// Files that were already sent or started keep their names.
  func renameFile(_ index: Int, to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    guard !progress.finished.contains(index), lanes[index] == nil, !opening.contains(index) else { return }
    paths[index][paths[index].count - 1] = safe
  }

  func renameTorrent(to newName: String) throws {
    guard let safe = PathSanitizer.component(newName) else { throw StorageError.outsideRoot(newName) }
    guard progress == StreamProgress(), lanes.isEmpty, opening.isEmpty else { return }
    if isMultiFile { name = safe } else { paths[0] = [safe] }
  }
}
