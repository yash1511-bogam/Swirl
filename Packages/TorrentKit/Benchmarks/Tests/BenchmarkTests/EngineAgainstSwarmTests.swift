import Foundation
import Testing
import TorrentEngine

@testable import BenchKit
@testable import BenchScenarios
@testable import BenchSwarm

/// Swirl's engine and the simulated peers together, as every scenario has them: a download in plaintext, one that has to be
/// encrypted, and seeding to leechers. Over the loopback interface only, and without measuring anything.
@Suite("The engine against simulated peers", .serialized, .timeLimit(.minutes(3)))
struct EngineAgainstSwarmTests {
  struct Place {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlBenchEngine-\(UUID().uuidString)")
    var downloads: URL { root.appending(path: "downloads") }

    func session(encryption: EncryptionMode) -> TorrentSession {
      var settings = EngineSettings()
      settings.encryption = encryption.rawValue
      return TorrentSession(configuration: settings.configuration(downloads: downloads), databaseURL: root.appending(path: "Library.sqlite"))
    }

    func torrent(_ spec: FixtureSpec) async throws -> (Data, URL) {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let data = try await FixtureBuilder.torrent(for: spec)
      let url = root.appending(path: "fixture.torrent")
      try data.write(to: url)
      return (data, url)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
  }

  /// Waits for the engine's word that a transfer is complete.
  static func completion(_ id: TorrentID, _ session: TorrentSession) async -> Bool {
    let events = session.events
    return await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await event in events {
          if case .completed(let done, _) = event, done == id { return true }
          if case .failed(let failed, _, _) = event, failed == id { return false }
        }
        return false
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(120))
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      return first
    }
  }

  @Test(arguments: [EncryptionMode.prefer, .require])
  func downloadsFromASimulatedSeed(encryption: EncryptionMode) async throws {
    let place = Place()
    defer { place.cleanup() }
    let spec = FixtureSpec.single("Engine.bin", length: 2_000_000, pieceLength: 64 * 1024, seed: 31)
    let (data, url) = try await place.torrent(spec)
    let swarm = try Swarm(plan: SwarmPlan(fixture: spec, torrent: url.path, peers: [PeerProfile(role: .seed, encryption: encryption == .require)]))
    swarm.start()
    defer { swarm.stop() }
    let session = place.session(encryption: encryption)
    await session.start()
    var options = AddTorrentOptions()
    options.saveDirectory = place.downloads
    let id = try await session.add(torrentFile: data, options: options)
    await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: swarm.ports[0]))
    let isComplete = await Self.completion(id, session)
    await session.shutdown()
    #expect(isComplete)
    let file = try Data(contentsOf: place.downloads.appending(path: "Engine.bin"))
    #expect(file == spec.generator(for: ["Engine.bin"]).bytes(at: 0, count: 2_000_000))
    if encryption == .require { #expect(swarm.snapshot.encryptedConnections >= 1) }
  }

  @Test func seedsToSimulatedLeechers() async throws {
    let place = Place()
    defer { place.cleanup() }
    let spec = FixtureSpec.single("Seeded.bin", length: 1_500_000, pieceLength: 32 * 1024, seed: 32)
    let (data, url) = try await place.torrent(spec)
    let content = place.root.appending(path: "content")
    try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
    try spec.generator(for: ["Seeded.bin"]).bytes(at: 0, count: 1_500_000).write(to: content.appending(path: "Seeded.bin"))
    let swarm = try Swarm(
      plan: SwarmPlan(fixture: spec, torrent: url.path, peers: [PeerProfile(role: .leecher), PeerProfile(role: .leecher)], verify: true))
    swarm.start()
    defer { swarm.stop() }
    let session = place.session(encryption: .prefer)
    await session.start()
    var options = AddTorrentOptions()
    options.saveDirectory = content
    // The files are there, so it checks them and seeds.
    let id = try await session.add(torrentFile: data, options: options)
    _ = try await SubjectProcess.library(session, expected: 1, timeout: 60)
    var isSeeding = false
    for _ in 0..<600 {
      if let snapshot = await session.details(for: id)?.snapshot, snapshot.isComplete, snapshot.activity == .seeding {
        isSeeding = true
        break
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    guard isSeeding else {
      await session.shutdown()
      Issue.record("The engine didn't find its files complete")
      return
    }
    for port in swarm.ports { await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: port)) }
    var received: Int64 = 0
    for _ in 0..<1_200 {
      received = swarm.snapshot.received
      if received >= 2 * 1_500_000, swarm.snapshot.piecesCompleted + swarm.snapshot.piecesWrong >= 2 * swarm.fixture.pieceCount { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    await session.shutdown()
    #expect(received == 2 * 1_500_000)
    #expect(swarm.snapshot.piecesWrong == 0)
    #expect(swarm.snapshot.piecesCompleted == 2 * swarm.fixture.pieceCount)
  }
}
