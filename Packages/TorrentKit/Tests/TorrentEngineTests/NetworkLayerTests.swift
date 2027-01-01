import Foundation
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The one network layer underneath: the sorter on the shared UDP socket, the factory and its policy, and the session's
/// listener and sockets, which follow the port while transfers go on.
@Suite("Network layer", .serialized, .timeLimit(.minutes(3)))
struct NetworkLayerTests {
  // MARK: Sorting datagrams

  @Test func tellsKindsApartByTheirFirstBytes() {
    var tracker = Data([0, 0, 0, 1])
    tracker.appendBE(UInt32(0xDEAD_BEEF))
    tracker.append(Data(count: 12))
    #expect(DatagramSorter.kind(of: tracker) == .tracker(action: 1, transaction: 0xDEAD_BEEF))
    var utp = Data([0x41, 0, 0x12, 0x34])
    utp.append(Data(count: 16))
    #expect(DatagramSorter.kind(of: utp) == .utp(type: 4, connectionID: 0x1234))
    var data = Data([0x01, 1, 0xAB, 0xCD])
    data.append(Data(count: 30))
    #expect(DatagramSorter.kind(of: data) == .utp(type: 0, connectionID: 0xABCD))
    #expect(DatagramSorter.kind(of: Data("d1:t2:aa1:y1:qe".utf8)) == .dht)
    // A slice counts from where it starts.
    #expect(DatagramSorter.kind(of: (Data([9, 9]) + tracker).dropFirst(2)) == .tracker(action: 1, transaction: 0xDEAD_BEEF))
  }

  @Test(arguments: [
    [], [0], [0, 0, 0, 1, 0, 0, 0], [0, 0, 0, 4, 0, 0, 0, 1], [0, 0, 1, 0, 0, 0, 0, 1],
    [0x41] + [UInt8](repeating: 0, count: 18), [0x42] + [UInt8](repeating: 0, count: 19), [0x51] + [UInt8](repeating: 0, count: 19),
    [0x11, 0, 0], Array("d".utf8), Array("d1:t2:aa".utf8), Array("e".utf8), [0xFF, 0xFE], Array("BT-SEARCH * HTTP/1.1".utf8),
  ] as [[UInt8]])
  func dropsDamagedDatagrams(_ bytes: [UInt8]) {
    #expect(DatagramSorter.kind(of: Data(bytes)) == .unknown)
  }

  @Test func onlyWhatSomeoneWaitsForGetsThrough() {
    let factory = NetworkFactory()
    let sorter = DatagramSorter(factory: factory)
    let tracker = PeerAddress(host: "192.0.2.1", port: 6969), peer = PeerAddress(host: "192.0.2.2", port: 51413)
    let got = Locked<[String]>([])
    let ended = Locked(false)
    let waits = sorter.expect(transaction: 7, from: tracker, deliver: { _ in got.withLock { $0.append("tracker") } }, end: { ended.withLock { $0 = true } })
    #expect(waits)
    let waitsTwice = sorter.expect(transaction: 7, from: tracker, deliver: { _ in }, end: {})
    #expect(!waitsTwice)
    #expect(sorter.registerUTP(connectionID: 0x1234, from: peer) { _ in got.withLock { $0.append("utp") } })
    #expect(!sorter.registerUTP(connectionID: 0x1234, from: peer) { _ in })

    func answer(_ transaction: UInt32) -> Data {
      var data = Data([0, 0, 0, 1])
      data.appendBE(transaction)
      return data + Data(count: 12)
    }
    func packet(_ type: UInt8, _ id: UInt16) -> Data {
      var data = Data([type << 4 | 1, 0])
      data.appendBE(id)
      return data + Data(count: 16)
    }
    let krpc = Data("d1:t2:aa1:y1:re".utf8)
    // Nobody waits for these: another transaction, the right one from someone else, another connection, no DHT yet.
    sorter.receive(answer(8), from: tracker)
    sorter.receive(answer(7), from: peer)
    sorter.receive(packet(0, 0x9999), from: peer)
    sorter.receive(packet(0, 0x1234), from: tracker)
    sorter.receive(krpc, from: peer)
    #expect(got.withLock { $0 }.isEmpty)

    sorter.receive(answer(7), from: tracker)
    sorter.receive(packet(2, 0x1234), from: peer)
    sorter.receiveDHT { _, _ in got.withLock { $0.append("dht") } }
    sorter.receive(krpc, from: peer)
    #expect(got.withLock { $0 } == ["tracker", "utp", "dht"])

    // A new uTP connection is taken by whoever accepts them, and shows that someone reached this device.
    sorter.receive(packet(4, 0x4321), from: peer)
    sorter.acceptUTP { _, _ in got.withLock { $0.append("syn") } }
    sorter.receive(packet(4, 0x4321), from: peer)
    #expect(got.withLock { $0 }.last == "syn")
    #expect(factory.recorder.signals.latest(.utp, family: .ipv4) != nil)

    let counts = factory.recorder.signals.datagrams
    #expect(counts.tracker == 1 && counts.utp == 2 && counts.dht == 1 && counts.unknown == 6)

    sorter.close()
    #expect(ended.withLock { $0 })
    sorter.receive(answer(7), from: tracker)
    sorter.receive(krpc, from: peer)
    #expect(got.withLock { $0 }.count == 4)
    let waitsWhenClosed = sorter.expect(transaction: 9, from: tracker, deliver: { _ in }, end: {})
    #expect(!waitsWhenClosed)
  }

