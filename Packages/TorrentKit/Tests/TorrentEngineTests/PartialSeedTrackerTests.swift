import Foundation
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// What trackers and the DHT hear from a download that skipped files (BEP 21): what's missing of the whole torrent,
/// "paused" instead of nothing, and neither "completed" nor the DHT's seed flag until every piece is here. Then "completed"
/// goes once.
@Suite("Partial seeds and trackers", .serialized, .timeLimit(.minutes(3)))
struct PartialSeedTrackerTests {
  private let workspace = LoopbackTransferTests.Workspace()

  /// What the tracker below heard: BEP 15's event number and `left`.
  private struct Announcement: Sendable, Equatable {
    var event: UInt32
    var left: UInt64
  }

  private final class Box: Sendable {
    let socket = Mutex<UDPSocket?>(nil)
    let heard = Mutex<[Announcement]>([])
  }

  /// A UDP tracker on this Mac that answers every announcement without peers, and notes each one.
  private final class Recorder: Sendable {
    let port: UInt16
    let socket: UDPSocket
    private let box: Box

    init() throws {
      let box = Box()
      self.box = box
      socket = try UDPSocket(port: 0, queue: DispatchQueue(label: "announce recorder")) { data, from in
        guard data.count >= 16, let socket = box.socket.withLock({ $0 }) else { return }
        var reply = Data()
        switch data.uint32BE(at: 8) {
        case 0:
          reply.appendBE(UInt32(0))
          reply.append(data.dropFirst(12).prefix(4))
          reply.appendBE(UInt64(42))
        case 1 where data.count >= 98:
          box.heard.withLock { $0.append(Announcement(event: data.uint32BE(at: 80), left: data.uint64BE(at: 64))) }
          reply.appendBE(UInt32(1))
          reply.append(data.dropFirst(12).prefix(4))
          for value: UInt32 in [1800, 0, 0] { reply.appendBE(value) }
        default: return
        }
        socket.send(reply, to: from)
      }
      port = socket.localPort
      box.socket.withLock { $0 = self.socket }
    }

    var announcements: [Announcement] { box.heard.withLock { $0 } }
  }

  @Test func eventsForPartialSeeds() {
    // HTTP trackers hear "event=paused"; BEP 15 has no number for it, so UDP trackers hear a regular announcement.
    #expect(TrackerEvent.paused.rawValue == "paused")
    #expect(TrackerEvent.paused.udpCode == 0)
    #expect(TrackerEvent.completed.udpCode == 1 && TrackerEvent.started.udpCode == 2 && TrackerEvent.stopped.udpCode == 3)
    // It comes with every regular announcement, so it mustn't make each one go past the trackers' intervals.
    #expect(!TrackerEvent.paused.isNews && !TrackerEvent.none.isNews)
    #expect(TrackerEvent.started.isNews && TrackerEvent.completed.isNews && TrackerEvent.stopped.isNews)
  }

  /// A partial seed's "paused" waits for the tracker's interval like a regular announcement.
  @Test func pausedHoldsToTheTrackersInterval() async {
    let tracker = TrackerTests.FakeTracker()
    let announcer = TrackerAnnouncer(tiers: [["udp://partial.test:1/announce"]], scheduler: TrackerScheduler { _, _ in tracker })
    await TrackerTests.announce(announcer, TrackerTests.hash(21))
    await TrackerTests.announce(announcer, TrackerTests.hash(21), event: .paused)
    #expect(tracker.state.withLock { $0.requests.map(\.event) } == [.started])
  }

  /// A download without its largest file: trackers hear what's missing of the whole torrent and "paused", not "completed",
  /// and the DHT wouldn't hear "seed". Once that file is wanted after all and has arrived, trackers hear "completed" once.
  @Test func aDownloadOfSomeFilesCompletesTheTorrentOnlyWithEverything() async throws {
    defer { workspace.cleanup() }
    let recorder = try Recorder()
    defer { recorder.socket.close() }
    var options = TorrentCreator.Options()
    options.format = .v1
    options.pieceLength = 16 * 1024
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: options)
    let info = try Metainfo(data: torrent).info
    let skipped = try #require(info.files.firstIndex { $0.name == "a.raw" })
    // What a download without that file has: every piece of the other files, also those it shares with it.
    let layout = StorageLayout(info: info)
    var kept = Set<Int>()
    for index in info.files.indices where index != skipped && !info.files[index].isPadding {
      if let range = layout.pieceRange(ofFile: index) { kept.formUnion(range) }
    }
    let missing = info.spanLength - kept.reduce(Int64(0)) { $0 + Int64(info.pieceSize($1)) }
    #expect(missing > 0)

    let seed = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await seed.shutdown() } }
    try FileManager.default.createDirectory(at: workspace.leechDirectory, withIntermediateDirectories: true)
    let leech = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await leech.shutdown() } }
    await seed.start()
    await leech.start()
    let seedID = try await seed.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seed, id: seedID)
    var adding = AddTorrentOptions()
    adding.startPaused = true
    adding.filePriorities = [skipped: .skip]
    let id = try await leech.add(torrentFile: torrent, options: adding)
    await leech.addTracker(id, url: "udp://127.0.0.1:\(recorder.port)/announce")
    await leech.resume([id])
    let seedAddress = PeerAddress(host: "127.0.0.1", port: await seed.listeningPort)
    await leech.addPeer(id, address: seedAddress)
    try await LoopbackTransferTests.waitForCompletion(leech, id: id)

    let controller = try #require(await leech.controllers[id])
    let regular = await controller.announceParameters(event: .none)
    #expect(regular.event == .paused)
    #expect(regular.left == missing)
    #expect(await controller.hasEverything == false)
    // What trackers hear now, past their interval: a regular announcement over UDP, with what's missing.
    await leech.reannounce([id])
    #expect(await SeedingTests.eventually { recorder.announcements.contains { $0.event == 0 && $0.left == UInt64(missing) } })
    #expect(recorder.announcements.first?.event == 2)
    #expect(!recorder.announcements.contains { $0.event == 1 }, "A download of some of the files said it completed the torrent")

    await leech.setFilePriorities(id, [skipped: .normal])
    await leech.addPeer(id, address: seedAddress)
    #expect(await SeedingTests.eventually(within: 90) { recorder.announcements.contains { $0.event == 1 } })
    let completed = recorder.announcements.filter { $0.event == 1 }
    #expect(completed == [Announcement(event: 1, left: 0)])
    #expect(await controller.hasEverything)
    #expect(await controller.announceParameters(event: .none).event == TrackerEvent.none)
    await leech.shutdown()
    await seed.shutdown()
  }
}
