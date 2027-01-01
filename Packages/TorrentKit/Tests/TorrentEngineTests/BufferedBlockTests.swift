import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The buffer on this device between the download and a slower upload also takes the blocks of pieces that pass
/// block by block, once each was proven, and it never holds more pieces than are kept for the next start.
@Suite("The buffer between download and upload", .serialized, .timeLimit(.minutes(5)))
struct BufferedBlockTests {
  static let mb = 1 << 20

  @Test func provenBlocksWaitInTheBufferWhileTheUploadIsSlower() async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = LargePieceStreamTests.small
    let info = try LargePieceTests.torrent(file, pieceLength: LargePieceStreamTests.smallPiece, v2: true)
    // With 32 MB, pieces of 8 MB are too large to be kept whole, so they pass block by block, 8 MB of them at most.
    let budget = MemoryBudget(limit: 32 * Self.mb)
    let proofs = BlockProofs()
    proofs.track(try LargePieceStreamTests.proven(info, file), order: Array(0..<info.pieceCount))
    let destination = Gated(LargePieceStreamTests.Arrivals(file))
    let storage = StreamingStorage(
      info: info, destination: destination, progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: "t"), proofs: proofs,
      spillRoot: root, freeSpace: { _ in 1 << 40 }, buffer: Int64(64 * Self.mb), isTemporary: { _ in false }
    ) { _ in }
    let need = try #require(StreamingStorage.route(for: info, files: Set(info.files.indices), in: budget).need)
    #expect(budget.open("t", guaranteed: need))
    await storage.begin(wanted: Set(info.files.indices))
    #expect(await storage.passage == .blocks)
    var picker = PiecePicker(pieceCount: info.pieceCount, pieceLength: info.pieceLength, lastPieceLength: info.pieceSize(info.pieceCount - 1))

    // The upload waits. The download goes on as far as the buffer lets it, which is much further than memory holds.
    var delivered = 0, idle = 0
    while idle < 50 {
      let count = try await Self.feed(storage, info, file, &picker)
      delivered += count
      idle = count == 0 ? idle + 1 : 0
      if count == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
    #expect(delivered > 16 * Self.mb)
    // Memory holds the window and what the sink was given, not what waits in the buffer.
    #expect((budget.reserved(by: "t") ?? 0) <= 9 * Self.mb)

    destination.letThrough()
    while !destination.arrivals.isFinished {
      if try await Self.feed(storage, info, file, &picker) == 0 { try await Task.sleep(for: .milliseconds(1)) }
    }
    // Every byte arrived once, and each block is the one it should be.
    #expect(destination.arrivals.arrived == file.length && destination.arrivals.wrong == 0)
    #expect(budget.usage.peak <= budget.ceiling)
    await storage.closeAll()
    budget.close("t")
    #expect(budget.reserved == 0)
    #expect(Self.leftovers(root).isEmpty)
  }

  @Test func theBufferHoldsNoMorePiecesThanAreKeptForTheNextStart() async throws {
    let root = Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let budget = MemoryBudget(limit: 96 * Self.mb)
    let pieceLength = 16 * 1024
    let info = try MemoryTests.zeros(files: [Self.mb], pieceLength: pieceLength, hashed: false)
    let storage = StreamingStorage(
      info: info, destination: MemoryTests.Destination(need: Self.mb), progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: "t"),
      spillRoot: root, freeSpace: { _ in 1 << 40 }, buffer: 1 << 40, isTemporary: { _ in false }
    ) { _ in }
    #expect(budget.open("t", guaranteed: StreamingStorage.need(.whole, pieceLength: pieceLength, sink: Self.mb)))
    await storage.begin(wanted: [0])
    // A terabyte would be millions of such pieces. It holds 4096 next to the window in memory, a quarter of the budget,
    // and all of them can be kept for the next start.
    let level = await storage.level()
    #expect(level.capacity == Int64(24 * Self.mb) + Int64(PieceSpill.mostKept) * Int64(pieceLength))
    await storage.closeAll()
    budget.close("t")
    #expect(Self.leftovers(root).isEmpty)
  }

  // MARK: Helpers

  private static func folder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "SwirlBufferedBlocks-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  private static func leftovers(_ root: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] }

  /// Asks for what the window allows and delivers it, as the controller and its peers do.
  /// - Returns: How many bytes were delivered.
  private static func feed(_ storage: StreamingStorage, _ info: TorrentInfo, _ file: LargePieceTests.SparseFile, _ picker: inout PiecePicker) async throws -> Int {
    let (window, blocks) = await storage.plan()
    picker.allowedPieces = window
    picker.blockWindows = blocks
    var delivered = 0
    for request in picker.nextRequests(for: 1, peerHas: Bitfield(count: info.pieceCount, allSet: true), limit: 256) {
      let data = file.block(at: request.piece * info.pieceLength + request.offset)
      do {
        try await storage.write(piece: request.piece, offset: request.offset, data: data)
      } catch is BlockNotKept {
        picker.cancel(request, peer: 1)
        continue
      }
      delivered += data.count
      guard picker.received(request, from: 1).pieceComplete else { continue }
      #expect(await storage.verify(piece: request.piece, info: info))
      picker.markVerified(request.piece)
      await storage.accept(piece: request.piece)
    }
    return delivered
  }

  /// Passes everything on to another destination, but only once it's let through, like a service that's very slow.
  final class Gated: TorrentDestination {
    let arrivals: LargePieceStreamTests.Arrivals
    private let isOpen = Locked(false)

    init(_ arrivals: LargePieceStreamTests.Arrivals) { self.arrivals = arrivals }

    func letThrough() { isOpen.withLock { $0 = true } }

    func wait() async throws {
      while !isOpen.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
    }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      Sink(owner: self, inner: try await arrivals.open(path, size: size, resuming: checkpoint))
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {}

    struct Sink: TorrentFileSink {
      let owner: Gated
      let inner: any TorrentFileSink
      var start: Int64 { 0 }
      var place: String { "" }
      var memoryNeed: Int { inner.memoryNeed }

      func write(_ data: Data) async throws {
        try await owner.wait()
        try await inner.write(data)
      }

      func write(_ data: Data, counted hold: MemoryHold) async throws {
        try await owner.wait()
        try await inner.write(data, counted: hold)
      }

      func finish() async throws { try await inner.finish() }
      func cancel() async { await inner.cancel() }
      func checkpoint() async -> Data? { nil }
    }
  }
}