  @Test func neverTakesRandomBytesForSomethingThatsWaitedFor() {
    let factory = NetworkFactory()
    let sorter = DatagramSorter(factory: factory)
    let delivered = Locked(0)
    let tracker = PeerAddress(host: "192.0.2.1", port: 1)
    for transaction in 0..<64 as Range<UInt32> {
      _ = sorter.expect(transaction: transaction, from: tracker, deliver: { _ in delivered.withLock { $0 += 1 } }, end: {})
    }
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<20_000 {
      let data = Data((0..<Int.random(in: 0...64, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) })
      sorter.receive(data, from: PeerAddress(host: "192.0.2.9", port: 9))
    }
    #expect(delivered.withLock { $0 } == 0)
    #expect(factory.recorder.signals.datagrams.unknown == 20_000)
  }

  @Test func refusedSendersAreDropped() {
    let factory = NetworkFactory(policy: SwitchPolicy { $0.direction == .incoming ? .refused("Blocked") : .direct })
    let sorter = DatagramSorter(factory: factory)
    let got = Locked(0)
    sorter.receiveDHT { _, _ in got.withLock { $0 += 1 } }
    sorter.receive(Data("d1:t2:aa1:y1:qe".utf8), from: PeerAddress(host: "192.0.2.3", port: 3))
    #expect(got.withLock { $0 } == 0)
    #expect(factory.recorder.signals.datagrams.refused == 1)
  }

  // MARK: The shared socket

