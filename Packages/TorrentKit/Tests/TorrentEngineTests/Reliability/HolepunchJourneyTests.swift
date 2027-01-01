import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// A line between real sessions that carries their uTP datagrams as they're sent, a little later, on a queue of its own.
/// Each session's uTP manager keeps its own clock and timer, as in the apps: only the socket it sends through is an end of
/// this line instead of the shared UDP socket.
final class LiveLine: Sendable {
  private let queue = DispatchQueue(label: "Swirl.test.live-line")
  private let ends = Mutex<[PeerAddress: SimulatedEnd]>([:])
  private let delay: DispatchTimeInterval

  /// - Parameter delay: One way.
  init(delay: DispatchTimeInterval = .milliseconds(10)) { self.delay = delay }

  func end(_ address: PeerAddress) -> SimulatedEnd {
    let end = SimulatedEnd(address: address) { [weak self] data, to in self?.carry(data, from: address, to: to) }
    ends.withLock { $0[address] = end }
    return end
  }

  private func carry(_ data: Data, from: PeerAddress, to: PeerAddress) {
    queue.asyncAfter(deadline: .now() + delay) { [weak self] in
      // Nothing answers for an address that has no end, as on the internet.
      self?.ends.withLock { $0[to] }?.arrive(data, from: from)
    }
  }
}

/// Whether the tests that go by the protocol's own clocks run, from the environment: they take minutes in real time, which
/// ordinary test runs shouldn't wait for or depend on. `SWIRL_REAL_TIME=1` runs them, as the reliability workflow does every
/// night. With xcodebuild its name begins with `TEST_RUNNER_`.
enum RealTime {
  static var isRequested: Bool {
    guard let text = ProcessInfo.processInfo.environment["SWIRL_REAL_TIME"]?.trimmingCharacters(in: .whitespaces) else { return false }
    return !text.isEmpty && text != "0"
  }
}

/// Holepunching from start to end through the transfers' own code (BEP 55): two sessions behind closed routers that
/// can't reach each other, and a third on the internet that both are connected to. The third passes one on to the other by
/// peer exchange; the direct connection gets no answer; the transfer asks the third for a rendezvous; the third introduces
/// them; both punch at once; and the file arrives whole over that connection.
///
/// The addresses are from the ranges for documentation, because loopback addresses are never punched (`HolepunchScope`),
/// and the routers are those of HolepunchTests on a line that runs in real time. Nothing leaves this computer: every
/// session connects by uTP alone, and every datagram goes over the line. It waits for the third's first peer exchange and
/// for a connection's timeout as the apps do, so it only runs when it's asked for (`RealTime`).
@Suite("Holepunching from start to end", .serialized, .enabled(if: RealTime.isRequested, "Set SWIRL_REAL_TIME=1"), .timeLimit(.minutes(3)))
struct HolepunchJourneyTests {
  static let hostA = "198.51.100.10"
  static let hostB = "203.0.113.20"
  static let hostRelay = "192.0.2.30"

  /// A session that connects to peers by uTP only, without the DHT or Local Peer Discovery.
  static func session(_ workspace: LoopbackTransferTests.Workspace, _ name: String, directory: URL, peerExchange: Bool) -> TorrentSession {
    var configuration = SessionConfiguration(downloadDirectory: directory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.pexEnabled = peerExchange
    configuration.transports = PeerTransportSettings(mode: .onlyUTP)
    return TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "\(name).sqlite"))
  }

  /// The session's uTP goes through `link` from now on, for IPv4.
  static func use(_ link: any UTPLink, in session: TorrentSession) async throws {
    let network = await session.network
    let manager = try #require(network.transports.manager)
    manager.use(link, for: .ipv4)
  }

  @Test func twoClosedNetworksMeetThroughAThirdAndTheFileArrives() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var creating = TorrentCreator.Options()
    creating.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: creating)
    let relayFolder = workspace.root.appending(path: "relay", directoryHint: .isDirectory)
    for folder in [workspace.leechDirectory, relayFolder] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    // B seeds and A wants the file. B says nothing by peer exchange, so that only A learns of the other and tries it: two
    // that tried each other at once would meet without anyone's help, through the doors their own attempts opened.
    let seed = Self.session(workspace, "b", directory: workspace.seedDirectory, peerExchange: false)
    let leech = Self.session(workspace, "a", directory: workspace.leechDirectory, peerExchange: true)
    let relay = Self.session(workspace, "relay", directory: relayFolder, peerExchange: true)
    defer { Task { await seed.shutdown() } }
    defer { Task { await leech.shutdown() } }
    defer { Task { await relay.shutdown() } }
    for session in [seed, leech, relay] { await session.start() }
    let b = PeerAddress(host: Self.hostB, port: await seed.listeningPort)
    let a = PeerAddress(host: Self.hostA, port: await leech.listeningPort)
    let r = PeerAddress(host: Self.hostRelay, port: await relay.listeningPort)
    // Each listens where peer exchange will say it does: the port of its extension handshake.
    let line = LiveLine()
    let routerA = ClosedRouter(line.end(a)), routerB = ClosedRouter(line.end(b))
    try await Self.use(routerA, in: leech)
    try await Self.use(routerB, in: seed)
    try await Self.use(line.end(r), in: relay)

    let id = try await seed.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seed, id: id)
    _ = try await relay.add(torrentFile: torrent)
    // The relay gets and gives only a trickle: it stays a leecher, so that it stays connected to B, and A can only finish
    // with what comes from B.
    await relay.setLimits(id, download: 2_048, upload: 2_048)
    _ = try await leech.add(torrentFile: torrent)
    // Both reach the relay, which is on the internet: their routers let its answers back in.
    await seed.addPeer(id, address: r)
    await leech.addPeer(id, address: r)

    // The relay passes B on by peer exchange about half a minute after it started; A's direct connection then waits nine
    // seconds for an answer that B's router never lets through. The rest takes moments.
    let deadline = ContinuousClock.now + .seconds(150)
    var fromB: Int64 = 0
    var transports: Set<PeerChannelKind> = []
    var isComplete = false
    while !isComplete, ContinuousClock.now < deadline {
      if let details = await leech.details(for: id) {
        for peer in details.peers where peer.address.host == Self.hostB {
          fromB = max(fromB, peer.downloaded)
          transports.insert(peer.transport)
        }
        isComplete = details.snapshot.isComplete && details.snapshot.activity == .seeding
      }
      if !isComplete { try await Task.sleep(for: .milliseconds(200)) }
    }
    #expect(isComplete, "A didn't finish: B's router dropped \(routerB.dropped) datagrams")

    // A's own attempt got no answer: B's router dropped it, as it drops everything from someone B never sent to.
    #expect(routerB.dropped > 0)
    // A asked, the relay introduced them, and the connection that came of it carried the file.
    let leechNetwork = await leech.network, relayNetwork = await relay.network, seedNetwork = await seed.network
    #expect(leechNetwork.holepunches.counts.asked >= 1)
    #expect(relayNetwork.holepunches.counts.introduced >= 1)
    #expect(leechNetwork.holepunches.counts.connected + seedNetwork.holepunches.counts.connected >= 1)
    #expect(transports == [.utp])
    let size = try Metainfo(data: torrent).info.totalSize
    #expect(fromB >= size / 2, "Only \(fromB) of \(size) bytes came from B")
    try LoopbackTransferTests.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))
    let details = try #require(await leech.details(for: id))
    #expect(details.hashFailures == 0)

    for session in [leech, seed, relay] { await session.shutdown() }
  }
}
