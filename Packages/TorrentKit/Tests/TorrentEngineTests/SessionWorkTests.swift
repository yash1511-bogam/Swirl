import Foundation
import Testing

@testable import TorrentEngine

/// The session says what it does with files while it does it, so that devices stay awake for it and "When everything is
/// done" waits for it.
@Suite("Work on files", .serialized, .timeLimit(.minutes(3)))
struct SessionWorkTests {
  private let workspace = LoopbackTransferTests.Workspace()

  private static func kinds(_ session: TorrentSession) async -> Set<WorkState.Kind> { await session.lastPublished?.work.kinds ?? [] }

  @Test func eachPieceOfWorkEndsByItself() {
    let busy = BusyWork()
    let start = ContinuousClock.now
    #expect(busy.report(at: start) == SessionWork())
    let move = busy.begin(.move, at: start)
    let other = busy.begin(.move, at: start)
    let unpack = busy.begin(.unpack, at: start)
    #expect(busy.report(at: start).kinds == [.move, .unpack])
    // Two moves at once: the end of one leaves the other, also when it's ended twice.
    busy.end(move)
    busy.end(move)
    #expect(busy.report(at: start).kinds == [.move, .unpack])
    busy.end(other)
    busy.end(unpack)
    #expect(busy.report(at: start) == SessionWork())
  }

  @Test func longWorkSaysThatItGoesOn() {
    let busy = BusyWork()
    let start = ContinuousClock.now
    let move = busy.begin(.move, at: start)
    let first = busy.report(at: start)
    #expect(first.kinds == [.move])
    #expect(busy.report(at: start + .seconds(59)) == first)
    // A minute later the update is another one, though nothing else has changed.
    let later = busy.report(at: start + BusyWork.beatInterval)
    #expect(later.kinds == [.move])
    #expect(later != first)
    busy.end(move)
    #expect(busy.report(at: start + .seconds(200)).kinds.isEmpty)
  }

  @Test func aBatchThatMovesFilesIsWorkUntilItIsDone() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    let session = workspace.session("library", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    let id = try await session.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)

    // Moves wait behind this until the gate opens, so that the batch is seen while it works.
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    DiskScheduler.shared.bulk.async { _ = gate.wait(timeout: .now() + 60) }
    var change = TransferChange()
    change.folder = workspace.root.appending(path: "Elsewhere", directoryHint: .isDirectory).path
    let batch = await session.change([id], change)
    try await CategoryJournalTests.until("the move under way") { await Self.kinds(session) == [.batch, .move] }

    // What keeps a device awake and what "When everything is done" goes by, from that update.
    let update = try #require(await session.lastPublished)
    var work = TransferWork()
    work.update(update)
    #expect(work.moving.isSuperset(of: [.batch, .move]))
    #expect(!work.state.isDone)
    #expect(KeepAwake.whileTransferring.holds(work.state, power: .mains, batteryLevel: 20))

    gate.signal()
    try await CategoryJournalTests.until("the end of the batch") { await session.batches().first { $0.id == batch }?.isFinished == true }
    try await CategoryJournalTests.until("the end of the work") { await Self.kinds(session).isEmpty }
    let after = try #require(await session.lastPublished)
    work.update(after)
    #expect(!work.moving.contains(.batch) && !work.moving.contains(.move))
    await session.shutdown()
  }
}