  @Test func sharesOneSocketBetweenDHTTrackersAndUTP() async throws {
    let factory = NetworkFactory()
    let near = try UDPMultiplexer(port: 0, family: .ipv4, factory: factory)
    defer { near.close() }
    let far = try UDPMultiplexer(port: 0, family: .ipv4, factory: NetworkFactory())
    defer { far.close() }
    let nearAddress = PeerAddress(host: "127.0.0.1", port: near.port), farAddress = PeerAddress(host: "127.0.0.1", port: far.port)
    let (dht, dhtIn) = AsyncStream<Data>.makeStream()
    near.receiveDHT { data, _ in dhtIn.yield(data) }
    let (answers, answerIn) = AsyncStream<Data>.makeStream()
    let waits = near.expectTrackerAnswer(transaction: 7, from: farAddress, deliver: { answerIn.yield($0) }, end: { answerIn.finish() })
    #expect(waits)
    let (packets, packetIn) = AsyncStream<Data>.makeStream()
    #expect(near.registerUTP(connectionID: 0x1234, from: farAddress) { packetIn.yield($0) })

    var answer = Data([0, 0, 0, 0])
    answer.appendBE(UInt32(7))
    answer.appendBE(UInt64(42))
    var packet = Data([0x21, 0, 0x12, 0x34])
    packet.append(Data(count: 16))
    for data in [Data([0xFF, 0xFE]), answer, Data("d1:t2:aa1:y1:qe".utf8), packet] {
      #expect(far.send(data, to: nearAddress, traffic: .dht) == .sent)
    }
    #expect(await Self.firstElement(dht, within: .seconds(10)) == Data("d1:t2:aa1:y1:qe".utf8))
    #expect(await Self.firstElement(answers, within: .seconds(10)) == answer)
    #expect(await Self.firstElement(packets, within: .seconds(10)) == packet)

    // Too large for anyone: dropped before it's looked at.
    let plain = try UDPSocket(port: 0, queue: DispatchQueue(label: "plain")) { _, _ in }
    defer { plain.close() }
    plain.send(Data(repeating: 0x64, count: UDPMultiplexer.largestDatagram + 100), to: nearAddress)
    #expect(await Self.eventually { factory.recorder.signals.datagrams.oversized == 1 && factory.recorder.signals.datagrams.unknown == 1 })
    // Never more than it's meant for, nor to a kind of address it doesn't have.
    #expect(far.send(Data(count: UDPMultiplexer.largestDatagram + 1), to: nearAddress, traffic: .dht) == .dropped)
    #expect(far.send(Data([1]), to: PeerAddress(host: "::1", port: near.port), traffic: .dht) == .unreachable)

    // A tracker that waits hears at once when the socket closes.
    near.close()
    for await _ in answers {}
  }

  // MARK: The factory and its policy

  @Test func neverGoesAroundThePolicy() async throws {
    let address = PeerAddress(host: "127.0.0.1", port: 9)
    let refusing = NetworkFactory(policy: SwitchPolicy { $0.traffic == .peer ? .refused("No peers here") : .direct })
    await #expect(throws: NetworkRefusal.refused("No peers here")) { _ = try await refusing.peerChannel(to: address, isPrivate: nil) }
    await #expect(throws: NetworkRefusal.refused("No")) {
      _ = try await NetworkFactory(policy: SwitchPolicy { _ in .refused("No") }).resolve("example.org", port: 80, traffic: .tracker)
    }

    // Not ready: it waits, and goes once the policy says so, never before.
    let policy = SwitchPolicy { _ in .wait }
    let factory = NetworkFactory(policy: policy)
    await #expect(throws: NetworkRefusal.waiting) { _ = try await factory.peerChannel(to: address, isPrivate: nil, waitingAtMost: .milliseconds(200)) }
    let waiting = Task { try await factory.peerChannel(to: address, isPrivate: false, waitingAtMost: .seconds(60)) }
    defer { waiting.cancel() }
    try await Task.sleep(for: .milliseconds(200))
    policy.set { _ in .direct }
    let channel = try await waiting.value
    #expect(channel.kind == .tcp)
    channel.close()

