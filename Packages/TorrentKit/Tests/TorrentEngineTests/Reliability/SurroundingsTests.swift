#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// Broken surroundings, made with fakes: a full drive, a slow one, missing rights, a clock that jumps years both
/// ways, no name service, a service that answers nonsense and a device that's too hot. Whatever happens, nothing that was
/// confirmed is lost, the rest of Swirl goes on, and it carries on by itself once things are right again.
@Suite("Broken surroundings", .serialized, .timeLimit(.minutes(3)))
struct SurroundingsTests {
  /// The value, or nil if it takes longer than `limit`.
  static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask { await work() }
      group.addTask {
        try? await Task.sleep(for: limit)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
  }

  static func waitFor(_ session: TorrentSession, _ id: TorrentID, atMost seconds: Int = 60, _ condition: (TorrentSnapshot) -> Bool) async -> TorrentSnapshot? {
    for _ in 0..<(seconds * 10) {
      if let snapshot = await session.details(for: id)?.snapshot, condition(snapshot) { return snapshot }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return nil
  }

  static func disk(of session: TorrentSession, _ id: TorrentID) async -> DiskStorage? { await session.controllers[id]?.storage as? DiskStorage }

  // MARK: Drives

  @Test func aFullDriveStopsTheTransferAndLosesNothing() async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let first = await scene.receiver()
    defer { Task { await first.shutdown() } }
    let id = try await first.add(torrentFile: scene.torrent)
    await first.setLimits(id, download: 150_000, upload: nil)
    await scene.connect(first)
    #expect(await Self.waitFor(first, id) { $0.progress > 0.2 } != nil)
    let disk = try #require(await Self.disk(of: first, id))
    await disk.simulate(DiskFaults(fullAfter: 0))
    // It stops, and says why, instead of going on with holes.
    let stopped = await Self.waitFor(first, id) { $0.activity != .downloading && ($0.notice != nil || $0.errorMessage != nil) }
    #expect(stopped != nil, "a full drive stops the transfer with a message")
    // The session itself still answers.
    #expect(await Self.within(.seconds(5)) { await first.memoryUsage() } != nil)
    await first.shutdown()
    // Everything the library has is on the drive and checks out.
    let stored = try #require(try await scene.stored())
    let have = try #require(stored.resume.have.flatMap { Bitfield(bytes: $0, count: scene.info.pieceCount) })
    let check = DiskStorage(info: scene.info, saveDirectory: scene.side.leechDirectory)
    for piece in 0..<scene.info.pieceCount where have[piece] { #expect(await check.verify(piece: piece, info: scene.info), "piece \(piece) was recorded but isn't there") }
    await check.closeAll()
    // With room again, it carries on from there.
    let second = await scene.receiver()
    defer { Task { await second.shutdown() } }
    await scene.connect(second)
    await second.resume([id])
    try await LoopbackTransferTests.waitForCompletion(second, id: id)
    try LoopbackTransferTests.assertIdentical(scene.content, scene.album)
    await second.shutdown()
    await scene.finish()
  }

  @Test func aSlowDriveHoldsUpOnlyWhatGoesToIt() async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let session = await scene.receiver()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: scene.torrent)
    await scene.connect(session)
    #expect(await Self.waitFor(session, id) { $0.progress > 0.05 } != nil)
    // The drive takes nothing for three seconds.
    let gate = DispatchSemaphore(value: 0)
    DiskScheduler.shared.drive(for: scene.side.leechDirectory).queue.async { _ = gate.wait(timeout: .now() + 3) }
    try await Task.sleep(for: .milliseconds(300))
    #expect(await Self.within(.seconds(2)) { await session.memoryUsage() } != nil, "the session answers while the drive is stuck")
    #expect(await session.memoryUsage().reserved <= session.memoryBudget.usage.limit)
    gate.signal()
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try LoopbackTransferTests.assertIdentical(scene.content, scene.album)
    let details = try #require(await session.details(for: id))
    #expect(details.hashFailures == 0)
    await session.shutdown()
    await scene.finish()
  }

  @Test(.enabled(if: geteuid() != 0, "Someone who may do anything has every right"))
  func missingRightsStopTheTransferUntilTheyreBack() async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let files = FileManager.default
    try files.createDirectory(at: scene.side.leechDirectory, withIntermediateDirectories: true)
    try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.side.leechDirectory.path)
    defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scene.side.leechDirectory.path) }
    let session = await scene.receiver()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: scene.torrent)
    await scene.connect(session)
    let stopped = await Self.waitFor(session, id) { $0.activity == .error || $0.errorMessage != nil || $0.notice != nil }
    #expect(stopped != nil, "a folder Swirl may not write to stops the transfer with a message")
    #expect(stopped?.progress ?? 0 < 1)
    // The rights come back, and the person resumes it.
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scene.side.leechDirectory.path)
    await session.resume([id])
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try LoopbackTransferTests.assertIdentical(scene.content, scene.album)
    await session.shutdown()
    await scene.finish()
  }

  // MARK: The clock

  static let years: TimeInterval = 10 * 365 * 24 * 3600

  /// A ban lasts as long as it was given, whichever way the clock jumps: a clock years ahead ends it, and one that goes back
  /// further than the ban is long doesn't make it last for years.
  @Test func bansSurviveAClockThatJumps() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let ban = AddressBan(address: "203.0.113.9", reason: .corruptData, started: start, ends: start.addingTimeInterval(3600))
    #expect(ban.isActive(at: start.addingTimeInterval(60)))
    #expect(ban.isActive(at: start.addingTimeInterval(-600)), "a clock that's a few minutes off keeps the ban")
    #expect(!ban.isActive(at: start.addingTimeInterval(Self.years)))
    #expect(!ban.isActive(at: start.addingTimeInterval(-Self.years)))
    let byHand = AddressBan(address: "203.0.113.10", reason: .byHand, started: start, ends: nil)
    #expect(byHand.isActive(at: start.addingTimeInterval(-Self.years)) && byHand.isActive(at: start.addingTimeInterval(Self.years)))
  }

  /// The month's mobile data isn't forgotten when the clock jumps years ahead or back and returns, which would let Swirl use
  /// more than the person allowed.
  @Test func mobileDataIsCountedWhateverTheClockSays() async {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlClock-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: folder) }
    let session = TorrentSession(configuration: SessionConfiguration(downloadDirectory: folder), databaseURL: folder.appending(path: "library.sqlite"))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    _ = await session.noteMobileData(1_000_000, at: now)
    // Years ahead: a month of its own.
    _ = await session.noteMobileData(500, at: now.addingTimeInterval(Self.years))
    #expect(await session.mobileDataUse(at: now.addingTimeInterval(Self.years)).used == 500)
    // Back again: what was counted this month is still there, with what came meanwhile.
    _ = await session.noteMobileData(0, at: now)
    #expect(await session.mobileDataUse(at: now).used == 1_000_500)
    // Years back, and forward again: nothing is forgotten either.
    _ = await session.noteMobileData(250, at: now.addingTimeInterval(-Self.years))
    #expect(await session.mobileDataUse(at: now.addingTimeInterval(-Self.years)).used == 1_000_750)
    _ = await session.noteMobileData(0, at: now)
    #expect(await session.mobileDataUse(at: now).used == 1_000_750)
  }

  /// Trying a cloud service again waits as long as it should, also when the clock jumps between tries.
  @Test func cloudRetriesKeepTheirPaceWhenTheClockJumps() throws {
    var retry = DestinationRetry()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let moments = [0, Self.years, -Self.years, 60, -3600, Self.years * 2, 0]
    var previous = 0.0
    for (index, offset) in moments.enumerated() {
      let next = retry.failed(.temporary, now: start.addingTimeInterval(offset), jitter: 0.5)
      let delay = try #require(next)
      #expect(delay >= DestinationRetry.first * 0.9 && delay <= DestinationRetry.longest * 1.1)
      #expect(index == 0 || delay >= previous, "it never waits less after another failure")
      previous = delay
    }
    #expect(retry.since == start, "the trouble began with the first failure")
    #expect(retry.failures == moments.count)
  }

  // MARK: Services

  /// A web seed whose name can't be found and one that answers nonsense don't hold up the transfer, which gets everything
  /// right from its peer.
  @Test func noNameServiceAndNonsenseDontStopATransfer() async throws {
    let fixture = try await WebSeedTests.Fixture(webSeeds: ["http://nowhere.example/pub/", "http://nonsense.example/pub/"])
    defer { fixture.cleanup() }
    // What a proxy says when it can't find a name, and garbage that claims to be the parts that were asked for.
    fixture.server.route("nowhere.example") { _ in WebSeedServer.Response(status: 502, body: Data("Could not resolve host".utf8)) }
    fixture.server.route("nonsense.example") { request in
      var junk = Data(count: 48 << 10)
      junk.withUnsafeMutableBytes { raw in for index in raw.indices { raw[index] = UInt8(truncatingIfNeeded: index &* 131 &+ 7) } }
      let first = request.range?.first ?? 0
      return WebSeedServer.Response(status: 206, headers: ["Content-Range": "bytes \(first)-\(first + 9)/10", "Content-Type": "text/html"], body: junk)
    }
    let seeder = fixture.workspace.session("seed", directory: fixture.workspace.seedDirectory, encryption: .prefer)
    seeder.useWebSeedWay(WebSeedWay(network: fixture.server.network(), timing: WebSeedTests.quick))
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    let id = try await seeder.add(torrentFile: fixture.torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    // Slowly, so that the web seeds are asked too.
    await seeder.setLimits(id, download: nil, upload: 96_000)
    let session = fixture.workspace.session("leech", directory: fixture.workspace.leechDirectory, encryption: .prefer)
    defer { Task { await session.shutdown() } }
    session.useWebSeedWay(WebSeedWay(network: fixture.server.network(names: ["nowhere.example": []]), timing: WebSeedTests.quick))
    await session.start()
    _ = try await session.add(torrentFile: fixture.torrent)
    await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)
    #expect(!fixture.server.requests(to: "nonsense.example").isEmpty, "the service that answers nonsense was asked")
    let details = try #require(await session.details(for: id))
    // Neither got anything in that counts.
    #expect(details.webSeeds.allSatisfy { $0.state != .downloading })
    await session.shutdown()
    await seeder.shutdown()
  }

  // MARK: Heat

  /// A device that's too hot holds transfers back, says so, and they carry on once it cooled down.
  @Test func aDeviceThatsTooHotWaitsUntilItCools() async throws {
    let scene = try await CrashScene()
    defer { Task { await scene.finish() } }
    let session = await scene.receiver()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: scene.torrent)
    await session.setLimits(id, download: 150_000, upload: nil)
    await scene.connect(session)
    #expect(await Self.waitFor(session, id) { $0.progress > 0.1 } != nil)
    await session.deviceChanged(DeviceState(heat: .critical))
    let waiting = await Self.waitFor(session, id, atMost: 20) { $0.activity != .downloading && $0.downloadRate < 1 }
    #expect(waiting != nil, "a hot device stops the download")
    let held = await session.statistics.waiting == .heat || waiting?.waitReason == .heat
    #expect(held, "and says that it's the heat")
    #expect(waiting?.progress ?? 1 < 1)
    await session.deviceChanged(DeviceState(heat: .nominal))
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try LoopbackTransferTests.assertIdentical(scene.content, scene.album)
    await session.shutdown()
    await scene.finish()
  }
}
