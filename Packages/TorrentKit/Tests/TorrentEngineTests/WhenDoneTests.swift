import Foundation
import Testing
@testable import TorrentEngine

/// "When everything is done" with real transfers: what the Mac goes by before it quits Swirl, sleeps or shuts down.
/// Its countdown begins once `WorkState.isDone` holds for the list that `WorkMonitor` makes of every update of the session
/// (`TransferWork`), and ends when that's no longer so. So here two real sessions move data over the loopback interface,
/// and their updates go into that list the way `WorkMonitor` takes them in. A download that waits for its turn or hasn't
/// got anything for a long while is still left to do, a paused or removed one isn't, and seeding never counts. Moves,
/// unpacking and batches are in SessionWorkTests, checks in TransferWorkTests.
@Suite("When everything is done", .serialized, .timeLimit(.minutes(3)))
struct WhenDoneTests {
  /// What `WorkMonitor` (App/Model/WorkMonitor.swift) does with the session's updates: it takes in each that says
  /// something new about the torrents, and otherwise looks again, so that what has waited long enough stops counting.
  final class Monitor {
    private(set) var work = TransferWork()
    private var seen: (torrents: [TorrentSnapshot], work: SessionWork)?
    /// Time that went by without news, beyond the clock's.
    private var skipped: Duration = .zero

    var state: WorkState { work.state }

    func take(_ update: SessionUpdate?) {
      guard let update else { return }
      let now = ContinuousClock.now + skipped
      if seen?.torrents != update.torrents || seen?.work != update.work {
        seen = (update.torrents, update.work)
        work.update(update, now: now)
      } else {
        work.look(at: now)
      }
    }

    /// As if `duration` went by without anything new: what waits for longer than its patience doesn't move anymore.
    func skip(_ duration: Duration) { skipped += duration }
  }

  /// Takes in the session's updates until `condition` holds for the list and the torrents.
  private static func until(
    _ what: String, _ session: TorrentSession, _ monitor: Monitor, within seconds: Int = 60, _ condition: (WorkState, [TorrentSnapshot]) -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
      let update = await session.lastPublished
      monitor.take(update)
      if let update, condition(monitor.state, update.torrents) { return }
      try await Task.sleep(for: .milliseconds(50))
    }
    Issue.record("Never happened: \(what). The work: \(monitor.state)")
    throw CancellationError()
  }

  @Test func waitsForEveryDownloadAndNeverForSeeding() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let first = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    // The same files under another name, with pieces of another size, so that it's another torrent.
    let copy = workspace.seedDirectory.appending(path: "Second Album")
    try FileManager.default.copyItem(at: content, to: copy)
    var creating = TorrentCreator.Options()
    creating.pieceLength = 64 * 1024
    let second = try TorrentCreator().create(from: copy, options: creating)

    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    let firstID = try await seeder.add(torrentFile: first)
    let secondID = try await seeder.add(torrentFile: second)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: firstID)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: secondID)

    // One download at a time, so that the second waits for its turn.
    var configuration = SessionConfiguration(downloadDirectory: workspace.leechDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.encryption = .disabled
    configuration.maxActiveDownloads = 1
    let leecher = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "leech.sqlite"))
    defer { Task { await leecher.shutdown() } }
    await leecher.start()
    let monitor = Monitor()
    let seed = PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort)
    _ = try await leecher.add(torrentFile: first)
    // Slow enough to be seen while it moves.
    await leecher.setLimits(firstID, download: 64 * 1024, upload: nil)
    _ = try await leecher.add(torrentFile: second)
    await leecher.setLimits(secondID, download: 32 * 1024, upload: nil)
    await leecher.addPeer(firstID, address: seed)
    await leecher.addPeer(secondID, address: seed)

    // The first downloads and the second waits for its turn: neither is done.
    try await Self.until("the first downloads while the second waits", leecher, monitor) { state, torrents in
      state.moving.contains(.download) && torrents.contains { $0.id == secondID && $0.activity == .queuedForDownload }
    }
    #expect(monitor.state.waiting.contains(.download))
    #expect(!monitor.state.isDone)

    // Once the first is there, the second's turn comes, and it moves.
    await leecher.setLimits(firstID, download: nil, upload: nil)
    try await Self.until("the second downloads", leecher, monitor) { _, torrents in
      torrents.contains { $0.id == firstID && $0.isComplete } && torrents.contains { $0.id == secondID && $0.activity == .downloading && $0.downloadedTotal > 0 }
    }
    #expect(!monitor.state.isDone)

    // The seed goes away halfway. However long the second then gets nothing, it's still left to do: a Mac that slept now
    // wouldn't have it when the person comes back.
    await seeder.shutdown()
    try await Self.until("nothing arrives anymore", leecher, monitor) { _, torrents in
      torrents.contains { $0.id == secondID && $0.downloadRate < 1 && !$0.isComplete }
    }
    monitor.skip(TransferWork.patience + .seconds(1))
    monitor.take(await leecher.lastPublished)
    #expect(!monitor.state.moving.contains(.download))
    #expect(monitor.state.waiting.contains(.download))
    #expect(!monitor.state.isDone)

    // Paused, it isn't waited for. What's left is the first, which seeds, and seeding never ends by itself: done.
    await leecher.pause([secondID])
    try await Self.until("only seeding is left", leecher, monitor) { state, _ in state.isDone }
    #expect(monitor.state.isSeeding)
    #expect(KeepAwake.alsoWhileSeeding.holds(monitor.state, power: .mains, batteryLevel: 20))

    // Going on again is something to wait for, also while nothing has arrived yet.
    await leecher.resume([secondID])
    try await Self.until("the second runs again", leecher, monitor) { state, _ in !state.isDone }
    #expect(monitor.state.moving.contains(.download))

    // Removed, it's no longer anything to wait for.
    await leecher.remove([secondID], deleteData: true)
    try await Self.until("only seeding is left again", leecher, monitor) { state, _ in state.isDone }
    await leecher.shutdown()
  }
}