    // Datagrams don't wait: they're dropped, as if lost, and whoever sent them tries again.
    policy.set { _ in .direct }
    let socket = try UDPMultiplexer(port: 0, family: .ipv4, factory: factory)
    defer { socket.close() }
    policy.set { $0.direction == .outgoing ? .wait : .direct }
    #expect(socket.send(Data([1]), to: address, traffic: .dht) == .dropped)
    policy.set { $0.direction == .outgoing ? .refused("Not now") : .direct }
    #expect(socket.send(Data([1]), to: address, traffic: .dht) == .refused("Not now"))
    #expect(factory.recorder.signals.datagrams.unsent == 2)
  }

  @Test func closesWhatMayNotStayWhenThePolicyChanges() async throws {
    let policy = SwitchPolicy { _ in .direct }
    let factory = NetworkFactory(policy: policy)
    let (accepted, acceptedIn) = AsyncStream<any PeerChannel>.makeStream()
    let listener = try #require(await factory.listen(port: 0, accept: { acceptedIn.yield($0) }, failed: {}))
    defer { listener.close() }
    let channel = try await factory.peerChannel(to: PeerAddress(host: "127.0.0.1", port: listener.port), isPrivate: nil)
    defer { channel.close() }
    try await channel.open(timeout: .seconds(10))
    let far = try #require(await Self.firstElement(accepted, within: .seconds(10)))
    defer { far.close() }
    try await far.open(timeout: .seconds(10))
    try await channel.send(Data("ok".utf8))
    #expect(try await far.receive(exactly: 2) == Data("ok".utf8))
    #expect(factory.recorder.signals.latest(.tcp, family: .ipv4, local: true) != nil)

    // Both ends were made a way that isn't allowed anymore.
    policy.set { _ in .refused("Not anymore") }
    await #expect(throws: (any Error).self) { _ = try await channel.receive(exactly: 1) }
    await #expect(throws: (any Error).self) { _ = try await far.receive(exactly: 1) }
  }

  @Test func refusesWhoMayNotConnect() async throws {
    let factory = NetworkFactory(policy: SwitchPolicy { $0.direction == .incoming ? .refused("Blocked") : .direct })
    let listener = try #require(await factory.listen(port: 0, accept: { _ in Issue.record("Someone blocked got in") }, failed: {}))
    defer { listener.close() }
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: listener.port))
    defer { channel.close() }
    try? await channel.open()
    await #expect(throws: (any Error).self) { _ = try await channel.receive(exactly: 1) }
  }

  @Test func listensOnlyWhereThePolicyLetsIt() async {
    let factory = NetworkFactory(policy: SwitchPolicy { $0.direction == .listening ? .wait : .direct })
    #expect(await factory.listen(port: 0, accept: { _ in }, failed: {}) == nil)
    #expect(throws: NetworkRefusal.waiting) { _ = try UDPMultiplexer(port: 0, family: .ipv4, factory: factory) }
  }

  @Test func encryptionWorksOverAnyKindOfConnection() async throws {
    let (a, b) = MemoryChannel.pair()
    let skey = Data(repeating: 7, count: 20)
    let handshake = Handshake.ours(infoHash: skey, peerID: Data.random(count: 20), supportsV2: false)
    async let started = MSE.initiate(channel: a, skey: skey, initialPayload: handshake.encoded(), allowPlaintext: false)
    let first = try await b.receive(exactly: 20)
    let wanted = Hashing.sha1(Data("req2".utf8) + skey)
    let (responder, found) = try await MSE.respond(channel: b, firstBytes: first, allowPlaintext: false) { $0 == wanted ? skey : nil }
    let initiator = try await started
    #expect(found == skey)
    #expect(initiator.isEncrypted && responder.isEncrypted)
    #expect(initiator.kind == .proxied)
    #expect(try await responder.read(exactly: Handshake.length) == handshake.encoded())
    try await responder.write(Data("hello".utf8))
    #expect(try await initiator.read(exactly: 5) == Data("hello".utf8))
    try await initiator.write(Data("there".utf8))
    #expect(try await responder.read(exactly: 5) == Data("there".utf8))
  }

  // MARK: Names and addresses

  @Test func numericHostsNeedNoLookup() async {
    let resolver = NameResolver()
    #expect(await resolver.resolve("127.0.0.1", port: 80) == [PeerAddress(host: "127.0.0.1", port: 80)])
    #expect(await resolver.resolve("0:0:0:0:0:0:0:1", port: 6881) == [PeerAddress(host: "::1", port: 6881)])
    #expect(await resolver.resolve("::ffff:192.0.2.1", port: 1) == [PeerAddress(host: "192.0.2.1", port: 1)])
    #expect(await resolver.resolve("127.0.0.1", port: 80, family: .ipv6).isEmpty)
    #expect(await resolver.resolve("", port: 80).isEmpty)
    #expect(await resolver.resolve(String(repeating: "a", count: 300), port: 80).isEmpty)
  }

  @Test func readsThisDevicesAddresses() {
    #expect(!LocalAddresses.all().contains { PeerAddress(host: $0.host, port: 1).isLoopback })
    for family in AddressFamily.allCases {
      guard let host = LocalAddresses.outgoing(family) else { continue }
      #expect(PeerAddress(host: host, port: 1).family == family)
    }
  }

  // MARK: The session

  @Test func onePortServesTCPAndUDP() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let (session, _, hash) = try await Self.seed(workspace, dht: true)
    defer { Task { await session.shutdown() } }
    let port = await session.listeningPort
    let network = await session.network
    #expect(network.multiplexer(.ipv4)?.port == port)
    #expect(try await Self.pingDHT(at: port))
    #expect(try await Self.handshake(at: port, hash) == hash)
    let signals = network.factory.recorder.signals
    #expect(signals.latest(.dht, family: .ipv4, local: true) != nil)
    #expect(signals.latest(.tcp, family: .ipv4, local: true) != nil)
    #expect(signals.latest(.tcp) == nil, "nobody from outside")
    await session.shutdown()
  }

  @Test func changingThePortTakesEffectAtOnce() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let (session, id, hash) = try await Self.seed(workspace, dht: true)
    defer { Task { await session.shutdown() } }
    let network = await session.network
    let controller = try #require(await session.controllers[id])
    let environment = await controller.environment
    let node = try #require(network.dht)
    let old = await session.listeningPort
    var configuration = await session.configuration
    configuration.listenPort = Self.port(other: old)
    await session.updateConfiguration(configuration)
    let new = await session.listeningPort
    #expect(new != old)
    #expect(network.multiplexer(.ipv4)?.port == new)
    // What the apps are told, too.
    #expect(await session.updates().first { $0.statistics.listenPort == new } != nil)

    // The same DHT, with what it knew, now on the new port. Transfers find it there.
    #expect(environment.dht === node)
    #expect(try await Self.pingDHT(at: new))
    #expect(try await Self.handshake(at: new, hash) == hash)
    #expect(try await Self.pingDHT(at: old, within: .seconds(1)) == false)
    await #expect(throws: (any Error).self) { try await TCPChannel(to: PeerAddress(host: "127.0.0.1", port: old)).open() }

    // Turned off and on again, transfers use the new one: none of them keeps one of its own.
    configuration.dhtEnabled = false
    await session.updateConfiguration(configuration)
    #expect(environment.dht == nil)
    configuration.dhtEnabled = true
    await session.updateConfiguration(configuration)
    let again = try #require(environment.dht)
    #expect(again !== node)
    #expect(try await Self.pingDHT(at: new))
    await session.shutdown()
  }

  @Test func transfersGoOnAfterThePortChanged() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    let seeder = workspace.session("seed", directory: workspace.seedDirectory, encryption: .prefer)
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    await seeder.start()
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    let before = await seeder.listeningPort
    var configuration = await seeder.configuration
    configuration.listenPort = Self.port(other: before)
    await seeder.updateConfiguration(configuration)
    let after = await seeder.listeningPort
    #expect(after != before)
    _ = try await leecher.add(torrentFile: torrent)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: after))
    try await LoopbackTransferTests.waitForCompletion(leecher, id: id)
    try LoopbackTransferTests.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))
    await seeder.shutdown()
    await leecher.shutdown()
  }

  @Test func udpTrackersHearTheListeningPort() async throws {
    let tracker = try FakeTracker()
    defer { tracker.close() }
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    let session = await Self.makeSession(workspace, "seed", dht: false)
    defer { Task { await session.shutdown() } }
    await session.start()
    let id = try await session.add(torrentFile: torrent)
    // Added by hand: trackers on this device aren't taken from torrent files, which strangers make.
    await session.addTracker(id, url: "udp://127.0.0.1:\(tracker.port)/announce")
    let first = await session.listeningPort
    // It comes from the listening port, and says it.
    #expect(await tracker.heard(FakeTracker.Announcement(source: first, port: first), within: .seconds(30)))
    var configuration = await session.configuration
    configuration.listenPort = Self.port(other: first)
    await session.updateConfiguration(configuration)
    let second = await session.listeningPort
    #expect(second != first)
    #expect(await tracker.heard(FakeTracker.Announcement(source: second, port: second), within: .seconds(30)))
    await session.shutdown()
  }

  // MARK: Helpers

  /// A session whose DHT knows nobody to start from, so that nothing goes to the internet.
  private static func makeSession(_ workspace: LoopbackTransferTests.Workspace, _ name: String, dht: Bool) async -> TorrentSession {
    var configuration = SessionConfiguration(downloadDirectory: workspace.seedDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = dht
    configuration.lpdEnabled = false
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "\(name).sqlite"))
    let network = await session.network
    network.dhtRouters.withLock { $0 = [] }
    return session
  }

  /// A session that seeds the workspace's content.
  private static func seed(_ workspace: LoopbackTransferTests.Workspace, dht: Bool) async throws -> (TorrentSession, TorrentID, Data) {
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    let session = await makeSession(workspace, "seed", dht: dht)
    await session.start()
    do {
      let id = try await session.add(torrentFile: torrent)
      try await LoopbackTransferTests.waitForCompletion(session, id: id)
      return (session, id, try Metainfo(data: torrent).info.infoHashes.wire)
    } catch {
      await session.shutdown()
      throw error
    }
  }

  private static func port(other than: UInt16) -> UInt16 {
    while true {
      let port = UInt16.random(in: 40000...60000)
      if port != than { return port }
    }
  }

  /// Asks the DHT on `port` whether it's there.
  private static func pingDHT(at port: UInt16, within limit: Duration = .seconds(10)) async throws -> Bool {
    let answers = Locked<[Data]>([])
    let socket = try UDPSocket(port: 0, queue: DispatchQueue(label: "ping")) { data, _ in answers.withLock { $0.append(data) } }
    defer { socket.close() }
    let transaction = Data.random(count: 2)
    let ping: BencodeValue = ["t": .bytes(transaction), "y": "q", "q": "ping", "a": .dictionary([Data("id".utf8): .bytes(Data.random(count: 20))])]
    // A datagram can be lost, even here.
    for _ in 0..<3 {
      socket.send(Bencode.encode(ping), to: PeerAddress(host: "127.0.0.1", port: port))
      if await eventually(within: limit / 3, { !answers.withLock { $0 }.isEmpty }) { break }
    }
    guard let answer = answers.withLock({ $0.first }) else { return false }
    let message = try Bencode.decode(answer, limits: .message)
    return message["t"]?.data == transaction && message["y"]?.string == "r"
  }

  /// Says hello to the session on `port` like a peer, and returns the info hash it answers with.
  private static func handshake(at port: UInt16, _ hash: Data) async throws -> Data {
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: port))
    defer { channel.close() }
    try await channel.open()
    try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: true).encoded())
    return try Handshake.decode(try await channel.receive(exactly: Handshake.length)).infoHash
  }

  private static func firstElement<T: Sendable>(_ stream: AsyncStream<T>, within limit: Duration) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask { await stream.first { _ in true } }
      group.addTask {
        try? await Task.sleep(for: limit)
        return nil
      }
      let found = await group.next() ?? nil
      group.cancelAll()
      return found
    }
  }

  private static func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
  }
}

