import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Downloads that go straight to a destination, such as cloud storage, and never touch this Mac.
@Suite("Destinations", .serialized, .timeLimit(.minutes(5)))
struct DestinationTests {
  struct Problem: Error, LocalizedError {
    var isTemporary: Bool
    var errorDescription: String? { isTemporary ? "The connection was lost." : "The storage is full." }
  }

  /// Keeps files in memory. Like cloud storage, it only counts what arrived in whole parts. MemoryTests use it too.
  final class Destination: TorrentDestination {
    struct State {
      var files: [String: Data] = [:]
      var unfinished: [String: Data] = [:]
      var continuedAt: [Int64] = []
      var written = 0
      /// Fails once this much was written.
      var failure: (after: Int, problem: Problem)?
      var deletionFailure: Problem?
      /// Takes no more than this until it's raised, so a test knows how far a file got however fast the Mac is.
      var limit = Int.max
      /// Forgets what was sent of unfinished files, as services do after a while.
      var losesUnfinished = false
      /// Which sink an unfinished file belongs to: the one that opened it last. Like a service's uploads, what an earlier one
      /// still does or gives up, which may take until then, doesn't touch it.
      var owners: [String: ObjectIdentifier] = [:]
    }
    static let part = 50_000
    let state = Mutex(State())
    let delay: Duration

    init(delay: Duration = .zero) { self.delay = delay }

    func open(_ path: [String], size: Int64, resuming checkpoint: Data?) async throws -> any TorrentFileSink {
      let name = path.joined(separator: "/")
      let start = checkpoint.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
      state.withLock {
        $0.unfinished[name] = Data(($0.unfinished[name] ?? Data()).prefix(start))
        if start > 0 { $0.continuedAt.append(Int64(start)) }
      }
      let sink = Sink(self, name, size, Int64(start))
      state.withLock { $0.owners[name] = ObjectIdentifier(sink) }
      return sink
    }

    func delete(_ path: [String], size: Int64, place: String?) async throws {
      try state.withLock {
        if let failure = $0.deletionFailure { throw failure }
        let name = try #require(place)
        #expect(name == path.joined(separator: "/") + "*" && $0.files[path.joined(separator: "/")]?.count == Int(size))
        $0.files[path.joined(separator: "/")] = nil
      }
    }

    private final class Sink: TorrentFileSink {
      /// Not the name that was asked for, as when that's taken.
      var place: String { name + "*" }
      let start: Int64
      private let owner: Destination
      private let name: String
      private let size: Int64
      init(_ owner: Destination, _ name: String, _ size: Int64, _ start: Int64) {
        self.owner = owner
        self.name = name
        self.size = size
        self.start = start
      }
      func write(_ data: Data) async throws {
        try await Task.sleep(for: owner.delay)
        if start > 0, owner.state.withLock({ $0.losesUnfinished }) {
          owner.state.withLock { $0.losesUnfinished = false }
          throw UnfinishedFileIsGone(Problem(isTemporary: false))
        }
        while owner.state.withLock({ $0.written + data.count > $0.limit }) { try await Task.sleep(for: .milliseconds(5)) }
        try owner.state.withLock {
          // On a busy Mac, one that was stopped can get here only once the limit was raised for the next one.
          try Task.checkCancellation()
          // Given up or opened anew meanwhile: a real one takes nothing more then, either.
          guard $0.unfinished[name] != nil, $0.owners[name] == ObjectIdentifier(self) else { throw CancellationError() }
          if let failure = $0.failure, $0.written + data.count > failure.after {
            $0.failure = nil
            throw failure.problem
          }
          $0.written += data.count
          $0.unfinished[name]! += data
        }
      }
      func finish() async throws {
        owner.state.withLock {
          $0.files[name] = $0.unfinished.removeValue(forKey: name)
          #expect($0.files[name]?.count == Int(size))
        }
      }
      func cancel() async {
        owner.state.withLock { if $0.owners[name] == ObjectIdentifier(self) { $0.unfinished[name] = nil } }
      }
      func checkpoint() async -> Data? {
        let arrived = owner.state.withLock { $0.unfinished[name]?.count ?? 0 } / Destination.part * Destination.part
        return arrived == 0 ? nil : Data("\(arrived)".utf8)
      }
    }
  }

