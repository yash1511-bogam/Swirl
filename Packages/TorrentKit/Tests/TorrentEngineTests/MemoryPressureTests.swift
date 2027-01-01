import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// While the system is very short of memory, one transfer to a destination always gets on within the lowered limit, and
/// a transfer that stops lets go of what its sink kept for a file that can't be continued. Nothing here depends on how
/// fast the computer is: what's checked is what was counted.
@Suite("Memory when the system runs low", .serialized, .timeLimit(.minutes(5)))
struct MemoryPressureTests {
  static let mb = 1 << 20

  @Test func whileShortWhoWaitedLongestGoesFirstAlsoWithinItsPromise() async throws {
    let budget = MemoryBudget(limit: 64 * Self.mb)
    #expect(budget.open("a", guaranteed: 24 * Self.mb) && budget.open("b", guaranteed: 24 * Self.mb))
    let a = try #require(budget.takeNow(10 * Self.mb, for: "a", as: .pieces))
    let b = try #require(budget.takeNow(6 * Self.mb, for: "b", as: .peers))
    // A quarter is left, which is what's counted already.
    budget.setPressure(.critical)
    #expect(budget.limit == 16 * Self.mb)
    let waiting = Task { await budget.take(4 * Self.mb, for: "a", as: .spill) }
    while budget.usage.waiting == 0 { try await Task.sleep(for: .milliseconds(1)) }
    // What comes back a little at a time isn't taken again by someone who didn't wait, even within its promise.
    b.release(Self.mb)
    #expect(budget.takeNow(Self.mb, for: "b", as: .peers) == nil)
    b.release(3 * Self.mb)
    let hold = await waiting.value
    #expect(hold?.bytes == 4 * Self.mb)
    #expect(budget.reserved <= budget.limit && budget.usage.peak <= 16 * Self.mb)
    hold?.release()
    // With nobody waiting, a promise is kept as before.
    let again = budget.takeNow(Self.mb, for: "b", as: .peers)
    #expect(again != nil)
    again?.release()
    a.release()
    b.release()
    budget.setPressure(.normal)
  }

  @Test func aTransferCanStartWhileTheSystemIsVeryShortOfMemory() {
    let budget = MemoryBudget(limit: MemoryClass.phone.ceiling)
    let pieceLength = 16 * Self.mb
    let route = StreamingStorage.route(pieceLength: pieceLength, in: budget)
    let whole = StreamingStorage.need(.whole, pieceLength: pieceLength, sink: TransferNeeds.sink)
    #expect(route == .memory(need: whole))
    #expect(StreamingStorage.needNow(route, version: .v1, in: budget) == whole)
    budget.setPressure(.critical)
    // A whole piece no longer fits next to what the sink needs, so pieces wait on this device and less is promised.
    let less = StreamingStorage.need(.spill, pieceLength: pieceLength, sink: TransferNeeds.sink)
    #expect(whole > budget.limit && less <= budget.limit)
    #expect(StreamingStorage.needNow(route, version: .v1, in: budget) == less)
    #expect(StreamingStorage.needNow(route, version: .hybrid, in: budget) == less)
    // The hashes of v2 pieces can come later than the transfer began, so they don't wait there.
    #expect(StreamingStorage.needNow(route, version: .v2, in: budget) == whole)
    budget.setPressure(.normal)
  }