/// A policy the test changes as it goes.
private final class SwitchPolicy: NetworkPolicy {
  private let answer: Mutex<@Sendable (NetworkRequest) -> NetworkDecision>
  private let changed = Mutex<(@Sendable () -> Void)?>(nil)

  init(_ answer: @escaping @Sendable (NetworkRequest) -> NetworkDecision) { self.answer = Mutex(answer) }

  func decide(_ request: NetworkRequest) -> NetworkDecision { answer.withLock { $0 }(request) }
  func watch(_ changed: @escaping @Sendable () -> Void) { self.changed.withLock { $0 = changed } }

  func set(_ new: @escaping @Sendable (NetworkRequest) -> NetworkDecision) {
    answer.withLock { $0 = new }
    changed.withLock { $0 }?()
  }
}

/// A UDP tracker on this device that answers everyone, and remembers from which port each announcement came and which
/// port it said.
private final class FakeTracker: Sendable {
  struct Announcement: Sendable, Equatable {
    var source: UInt16
    var port: UInt16
  }

  let port: UInt16
  private let socket: UDPSocket
  private let announcements: Locked<[Announcement]>
  private let replies: Locked<UDPSocket?>

  init() throws {
    let announcements = Locked<[Announcement]>([]), replies = Locked<UDPSocket?>(nil)
    let socket = try UDPSocket(port: 0, queue: DispatchQueue(label: "tracker")) { data, from in
      var reply = Data()
      if data.count == 16 {
        reply.appendBE(UInt32(0))
        reply.append(data.dropFirst(12))
        reply.appendBE(UInt64(42))
      } else if data.count >= 98 {
        announcements.withLock { $0.append(Announcement(source: from.port, port: data.uint16BE(at: 96))) }
        reply.appendBE(UInt32(1))
        reply.append(data.dropFirst(12).prefix(4))
        for value: UInt32 in [1800, 0, 1] { reply.appendBE(value) }
      } else {
        return
      }
      replies.withLock { $0 }?.send(reply, to: from)
    }
    replies.withLock { $0 = socket }
    self.socket = socket
    self.announcements = announcements
    self.replies = replies
    port = socket.localPort
  }

