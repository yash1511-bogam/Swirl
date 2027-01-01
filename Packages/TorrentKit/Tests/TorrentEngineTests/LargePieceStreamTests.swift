import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Torrents whose pieces are too large for a phone's memory still reach the cloud: v1 pieces wait in an encrypted file on
/// the device until their SHA-1 says they're right, v2 ones pass block by block, each proven by itself. Nothing that wasn't
/// checked arrives, memory stays within the budget, and nothing stays behind on the disk.
@Suite("Very large pieces on their way to the cloud", .serialized, .timeLimit(.minutes(10)))
struct LargePieceStreamTests {
  static let mb = 1 << 20
  static let pieceLength = 256 << 20
  /// One and a half pieces of 256 MB and a little, mostly zeros, so that it takes almost nothing to make.
  static let large = LargePieceTests.SparseFile(length: pieceLength + pieceLength / 2 + 1_234, pieceLength: pieceLength)
  /// Pieces that are too large for a budget of 32 MB, for the quicker tests.
  static let smallPiece = 8 << 20
  static let small = LargePieceTests.SparseFile(length: 3 * smallPiece + 5_000, pieceLength: smallPiece)

  private static func folder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "SwirlLargeStream-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  /// What's left in the spill's folder.
  private static func leftovers(_ root: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] }

  // MARK: The whole way

  @Test(arguments: [false, true]) func reachTheCloudWithinAPhonesBudget(v2: Bool) async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.large, pieceLength: Self.pieceLength, v2: v2)
    let budget = MemoryBudget(limit: MemoryClass.phone.ceiling)
    let proofs = BlockProofs()
    if v2 { proofs.track(try Self.proven(info, Self.large), order: Array(0..<info.pieceCount)) }
    let arrivals = Arrivals(Self.large)
    let run = Run(info, to: arrivals, in: budget, proofs: proofs, root: root)
    defer { Task { await run.stop() } }
    try await run.start()
    #expect(await run.storage.passage == (v2 ? StreamingStorage.Passage.blocks : .spill))
    try await run.deliver(Self.large)
    // Every byte arrived, and each block is the one it should be.
    #expect(run.failure == nil)
    #expect(arrivals.arrived == Self.large.length && arrivals.wrong == 0 && arrivals.isFinished)
    // Within what a phone can spare, and no piece was ever held whole.
    #expect(budget.usage.peak <= MemoryClass.phone.ceiling)
    #expect(budget.usage.peak < Self.pieceLength / 8)
    #expect(Self.leftovers(root).isEmpty)
    await run.stop()
    #expect(budget.reserved == 0)
  }

  // MARK: Wrong blocks

  @Test(arguments: [false, true]) func aWrongBlockNeverReachesTheDestination(v2: Bool) async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.small, pieceLength: Self.smallPiece, v2: v2)
    let budget = MemoryBudget(limit: 32 * Self.mb)
    let proofs = BlockProofs()
    if v2 { proofs.track(try Self.proven(info, Self.small), order: Array(0..<info.pieceCount)) }
    let arrivals = Arrivals(Self.small)
    let run = Run(info, to: arrivals, in: budget, proofs: proofs, root: root)
    defer { Task { await run.stop() } }
    try await run.start()
    // One in the middle of a piece, and the torrent's last block, which is short.
    let bad = [BlockRequest(piece: 1, offset: 100 * Merkle.blockSize, length: Merkle.blockSize), BlockRequest(piece: 3, offset: 0, length: 5_000)]
    let rejected = try await run.deliver(Self.small, corrupting: Set(bad))
    // Block by block, the wrong ones are noticed as they arrive, and asked for again. In the spill, their pieces fail
    // as a whole and are downloaded again.
    #expect(Set(rejected) == (v2 ? Set(bad) : []))
    #expect(run.failedPieces == (v2 ? [] : [1, 3]))
    #expect(arrivals.arrived == Self.small.length && arrivals.wrong == 0)
    #expect(budget.usage.peak <= 32 * Self.mb)
    await run.stop()
  }

  @Test func blocksWaitForTheirProofs() async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.small, pieceLength: Self.smallPiece, v2: true)
    let budget = MemoryBudget(limit: 32 * Self.mb)
    let proofs = BlockProofs()
    // Their hashes aren't known yet: nobody has sent them.
    let fresh = try (0..<info.pieceCount).map { piece -> BlockCheck in
      let pieceCheck = try #require(info.pieceChecksV2[piece])
      return try #require(BlockCheck(info: info, piece: piece, pieceHash: pieceCheck.expected))
    }
    proofs.track(fresh, order: Array(0..<info.pieceCount))
    let arrivals = Arrivals(Self.small)
    let run = Run(info, to: arrivals, in: budget, proofs: proofs, root: root)
    defer { Task { await run.stop() } }
    try await run.start()
    let storage = run.storage
    let (window, blocks) = await storage.plan()
    #expect(window.first == 0 && blocks[0]?.allowed.lowerBound == 0)
    var wrong = Self.small.block(at: Merkle.blockSize)
    wrong[wrong.startIndex] ^= 1
    let changedBlock = wrong
    let right = Task { try await storage.write(piece: 0, offset: 0, data: Self.small.block(at: 0)) }
    let changed = Task { try await storage.write(piece: 0, offset: Merkle.blockSize, data: changedBlock) }
    while await storage.waitingBlocks < 2 { await Task.yield() }
    // Nothing went on before it was proven.
    #expect(arrivals.arrived == 0)
    // The hashes arrive the way a peer sends them, with the hashes beside the way up to the piece's.
    let (request, answer) = try Self.answer(info, Self.small, piece: 0, first: 0, run: fresh[0].run)
    #expect(proofs.receive(request, answer) == .proven(piece: 0))
    try await right.value
    await #expect(throws: WrongBlock.self) { try await changed.value }
    while arrivals.arrived < Merkle.blockSize { await Task.yield() }
    #expect(arrivals.wrong == 0)

    // One that was passed on already is taken as it is, as when two peers sent it.
    try await storage.write(piece: 0, offset: 0, data: Self.small.block(at: 0))
    await run.stop()

    // A block whose proof doesn't come in time is let go, and asked for again later, without blame.
    let restarted = Run(info, to: Arrivals(Self.small), in: budget, proofs: BlockProofs(), root: root)
    defer { Task { await restarted.stop() } }
    try await restarted.start()
    _ = await restarted.storage.plan()
    let unproven = Task { try await restarted.storage.write(piece: 0, offset: 0, data: Self.small.block(at: 0)) }
    while await restarted.storage.waitingBlocks < 1 { await Task.yield() }
    await restarted.storage.expireWaits(now: .now + StreamingStorage.proofPatience)
    await #expect(throws: BlockNotKept.self) { try await unproven.value }
    await restarted.stop()
    #expect(budget.reserved == 0)
  }

  // MARK: Nothing stays behind

  @Test func nothingStaysOnTheDiskAfterStoppingOrAForcedQuit() async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.small, pieceLength: Self.smallPiece, v2: false)
    let budget = MemoryBudget(limit: 32 * Self.mb)
    for isForced in [false, true] {
      let run = Run(info, to: Arrivals(Self.small), in: budget, root: root)
      defer { Task { await run.stop() } }
      try await run.start()
      // Half of the first piece waits on the disk.
      _ = await run.storage.plan()
      for offset in stride(from: 0, to: Self.smallPiece / 2, by: Merkle.blockSize) {
        try await run.storage.write(piece: 0, offset: offset, data: Self.small.block(at: offset))
      }
      let folders = Self.leftovers(root)
      #expect(folders.count == 1)
      if isForced, let live = folders.first {
        // What an app that was ended leaves behind: the same files, with nobody holding their lock.
        try FileManager.default.copyItem(at: root.appending(path: live), to: root.appending(path: UUID().uuidString))
        #expect(Self.leftovers(root).count == 2)
        // As when the engine starts: what's left goes, and what's in use stays.
        PieceSpill.removeLeftovers(in: root)
        #expect(Self.leftovers(root) == [live])
      }
      await run.stop()
      #expect(Self.leftovers(root).isEmpty)
    }
    #expect(budget.reserved == 0)
  }

  // MARK: Room on the device

  @Test func waitsForSpaceAndGoesOnOnceThereIsSome() async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.small, pieceLength: Self.smallPiece, v2: false)
    let budget = MemoryBudget(limit: 32 * Self.mb)
    let free = Locked<Int64>(1 << 20)
    let arrivals = Arrivals(Self.small)
    let run = Run(info, to: arrivals, in: budget, root: root) { _ in free.withLock { $0 } }
    defer { Task { await run.stop() } }
    try await run.start()
    // It says how much is missing, and opens nothing at the destination.
    let expected = try #require(PieceSpill.space(for: info, largestInMemory: budget.largestPieceInMemory, root: root, free: { _ in 1 << 20 }))
    #expect(expected.missing > 0)
    #expect(run.waitingForSpace == expected.problem)
    #expect(arrivals.opened == 0 && Self.leftovers(root).isEmpty)
    // Only the files that are wanted count: one that lies in the torrent's last, short piece passes through memory.
    let two = try MemoryTests.zeros(files: [3 * Self.smallPiece, 1_000], pieceLength: Self.smallPiece, hashed: false)
    #expect(PieceSpill.space(for: two, files: [1], largestInMemory: budget.largestPieceInMemory) == nil)
    #expect(PieceSpill.space(for: two, files: [0], largestInMemory: budget.largestPieceInMemory) != nil)
    #expect(StreamingStorage.route(for: two, files: [1], in: budget) == .memory(need: StreamingStorage.need(.whole, pieceLength: 1_000, sink: TransferNeeds.sink)))
    // Once there's room, it goes on when it's tried again.
    free.withLock { $0 = 1 << 40 }
    try await run.start()
    try await run.deliver(Self.small)
    #expect(arrivals.arrived == Self.small.length && arrivals.wrong == 0)
    await run.stop()
  }

  /// What a spill may still write counts as taken for the next transfer that wants room on the same disk.
  @Test func spillsThatRunCountAsTaken() throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try LargePieceTests.torrent(Self.small, pieceLength: Self.smallPiece, v2: false)
    let before = try #require(PieceSpill.space(for: info, largestInMemory: 1, root: root, free: { _ in 1 << 30 }))
    let spill = try PieceSpill(info: info, root: root, reserving: before.needed)
    let during = try #require(PieceSpill.space(for: info, largestInMemory: 1, root: root, free: { _ in 1 << 30 }))
    #expect(during.available == (1 << 30) - before.needed)
    spill.close()
    let after = try #require(PieceSpill.space(for: info, largestInMemory: 1, root: root, free: { _ in 1 << 30 }))
    #expect(after.available == 1 << 30)
  }

  // MARK: Hybrid torrents

  /// Hybrid pieces pass block by block where a peer who speaks v2 can prove them, and through the spill otherwise.
  @Test func hybridPiecesTakeTheWayThatWorks() async throws {
    let root = Self.folder(), content = Self.folder()
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: content)
    }
    try Self.small.write(to: content.appending(path: "big.bin"))
    var options = TorrentCreator.Options()
    options.format = .hybrid
    options.pieceLength = Self.smallPiece
    let info = try Metainfo(data: try TorrentCreator().create(from: content.appending(path: "big.bin"), options: options)).info
    #expect(info.version == .hybrid)
    let budget = MemoryBudget(limit: 32 * Self.mb)
    let proofs = BlockProofs()
    let arrivals = Arrivals(Self.small)
    let run = Run(info, to: arrivals, in: budget, proofs: proofs, root: root)
    defer { Task { await run.stop() } }
    try await run.start()
    // Until it's known who has what, nothing is started.
    #expect(await run.storage.plan().pieces.isEmpty)
    // Someone who speaks v2 has them: block by block.
    proofs.setProvers(Bitfield(count: info.pieceCount, allSet: true))
    let first = await run.storage.plan()
    #expect(first.pieces.first == 0 && first.blocks[0] != nil)
    // Nobody proves them in time: through the spill, with their SHA-1.
    #expect(await run.storage.stalledBlocks(now: .now + BlockProofs.patience) == [0])
    #expect(await run.storage.fallBackToSpill(0))
    // And when nobody who has them speaks v2, the next ones go through the spill from the start.
    proofs.setProvers(Bitfield(count: info.pieceCount))
    let then = await run.storage.plan()
    #expect(then.pieces.first == 0 && then.blocks.isEmpty)
    try await run.deliver(Self.small)
    #expect(arrivals.arrived == Self.small.length && arrivals.wrong == 0)
    await run.stop()
    #expect(Self.leftovers(root).isEmpty)
  }

  // MARK: Rechecking

  /// Rechecking a transfer to the cloud reads nothing, so it takes the same memory for every piece size: none.
  @Test(arguments: [14, 16, 20, 22, 24, 26, 28]) func recheckingTakesTheSameMemoryForEveryPieceSize(_ shift: Int) async throws {
    let pieceLength = 1 << shift
    let info = try MemoryTests.zeros(files: [2 * pieceLength - 1_000], pieceLength: pieceLength, hashed: false)
    let budget = MemoryBudget(limit: MemoryClass.phone.ceiling)
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let run = Run(info, to: Arrivals(LargePieceTests.SparseFile(length: 2 * pieceLength - 1_000, pieceLength: pieceLength)), in: budget, root: root)
    defer { Task { await run.stop() } }
    try await run.start()
    let have = await run.storage.recheck(info: info) { _ in }
    #expect(have.isEmpty)
    #expect(budget.usage.peak == 0)
    await run.stop()
  }

  // MARK: Helpers

  /// Every layer of a piece's subtree, from the hashes of its blocks up to the piece's own. Blocks after the end of the
  /// file have zero hashes.
  static func tree(_ info: TorrentInfo, _ file: LargePieceTests.SparseFile, piece: Int) throws -> [[Data]] {
    let place = try #require(info.v2Place(ofPiece: piece))
    let blocks = file.blocks(ofPiece: piece, pieceLength: info.pieceLength).map { Hashing.sha256($0) }
    var layers = [blocks + Array(repeating: Merkle.zeroLeaf, count: place.width - blocks.count)]
    while let last = layers.last, last.count > 1 {
      layers.append(stride(from: 0, to: last.count, by: 2).map { Hashing.sha256(last[$0] + last[$0 + 1]) })
    }
    return layers
  }

  /// The hashes of a run of blocks, and those beside the way up to the piece's own, the way a peer sends them.
  static func runProof(_ layers: [[Data]], first: Int, run: Int) -> (leaves: [Data], uncles: [Data]) {
    let uncles = (run.trailingZeroBitCount..<(layers.count - 1)).map { layer in layers[layer][(first >> layer) ^ 1] }
    return (Array(layers[0][first..<first + run]), uncles)
  }

  /// A hash request for a run of blocks, and the answer a peer with the whole file gives.
  static func answer(_ info: TorrentInfo, _ file: LargePieceTests.SparseFile, piece: Int, first: Int, run: Int) throws -> (HashRequest, Data) {
    let place = try #require(info.v2Place(ofPiece: piece))
    let (leaves, uncles) = runProof(try tree(info, file, piece: piece), first: first, run: run)
    let request = HashRequest(piecesRoot: place.root, baseLayer: 0, index: place.firstBlock + first, length: run, proofLayers: max(place.layer - 1, 0))
    return (request, (leaves + uncles).reduce(into: Data()) { $0 += $1 })
  }

  /// The checks of every piece, with the hashes of all their blocks proven.
  static func proven(_ info: TorrentInfo, _ file: LargePieceTests.SparseFile) throws -> [BlockCheck] {
    try (0..<info.pieceCount).map { piece in
      let pieceCheck = try #require(info.pieceChecksV2[piece])
      var check = try #require(BlockCheck(info: info, piece: piece, pieceHash: pieceCheck.expected))
      let layers = try tree(info, file, piece: piece)
      for first in check.missingRuns {
        let (leaves, uncles) = runProof(layers, first: first, run: check.run)
        let took = check.add(leaves, first: first, uncles: uncles)
        #expect(took)
      }
      #expect(check.isComplete)
      return check
    }
  }

  /// A destination that keeps nothing, and compares every block that arrives with what it should be by its hash.
  final class Arrivals: TorrentDestination {
    struct State {
      var arrived = 0
      var wrong = 0
      var opened = 0
      var isFinished = false
    }
    let file: LargePieceTests.SparseFile
    let state = Locked(State())
    private static let zeroHash = Hashing.sha256(Data(count: Merkle.blockSize))

    init(_ file: LargePieceTests.SparseFile) { self.file = file }

    var arrived: Int { state.withLock { $0.arrived } }
    var wrong: Int { state.withLock { $0.wrong } }
    var opened: Int { state.withLock { $0.opened } }
    var isFinished: Bool { state.withLock { $0.isFinished } }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      state.withLock { $0.opened += 1 }
      return Sink(owner: self)
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {}

    /// Bytes arrive in order, so where they belong is what arrived before them.
    func take(_ data: Data) {
      let at = state.withLock { state -> Int in
        defer { state.arrived += data.count }
        return state.arrived
      }
      var offset = 0, wrong = 0
      while offset < data.count {
        let count = min(Merkle.blockSize, data.count - offset)
        let start = at + offset
        let isZeros = count == Merkle.blockSize && !file.marks.keys.contains { $0 >= start && $0 < start + count }
        let hash = isZeros ? Self.zeroHash : Hashing.sha256(file.block(at: start).prefix(count))
        if Hashing.sha256(data[(data.startIndex + offset)..<(data.startIndex + offset + count)]) != hash { wrong += 1 }
        offset += count
      }
      if wrong > 0 { state.withLock { $0.wrong += wrong } }
    }

    struct Sink: TorrentFileSink {
      let owner: Arrivals
      var start: Int64 { 0 }
      var place: String { "" }
      var memoryNeed: Int { 8 << 20 }
      func write(_ data: Data) async throws { owner.take(data) }
      func write(_ data: Data, counted hold: MemoryHold) async throws {
        owner.take(data)
        hold.release()
      }
      func finish() async throws { owner.state.withLock { $0.isFinished = true } }
      func cancel() async {}
      func checkpoint() async -> Data? { nil }
    }
  }

  /// One transfer to a destination, with the controller and its peers played by the test.
  final class Run: Sendable {
    struct State {
      var isFinished = false
      var failure: String?
      var waitingForSpace: String?
      var failedPieces: [Int] = []
      var isStopped = false
    }
    let info: TorrentInfo
    let budget: MemoryBudget
    let storage: StreamingStorage
    let owner = "large"
    private let state: Locked<State>

    init(
      _ info: TorrentInfo, to destination: any TorrentDestination, in budget: MemoryBudget, proofs: BlockProofs? = nil, root: URL,
      free: @escaping @Sendable (URL) -> Int64? = { _ in 1 << 40 }
    ) {
      let state = Locked(State())
      self.info = info
      self.budget = budget
      self.state = state
      storage = StreamingStorage(
        info: info, destination: destination, progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: "large"), proofs: proofs,
        spillRoot: root, freeSpace: free, isTemporary: { _ in false }
      ) { event in
        switch event {
        case .finished: state.withLock { $0.isFinished = true }
        case .failed(let message, _), .piecesTooLarge(let message): state.withLock { $0.failure = message }
        case .waitingForSpace(let message): state.withLock { $0.waitingForSpace = message }
        default: break
        }
      }
    }

    var isFinished: Bool { state.withLock { $0.isFinished } }
    var failure: String? { state.withLock { $0.failure } }
    var waitingForSpace: String? { state.withLock { $0.waitingForSpace } }
    var failedPieces: [Int] { state.withLock { $0.failedPieces } }

    /// Opens its account with what it needs, as the queue does, and begins.
    func start() async throws {
      let need = try #require(StreamingStorage.route(for: info, files: Set(info.files.indices), in: budget).need)
      #expect(budget.open(owner, guaranteed: need))
      await storage.begin(wanted: Set(info.files.indices))
    }

    /// Asks for what the window allows, as the controller does, with a picker of its own, and delivers it in any order.
    /// Blocks in `corrupting` arrive changed the first time.
    /// - Returns: The blocks that were refused as wrong.
    @discardableResult
    func deliver(_ file: LargePieceTests.SparseFile, corrupting: Set<BlockRequest> = []) async throws -> [BlockRequest] {
      var picker = PiecePicker(pieceCount: info.pieceCount, pieceLength: info.pieceLength, lastPieceLength: info.pieceSize(info.pieceCount - 1))
      let everything = Bitfield(count: info.pieceCount, allSet: true)
      var corrupting = corrupting, rejected: [BlockRequest] = []
      while !isFinished, failure == nil {
        let (window, blocks) = await storage.plan()
        picker.allowedPieces = window
        picker.blockWindows = blocks
        let requests = picker.nextRequests(for: 1, peerHas: everything, limit: 256)
        if requests.isEmpty {
          // What's kept is on its way to the destination, which makes room.
          try await Task.sleep(for: .milliseconds(1))
          continue
        }
        for request in requests.shuffled() {
          var data = file.block(at: request.piece * info.pieceLength + request.offset)
          if corrupting.remove(request) != nil { data[data.startIndex] ^= 0xA5 }
          do {
            try await storage.write(piece: request.piece, offset: request.offset, data: data)
          } catch is WrongBlock {
            rejected.append(request)
            picker.cancel(request, peer: 1)
            continue
          }
          guard picker.received(request, from: 1).pieceComplete else { continue }
          if await storage.verify(piece: request.piece, info: info) {
            picker.markVerified(request.piece)
            await storage.accept(piece: request.piece)
          } else {
            picker.markFailed(request.piece)
            state.withLock { $0.failedPieces.append(request.piece) }
          }
        }
      }
      return rejected
    }

    /// Stops as the controller does: the account closes first, so everything goes back at once.
    func stop() async {
      let wasStopped = state.withLock { s -> Bool in
        defer { s.isStopped = true }
        return s.isStopped
      }
      guard !wasStopped else { return }
      budget.close(owner)
      await storage.closeAll()
    }
  }
}