  struct Setup {
    let workspace = LoopbackTransferTests.Workspace()
    let content: URL
    let torrent: Data
    let seeder: TorrentSession
    let id: TorrentID

    init(format: TorrentCreator.Format = .hybrid) async throws {
      content = try workspace.makeContent()
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = 32 * 1024
      torrent = try TorrentCreator().create(from: content, options: options)
      let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .prefer)
      self.seeder = seeder
      await seeder.start()
      do {
        id = try await seeder.add(torrentFile: torrent)
        try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
      } catch {
        await seeder.shutdown()
        throw error
      }
    }

    func leecher(_ destination: Destination?) async -> TorrentSession {
      let session = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
      session.setDestinations { name in
        guard name == "my cloud", let destination else { return .unavailable(message: "The connection was removed.") }
        return .ready(destination) { ($0 as? Problem)?.isTemporary == true }
      }
      await session.start()
      return session
    }

    func connect(_ session: TorrentSession) async {
      await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    }

    func check(_ destination: Destination, without skipped: [String] = []) throws {
      let files = destination.state.withLock { $0.files }
      let expected = ["photos/a.raw", "photos/b.raw", "notes.txt", "empty.txt"].filter { !skipped.contains($0) }
      #expect(Set(files.keys) == Set(expected.map { "Holiday Album/" + $0 }))
      for name in expected { #expect(try files["Holiday Album/" + name] == Data(contentsOf: content.appending(path: name)), "\(name) differs") }
      #expect(destination.state.withLock { $0.unfinished.isEmpty })
      // The point of it all: nothing was saved on this Mac.
      #expect((try? FileManager.default.subpathsOfDirectory(atPath: workspace.leechDirectory.path)) ?? [] == [])
    }
  }

  static func wait(_ session: TorrentSession, _ id: TorrentID, until condition: (TorrentSnapshot) -> Bool) async throws -> TorrentSnapshot {
    let deadline = ContinuousClock.now + .seconds(150)
    while ContinuousClock.now < deadline {
      if let snapshot = await session.details(for: id)?.snapshot, condition(snapshot) { return snapshot }
      try await Task.sleep(for: .milliseconds(50))
    }
    let details = await session.details(for: id)
    Issue.record("Never happened: \(String(describing: details?.snapshot.activity)) \(details?.snapshot.progress ?? -1) \(details?.events.map(\.message) ?? [])")
    throw CancellationError()
  }

  static func added() -> AddTorrentOptions {
    var options = AddTorrentOptions()
    options.destination = "my cloud"
    return options
  }