  func heard(_ wanted: Announcement, within limit: Duration) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if announcements.withLock({ $0.contains(wanted) }) { return true }
      try? await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  func close() {
    replies.withLock { $0 = nil }
    socket.close()
  }
}

/// Two ends of a connection that goes through memory, to show that what's above a channel doesn't care what carries it.
private final class MemoryChannel: PeerChannel {
  private let incoming: Pipe
  private let outgoing: Pipe

  private init(incoming: Pipe, outgoing: Pipe) {
    self.incoming = incoming
    self.outgoing = outgoing
  }

  static func pair() -> (MemoryChannel, MemoryChannel) {
    let there = Pipe(), back = Pipe()
    return (MemoryChannel(incoming: back, outgoing: there), MemoryChannel(incoming: there, outgoing: back))
  }

  var kind: PeerChannelKind { .proxied }
  var remoteAddress: PeerAddress? { PeerAddress(host: "192.0.2.7", port: 7) }
  var localAddress: PeerAddress? { nil }
  func open(timeout: Duration) async throws {}
  func receive(exactly count: Int) async throws -> Data { try await incoming.take(count, exactly: true) }
  func receive(upTo maximum: Int) async throws -> Data { try await incoming.take(maximum, exactly: false) }
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    completion(outgoing.put(data) ? nil : ChannelError.closed)
  }

  func close() {
    incoming.close()
    outgoing.close()
  }

  /// Bytes in one direction, for one reader at a time.
  final class Pipe: Sendable {
    private struct Reader {
      var count: Int
      var exactly: Bool
      var continuation: CheckedContinuation<Data, any Error>
    }

    private struct State {
      var buffer = Data()
      var reader: Reader?
      var isClosed = false
    }

    private let state = Mutex(State())

    private static func available(_ state: inout State, _ count: Int, exactly: Bool) -> Data? {
      guard exactly ? state.buffer.count >= count : !state.buffer.isEmpty else { return nil }
      let taken = Data(state.buffer.prefix(count))
      state.buffer = Data(state.buffer.dropFirst(taken.count))
      return taken
    }

    func take(_ count: Int, exactly: Bool) async throws -> Data {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        let now = state.withLock { state -> Result<Data, any Error>? in
          if let data = Self.available(&state, count, exactly: exactly) { return .success(data) }
          if state.isClosed { return .failure(ChannelError.closed) }
          state.reader = Reader(count: count, exactly: exactly, continuation: continuation)
          return nil
        }
        if let now { continuation.resume(with: now) }
      }
    }

    func put(_ data: Data) -> Bool {
      let (isOpen, ready) = state.withLock { state -> (Bool, (CheckedContinuation<Data, any Error>, Data)?) in
        guard !state.isClosed else { return (false, nil) }
        state.buffer.append(data)
        guard let reader = state.reader, let taken = Self.available(&state, reader.count, exactly: reader.exactly) else { return (true, nil) }
        state.reader = nil
        return (true, (reader.continuation, taken))
      }
      if let ready { ready.0.resume(returning: ready.1) }
      return isOpen
    }

    func close() {
      let reader = state.withLock { state -> Reader? in
        state.isClosed = true
        defer { state.reader = nil }
        return state.reader
      }
      reader?.continuation.resume(throwing: ChannelError.closed)
    }
  }
}