  /// On a phone, pieces of 16 MB are kept whole. At a serious warning a quarter of its memory is left, which can't hold
  /// one next to what the sink keeps of a part. The transfer still gets to the end without ever counting more than that.
  @Test func aSeriousWarningNeverStallsATransferWhosePiecesFitInMemory() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlPressure-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let budget = MemoryBudget(limit: MemoryClass.phone.ceiling)
    let pieceLength = 16 * Self.mb
    #expect(StreamingStorage.passage(pieceLength: pieceLength, version: .v1, in: budget) == .whole)
    let info = try MemoryTests.zeros(files: [4 * pieceLength], pieceLength: pieceLength)
    let destination = PartDestination(part: 10 * Self.mb)
    let storage = StreamingStorage(
      info: info, destination: destination, progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: "t"), spillRoot: root,
      freeSpace: { _ in 1 << 40 }, isTemporary: { _ in false }
    ) { _ in }
    #expect(budget.open("t", guaranteed: StreamingStorage.need(.whole, pieceLength: pieceLength, sink: destination.part)))
    // Something else keeps a little, as the peers of other transfers do.
    #expect(budget.open("other", guaranteed: 4 * Self.mb))
    let other = try #require(budget.takeNow(4 * Self.mb, for: "other", as: .peers))
    await storage.begin(wanted: [0])
    #expect(await storage.window() == [0])
    try await Self.deliver(0, of: info, to: storage)
    // The sink sends a part of it, and keeps the rest until the next part is full.
    while destination.arrived < pieceLength { try await Task.sleep(for: .milliseconds(1)) }
    #expect(destination.kept == 6 * Self.mb)

    budget.setPressure(.critical)
    budget.resetPeak()
    #expect(budget.limit == 24 * Self.mb)
    // A whole piece doesn't fit next to that any more, so the next ones wait on this device instead of not at all.
    // It hears of the warning in a moment of its own.
    for _ in 0..<3_000 where await storage.window().first != 1 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await storage.window().first == 1)
    var delivered: Set<Int> = [0]
    while destination.arrived < 4 * pieceLength {
      for piece in await storage.window() where delivered.insert(piece).inserted { try await Self.deliver(piece, of: info, to: storage) }
      try await Task.sleep(for: .milliseconds(1))
    }
    #expect(budget.usage.peak <= 24 * Self.mb)
    await storage.closeAll()
    budget.close("t")
    other.release()
    #expect(budget.reserved == 0)
    // What waited on this device is gone.
    #expect(((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty)
    budget.setPressure(.normal)
  }

  @Test(arguments: [false, true]) func stoppingGivesUpAFileThatCantBeContinued(canContinue: Bool) async throws {
    let budget = MemoryBudget(limit: 64 * Self.mb)
    let info = try MemoryTests.zeros(files: [4 * Self.mb], pieceLength: Self.mb)
    let destination = PartDestination(part: 3 * Self.mb, canContinue: canContinue)
    let storage = StreamingStorage(
      info: info, destination: destination, progress: StreamProgress(), memory: TransferMemory(budget: budget, owner: "t"), isTemporary: { _ in false }
    ) { _ in }
    #expect(budget.open("t", guaranteed: StreamingStorage.need(.whole, pieceLength: Self.mb, sink: destination.part)))
    await storage.begin(wanted: [0])
    #expect(await storage.window().first == 0)
    try await Self.deliver(0, of: info, to: storage)
    while destination.arrived < Self.mb { try await Task.sleep(for: .milliseconds(1)) }
    // The sink keeps the piece, which doesn't fill a part yet.
    #expect(destination.kept == Self.mb)
    // It stops as the controller does: the account closes first, so what the sink keeps isn't counted any more.
    budget.close("t")
    await storage.closeAll()
    // Closing again waits until a file that was given up is gone, so that nothing opens it before.
    await storage.closeAll()
    #expect(destination.cancelled == (canContinue ? 0 : 1))
    // A file that can be continued keeps what it has; one that can't lets go of it at once.
    #expect(destination.kept == (canContinue ? Self.mb : 0))
    #expect((await storage.progress.checkpoint != nil) == canContinue)
  }

  // MARK: Helpers

  /// Every block of a piece, which is then checked and handed on.
  private static func deliver(_ piece: Int, of info: TorrentInfo, to storage: StreamingStorage) async throws {
    let size = info.pieceSize(piece)
    for offset in stride(from: 0, to: size, by: PiecePicker.blockSize) {
      try await storage.write(piece: piece, offset: offset, data: Data(count: min(PiecePicker.blockSize, size - offset)))
    }
    #expect(await storage.verify(piece: piece, info: info))
    await storage.accept(piece: piece)
  }

  /// Takes files in parts, as most services do: what it's given is kept until a part is full, and then the part's room
  /// goes back. It notes when a file is given up.
  final class PartDestination: TorrentDestination {
    struct State {
      var arrived = 0
      var held: [MemoryHold] = []
      var collected = 0
      var cancelled = 0
    }
    let part: Int
    let canContinue: Bool
    let state = Locked(State())

    init(part: Int, canContinue: Bool = false) {
      self.part = part
      self.canContinue = canContinue
    }

    var arrived: Int { state.withLock { $0.arrived } }
    var cancelled: Int { state.withLock { $0.cancelled } }
    /// What its sinks keep now.
    var kept: Int { state.withLock { $0.held.reduce(0) { $0 + $1.bytes } } }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink { Sink(owner: self) }
    func delete(_ path: [String], size: Int64, place: String?) async throws {}

    struct Sink: TorrentFileSink {
      let owner: PartDestination
      var start: Int64 { 0 }
      var place: String { "" }
      var memoryNeed: Int { owner.part }

      func write(_ data: Data) async throws { owner.state.withLock { $0.arrived += data.count } }

      func write(_ data: Data, counted hold: MemoryHold) async throws {
        owner.state.withLock { state in
          state.arrived += data.count
          state.held.append(hold)
          state.collected += hold.bytes
          // A full part is sent, and its room goes back, from what came first.
          while state.collected >= owner.part {
            var rest = owner.part
            while rest > 0, let first = state.held.first {
              let given = min(rest, first.bytes)
              first.release(given)
              rest -= given
              if first.bytes == 0 { state.held.removeFirst() }
            }
            state.collected -= owner.part
          }
        }
      }

      func finish() async throws {}

      func cancel() async {
        owner.state.withLock { state in
          state.cancelled += 1
          for hold in state.held { hold.release() }
          state.held = []
          state.collected = 0
        }
      }

      func checkpoint() async -> Data? { owner.canContinue ? Data([1]) : nil }
    }
  }
}