  @Test(arguments: [TorrentCreator.Format.v1, .v2, .hybrid]) func sendsEverything(_ format: TorrentCreator.Format) async throws {
    let setup = try await Setup(format: format), destination = Destination()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    let session = await setup.leecher(destination)
    defer { Task { await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    let done = try await Self.wait(session, setup.id) { $0.isComplete }
    #expect(done.destination == "my cloud" && done.completedDate != nil)
    _ = try await Self.wait(session, setup.id) { $0.activity == .stopped }
    try setup.check(destination)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  @Test func startsFromAMagnetLinkAndSkipsFiles() async throws {
    let setup = try await Setup(), destination = Destination()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    let session = await setup.leecher(destination)
    defer { Task { await session.shutdown() } }
    let magnet = MagnetLink.magnetURI(for: try Metainfo(data: setup.torrent).info, trackers: [])
    _ = try await session.add(magnet: magnet, options: Self.added())
    await session.setLimits(setup.id, download: 200_000, upload: nil)
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.hasMetadata }
    let files = try #require(await session.details(for: setup.id)?.files)
    await session.setFilePriorities(setup.id, [try #require(files.first { $0.name == "b.raw" }).index: .skip])
    await session.setLimits(setup.id, download: nil, upload: nil)
    _ = try await Self.wait(session, setup.id) { $0.isComplete }
    try setup.check(destination, without: ["photos/b.raw"])
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  @Test func continuesWhenTheConnectionComesBack() async throws {
    let setup = try await Setup(), destination = Destination()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    destination.state.withLock { $0.failure = (400_000, Problem(isTemporary: true)) }
    let session = await setup.leecher(destination)
    defer { Task { await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    let waiting = try await Self.wait(session, setup.id) { $0.notice != nil }
    // And when it tries again.
    #expect(waiting.notice?.hasPrefix("The connection was lost. ") == true)
    #expect(waiting.activity == .downloading && !waiting.isComplete)
    _ = try await Self.wait(session, setup.id) { $0.isComplete && $0.notice == nil }
    #expect(destination.state.withLock { $0.continuedAt.first ?? 0 } >= 100_000)
    try setup.check(destination)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  @Test func continuesAfterPausingAndQuitting() async throws {
    let setup = try await Setup(), destination = Destination(delay: .milliseconds(1))
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    // Each stop comes in the middle of the first file, which has 700,000 bytes.
    func arrive(_ bytes: Int) async throws {
      let deadline = ContinuousClock.now + .seconds(150)
    while ContinuousClock.now < deadline {
        if destination.state.withLock({ $0.written >= bytes }) { return }
        try await Task.sleep(for: .milliseconds(50))
      }
      Issue.record("Only \(destination.state.withLock { $0.written }) of \(bytes) bytes arrived")
      throw CancellationError()
    }
    destination.state.withLock { $0.limit = 300_000 }
    var session = await setup.leecher(destination)
    defer { Task { [session] in await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    try await arrive(200_000)
    await session.pause([setup.id])
    _ = try await Self.wait(session, setup.id) { $0.activity == .paused }
    #expect(destination.state.withLock { $0.continuedAt } == [])

    let beforeResuming = destination.state.withLock { $0.limit = $0.written + 250_000; return $0.written }
    await session.resume([setup.id])
    await setup.connect(session)
    try await arrive(beforeResuming + 150_000)
    await session.shutdown()
    #expect(destination.state.withLock { $0.continuedAt.count } == 1)

    destination.state.withLock { $0.limit = .max }
    session = await setup.leecher(destination)
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.isComplete }
    let continuedAt = destination.state.withLock { $0.continuedAt }
    #expect(continuedAt.count == 2 && continuedAt[0] >= 150_000 && continuedAt[1] > continuedAt[0])
    // Only what hadn't arrived in a whole part was sent twice.
    #expect(destination.state.withLock { $0.written } < 1_045_678 + 2 * Destination.part + 2 * 32_768)
    try setup.check(destination)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  /// It used to try to continue the same file forever.
  @Test func startsAFileAgainThatTheServiceForgot() async throws {
    let setup = try await Setup(), destination = Destination(delay: .milliseconds(1))
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    destination.state.withLock { $0.limit = 300_000 }
    var session = await setup.leecher(destination)
    defer { Task { [session] in await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    for _ in 0..<600 where destination.state.withLock({ $0.written < 200_000 }) { try await Task.sleep(for: .milliseconds(50)) }
    await session.shutdown()
    destination.state.withLock {
      $0.limit = .max
      $0.losesUnfinished = true
    }
    session = await setup.leecher(destination)
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.isComplete }
    #expect(destination.state.withLock { $0.continuedAt.count == 1 && !$0.losesUnfinished })
    try setup.check(destination)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  @Test func stopsWhenItsDestinationIsRemoved() async throws {
    let setup = try await Setup(), destination = Destination(delay: .milliseconds(3))
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    let session = await setup.leecher(destination), removal = Removal()
    defer { Task { await session.shutdown() } }
    session.setDestinations { _ in
      removal.isDone ? .unavailable(message: "The connection was removed.") : .ready(destination) { _ in false }
    }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await session.setLimits(setup.id, download: 200_000, upload: nil)
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.progress > 0.2 }
    removal.finish()
    await session.destinationsChanged(for: [setup.id])
    let stopped = try await Self.wait(session, setup.id) { $0.activity == .error }
    #expect(stopped.errorMessage == "The connection was removed." && !stopped.isComplete)
    // Something that was on its way already may still land. Nothing comes after it.
    try await Task.sleep(for: .milliseconds(300))
    let written = destination.state.withLock { $0.written }
    try await Task.sleep(for: .seconds(1))
    #expect(destination.state.withLock { $0.written } == written)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  /// Both right after it arrived and after the app was opened again.
  @Test(arguments: [false, true]) func deletesWhatArrived(reopening: Bool) async throws {
    let setup = try await Setup(), destination = Destination()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    var session = await setup.leecher(destination)
    defer { Task { [session] in await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.isComplete && $0.activity == .stopped }
    if reopening {
      await session.shutdown()
      session = await setup.leecher(destination)
    }
    destination.state.withLock { $0.deletionFailure = Problem(isTemporary: false) }
    await #expect(throws: Problem.self) { try await session.deleteSentFiles(of: setup.id) }
    #expect(await session.details(for: setup.id)?.snapshot.isComplete == true)
    destination.state.withLock { $0.deletionFailure = nil }
    try await session.deleteSentFiles(of: setup.id)
    #expect(destination.state.withLock { $0.files.isEmpty && $0.unfinished.isEmpty })
    await session.remove([setup.id], deleteData: true)
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  /// What was only sent in part would take up space without being seen.
  @Test(arguments: [false, true]) func removesTheUnfinishedFile(reopening: Bool) async throws {
    let setup = try await Setup(), destination = Destination(delay: .milliseconds(1))
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    destination.state.withLock { $0.limit = 300_000 }
    var session = await setup.leecher(destination)
    defer { Task { [session] in await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    for _ in 0..<600 where destination.state.withLock({ $0.written < 200_000 }) { try await Task.sleep(for: .milliseconds(50)) }
    if reopening {
      await session.pause([setup.id])
      _ = try await Self.wait(session, setup.id) { $0.activity == .paused }
      await session.shutdown()
      session = await setup.leecher(destination)
    }
    #expect(destination.state.withLock { $0.unfinished.count } == 1)
    try await session.deleteSentFiles(of: setup.id)
    await session.remove([setup.id], deleteData: true)
    #expect(destination.state.withLock { $0.files.isEmpty && $0.unfinished.isEmpty })
    await session.shutdown()
    await setup.seeder.shutdown()
  }

  private final class Removal: Sendable {
    private let done = Mutex(false)
    var isDone: Bool { done.withLock { $0 } }
    func finish() { done.withLock { $0 = true } }
  }

  @Test func explainsWhatStoppedIt() async throws {
    let setup = try await Setup(), destination = Destination()
    defer { setup.workspace.cleanup() }
    defer { Task { [seeder = setup.seeder] in await seeder.shutdown() } }
    destination.state.withLock { $0.failure = (300_000, Problem(isTemporary: false)) }
    var session = await setup.leecher(destination)
    defer { Task { [session] in await session.shutdown() } }
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    await setup.connect(session)
    #expect(try await Self.wait(session, setup.id) { $0.activity == .error }.errorMessage == "The storage is full.")
    // With room again, it continues.
    await session.resume([setup.id])
    await setup.connect(session)
    _ = try await Self.wait(session, setup.id) { $0.isComplete }
    try setup.check(destination)
    await session.shutdown()

    session = await setup.leecher(nil)
    await session.remove([setup.id], deleteData: false)
    _ = try await session.add(torrentFile: setup.torrent, options: Self.added())
    #expect(try await Self.wait(session, setup.id) { $0.activity == .error }.errorMessage == "The connection was removed.")
    await session.shutdown()
    await setup.seeder.shutdown()
  }
}
