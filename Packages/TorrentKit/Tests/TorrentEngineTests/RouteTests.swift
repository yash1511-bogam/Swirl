import Foundation
import Network
import NetworkRoute
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The engine follows the route: a route that's required and not there lets nothing out, a change closes what went
/// the old way at once, peers and datagrams go through a SOCKS5 proxy with names looked up there, and less to recognize tells
/// nothing about the app. Nothing here leaves this device: addresses are for documentation, the proxy runs here.
@Suite("Route", .serialized, .timeLimit(.minutes(3)))
struct RouteTests {
  static let stranger = PeerAddress(host: "192.0.2.7", port: 6881)

  // MARK: Asking the router

  @Test func asksTheRouterAboutEveryKindOfTraffic() {
    func kind(_ traffic: NetworkRequest.Traffic, _ direction: NetworkRequest.Direction, _ transport: NetworkRequest.Transport) -> String {
      let request = NetworkRequest(traffic: traffic, direction: direction, transport: transport, target: .port(0, nil), isPrivate: nil)
      let (found, way) = RoutedNetworkPolicy.kind(of: request)
      return "\(found.rawValue) \(way.rawValue)"
    }
    #expect(kind(.peer, .outgoing, .tcp) == "outgoingPeers tcp")
    #expect(kind(.peer, .outgoing, .udp) == "outgoingPeers udp")
    #expect(kind(.peer, .incoming, .tcp) == "incomingPeers tcp")
    #expect(kind(.peer, .listening, .tcp) == "incomingPeers tcp")
    #expect(kind(.dht, .listening, .udp) == "dht udp")
    #expect(kind(.dht, .incoming, .udp) == "dht udp")
    #expect(kind(.tracker, .outgoing, .udp) == "trackers udp")
    #expect(kind(.localDiscovery, .listening, .udp) == "localDiscovery udp")
    #expect(kind(.portMapping, .outgoing, .udp) == "portMapping udp")
  }

  @Test func aRequiredRouteThatIsDownLetsNothingOut() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    // The system said which networks there are, and none of them is a VPN.
    router.updateInterfaces([])
    let policy = RecordingPolicy(RoutedNetworkPolicy(router: router))
    let factory = NetworkFactory(policy: policy)

    await #expect(throws: NetworkRefusal.waiting) {
      _ = try await factory.peerChannel(to: Self.stranger, isPrivate: nil, waitingAtMost: .milliseconds(300))
    }
    #expect(await factory.listen(port: 0, accept: { _ in Issue.record("Someone got in") }, failed: {}) == nil)
    #expect(throws: NetworkRefusal.waiting) { _ = try factory.multiplexer(port: 0, family: .ipv4, traffic: .dht) }
    #expect(throws: (any Error).self) { _ = try LocalPeerDiscovery(factory: factory) { _, _ in } }
    #expect(!factory.isListeningAllowed)
    if case .allowed = factory.portMappingPermission() { Issue.record("Port forwarding would show the real address") }

    // A name waits too, and is never looked up meanwhile.
    let lookup = Task { try await factory.resolve("router.example", port: 6881, traffic: .dht) }
    try await Task.sleep(for: .milliseconds(300))
    lookup.cancel()
    await #expect(throws: (any Error).self) { _ = try await lookup.value }
    #expect(policy.lookUps.withLock { $0 }.isEmpty)
    #expect(!policy.routes.withLock { $0 }.contains(.direct))
  }

  @Test func datagramsAreDroppedWhileTheRouteWaits() throws {
    let router = NetworkRouter(rules: RouteRules(), watchesNetworks: false)
    let factory = NetworkFactory(policy: RoutedNetworkPolicy(router: router))
    let socket = try factory.multiplexer(port: 0, family: .ipv4, traffic: .dht)
    defer { socket.close() }
    router.configure(RouteRules(everything: .vpn))
    router.updateInterfaces([])
    #expect(socket.send(Data("d1:t2:aa1:y1:qe".utf8), to: Self.stranger, traffic: .dht) == .dropped)
    router.configure(RouteRules(everything: .off))
    #expect(socket.send(Data("d1:t2:aa1:y1:qe".utf8), to: Self.stranger, traffic: .dht) == .refused(RouteOff.chosen.description))
    #expect(factory.recorder.signals.datagrams.sent == 0)
  }

  @Test func aChangedRouteClosesWhatWentTheOldWayWithinASecond() async throws {
    let router = NetworkRouter(rules: RouteRules(), watchesNetworks: false)
    let factory = NetworkFactory(policy: RoutedNetworkPolicy(router: router))
    let far = NoteChannel(remote: Self.stranger), near = NoteChannel(remote: PeerAddress(host: "127.0.0.1", port: 6881))
    for channel in [far, near] {
      let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(channel.remoteAddress!), isPrivate: nil)
      factory.adopt(channel, request: request, route: .direct)
    }
    // The VPN is required now, and isn't there.
    router.configure(RouteRules(everything: .vpn))
    router.updateInterfaces([])
    #expect(await Self.eventually(within: .seconds(1)) { far.isClosed })
    // What never leaves this device stays.
    #expect(!near.isClosed)

    // Whoever waits goes on by itself once the way is there again.
    let waiting = Task { try await factory.peerChannel(to: Self.stranger, isPrivate: nil, waitingAtMost: .seconds(60)) }
    try await Task.sleep(for: .milliseconds(200))
    router.configure(RouteRules())
    let channel = try await waiting.value
    #expect(channel.kind == .tcp)
    channel.close()
  }

  @Test func policiesTakeTurns() {
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: 1080)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    let blocked = PeerAddress(host: "192.0.2.66", port: 1)
    let blocklist = AnswerPolicy { request in request.target == .address(blocked) ? .refused("Blocked") : .direct }
    let both = NetworkPolicies([blocklist, RoutedNetworkPolicy(router: router)])
    func request(_ address: PeerAddress) -> NetworkRequest {
      NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: nil)
    }
    #expect(both.decide(request(blocked)).route == .refused)
    #expect(both.decide(request(Self.stranger)).route == .proxied(ProxyRoute(server: server, binding: nil).identity))
    #expect(NetworkPolicies([blocklist, AnswerPolicy { _ in .wait }]).decide(request(Self.stranger)).route == .waiting)
    #expect(NetworkPolicies([blocklist]).decide(request(Self.stranger)).route == .direct)
  }

  // MARK: Through a proxy

  @Test func peersGoThroughSOCKS5() async throws {
    let proxy = try await EchoSOCKS.start(udp: false)
    defer { proxy.stop() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    let policy = RecordingPolicy(RoutedNetworkPolicy(router: router))
    let factory = NetworkFactory(policy: policy)

    let channel = try await factory.peerChannel(to: Self.stranger, isPrivate: nil)
    #expect(channel.kind == .proxied)
    try await channel.open(timeout: .seconds(10))
    try await channel.send(Data("hello".utf8))
    #expect(try await channel.receive(exactly: 5) == Data("hello".utf8))
    #expect(channel.remoteAddress == Self.stranger)
    #expect(channel.localAddress == nil)
    #expect(proxy.connects.withLock { $0 } == ["192.0.2.7:6881"])

    // Nobody can connect through it: nothing listens, and port forwarding opens nothing.
    #expect(!factory.isListeningAllowed)
    #expect(await factory.listen(port: 0, accept: { _ in }, failed: {}) == nil)
    if case .allowed = factory.portMappingPermission() { Issue.record("A port would be opened through a proxy") }
    // Names are the proxy's to look up.
    await #expect(throws: NetworkRefusal.namesAtProxy) { _ = try await factory.resolve("tracker.example", port: 6969, traffic: .tracker) }
    #expect(policy.lookUps.withLock { $0 }.isEmpty)

    // Another way from now on: what went through the proxy closes.
    router.configure(RouteRules(everything: .off))
    await #expect(throws: (any Error).self) { _ = try await channel.receive(exactly: 1) }
  }

  @Test func datagramsGoThroughTheProxysRelay() async throws {
    let proxy = try await EchoSOCKS.start(udp: true)
    defer { proxy.stop() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    let factory = NetworkFactory(policy: RoutedNetworkPolicy(router: router))
    #expect(throws: NetworkRefusal.unsupported) { _ = try factory.multiplexer(port: 0, family: .ipv4, traffic: .dht) }

    let link = try await factory.openMultiplexer(port: 0, family: .ipv4, traffic: .dht)
    defer { link.close() }
    #expect(link.isThroughProxy && link.port == 0)
    let (messages, input) = AsyncStream<(Data, PeerAddress)>.makeStream()
    link.receiveDHT { data, from in input.yield((data, from)) }
    let ping = Data("d1:t2:aa1:y1:qe".utf8)
    #expect(link.send(ping, to: Self.stranger, traffic: .dht) == .sent)
    let echoed = await Self.first(messages, within: .seconds(10))
    #expect(echoed?.0 == ping)
    #expect(echoed?.1 == Self.stranger)

    // A name goes as it is, and the proxy looks it up.
    #expect(link.send(ping, to: PeerAddress(host: "router.example", port: 6881), traffic: .dht) == .sent)
    #expect(await Self.eventually { proxy.datagrams.withLock { $0 }.contains("router.example:6881") })
    // Answers for a tracker asked by name come from where the proxy found it.
    let (answers, answerIn) = AsyncStream<PeerAddress>.makeStream()
    let waits = link.expectTrackerAnswer(transaction: 9, from: PeerAddress(host: "tracker.example", port: 6969), answered: { _, from in answerIn.yield(from) }, end: {})
    #expect(waits)
    var connect = Data([0, 0, 0, 0])
    connect.appendBE(UInt32(9))
    connect.appendBE(UInt64(1))
    #expect(link.send(connect, to: Self.stranger, traffic: .tracker) == .sent)
    #expect(await Self.first(answers, within: .seconds(10)) == Self.stranger)
  }

  @Test func aProxyThatRefusesUDPTurnsOffWhatNeedsItAndSaysWhy() async throws {
    let proxy = try await EchoSOCKS.start(udp: false)
    defer { proxy.stop() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    let factory = NetworkFactory(policy: RoutedNetworkPolicy(router: router))
    await #expect(throws: (any Error).self) { _ = try await factory.openMultiplexer(port: 0, family: .ipv4, traffic: .dht) }
    #expect(router.udpSupport(of: server) == .refused)
    let request = NetworkRequest(traffic: .dht, direction: .outgoing, transport: .udp, target: .address(Self.stranger), isPrivate: nil)
    guard case .refused(let why) = factory.decide(request) else {
      Issue.record("DHT went around the proxy")
      return
    }
    #expect(why == RouteOff.proxyRefusedUDP.description)
    // Connections to peers still go through it.
    let peers = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(Self.stranger), isPrivate: nil)
    #expect(factory.decide(peers).route == .proxied(ProxyRoute(server: server, binding: nil).identity))
  }

  @Test func aSessionThroughAProxyListensNowhere() async throws {
    let proxy = try await EchoSOCKS.start(udp: true)
    defer { proxy.stop() }
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    var configuration = SessionConfiguration(downloadDirectory: workspace.seedDirectory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.lpdEnabled = false
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "proxied.sqlite"))
    let network = await session.network
    network.dhtRouters.withLock { $0 = [] }
    session.useRouter(router)
    await session.start()
    #expect(!session.isListeningAllowed)
    #expect(network.listener == nil)
    #expect(await Self.eventually { network.multiplexer(.ipv4)?.isThroughProxy == true && network.dht != nil })
    var update: SessionUpdate?
    for await next in await session.updates() where !next.statistics.route.acceptsIncoming {
      update = next
      break
    }
    #expect(update?.statistics.isListening == false)
    await session.shutdown()
  }

  // MARK: Less to recognize

  @Test func lessToRecognizeTellsNothingAboutTheApp() throws {
    let hidden = ExtensionHandshake.ours(metadataSize: 100, listenPort: nil, pexEnabled: true, uploadOnly: false, client: nil).encoded()
    let fields = try Bencode.decode(hidden, limits: .message)
    for key in ["v", "p", "yourip", "ipv4", "ipv6"] { #expect(fields[key] == nil, "\(key) tells something") }
    #expect(fields["m"] != nil)
    let usual = try ExtensionHandshake(payload: ExtensionHandshake.ours(metadataSize: 100, listenPort: 51413, pexEnabled: true, uploadOnly: false).encoded())
    #expect(usual.client == PeerIdentity.clientVersion && usual.listenPort == 51413)

    // An ID for each torrent, the same while the app runs, with no app's name or version in it.
    let one = PeerIdentity.neutral(for: Data(repeating: 1, count: 20)), other = PeerIdentity.neutral(for: Data(repeating: 2, count: 20))
    #expect(one.count == 20 && one != other && one == PeerIdentity.neutral(for: Data(repeating: 1, count: 20)))
    #expect(!one.starts(with: Data("-ST".utf8)) && !PeerIdentity.clientName(for: one).hasPrefix("Swirl"))
    #expect(PeerIdentity.generate().starts(with: Data("-ST".utf8)))

    // Settings from before there was a choice read as off.
    #expect(try JSONDecoder().decode(PrivacySettings.self, from: Data("{}".utf8)) == PrivacySettings())
    #expect(!SessionConfiguration(downloadDirectory: URL(filePath: "/tmp")).privacy.lessToRecognize)
  }

  // MARK: Helpers

  private static func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
  }

  private static func first<T: Sendable>(_ stream: AsyncStream<T>, within limit: Duration) async -> T? {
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
}

/// A policy that notes every answer of another one, and every name it's asked to look up.
private final class RecordingPolicy: NetworkPolicy {
  let inner: any NetworkPolicy
  let routes = Locked<[NetworkDecision.Route]>([])
  let lookUps = Locked<[String]>([])

  init(_ inner: any NetworkPolicy) { self.inner = inner }

  func decide(_ request: NetworkRequest) -> NetworkDecision {
    let decision = inner.decide(request)
    routes.withLock { $0.append(decision.route) }
    return decision
  }

  func watch(_ changed: @escaping @Sendable () -> Void) { inner.watch(changed) }
  func systemInterface(for interface: NetworkInterface) -> NWInterface? { inner.systemInterface(for: interface) }

  func lookUp(_ name: String, for request: NetworkRequest, timeout: Duration) async throws -> [PeerAddress] {
    lookUps.withLock { $0.append(name) }
    return try await inner.lookUp(name, for: request, timeout: timeout)
  }
}

/// A policy that answers as it's told.
private struct AnswerPolicy: NetworkPolicy {
  let answer: @Sendable (NetworkRequest) -> NetworkDecision
  init(_ answer: @escaping @Sendable (NetworkRequest) -> NetworkDecision) { self.answer = answer }
  func decide(_ request: NetworkRequest) -> NetworkDecision { answer(request) }
}

/// A connection that only notes whether it was closed.
private final class NoteChannel: PeerChannel {
  let remoteAddress: PeerAddress?
  private let closed = Locked(false)

  init(remote: PeerAddress) { remoteAddress = remote }

  var isClosed: Bool { closed.withLock { $0 } }
  var kind: PeerChannelKind { .tcp }
  var localAddress: PeerAddress? { nil }
  func open(timeout: Duration) async throws {}
  func receive(exactly count: Int) async throws -> Data { throw ChannelError.closed }
  func receive(upTo maximum: Int) async throws -> Data { throw ChannelError.closed }
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { completion(ChannelError.closed) }
  func close() { closed.withLock { $0 = true } }
}

/// A SOCKS5 proxy on this device, without a login (RFC 1928). After CONNECT it sends back what comes. For UDP ASSOCIATE it has
/// a relay that sends every datagram back to whoever sent it, as if it came from where it was sent to. It notes where it was
/// asked to go, so that a test sees that names arrive as names.
private final class EchoSOCKS: Sendable {
  let port: UInt16
  /// Where it was asked to connect, and where datagrams were to go, as "host:port".
  let connects: Locked<[String]>
  let datagrams: Locked<[String]>
  private let listener: PeerListener
  private let relay: UDPSocket?
  /// Its listener only lets connections in while the factory that made it is there.
  private let factory: NetworkFactory

  private init(port: UInt16, listener: PeerListener, relay: UDPSocket?, connects: Locked<[String]>, datagrams: Locked<[String]>, factory: NetworkFactory) {
    self.port = port
    self.listener = listener
    self.relay = relay
    self.connects = connects
    self.datagrams = datagrams
    self.factory = factory
  }

  /// - Parameter udp: Whether it carries UDP. Without, it refuses UDP ASSOCIATE.
  static func start(udp: Bool) async throws -> EchoSOCKS {
    let connects = Locked<[String]>([]), datagrams = Locked<[String]>([])
    let relaySocket = Locked<UDPSocket?>(nil)
    var relay: UDPSocket?
    if udp {
      let made = try UDPSocket(port: 0, queue: DispatchQueue(label: "socks.relay")) { data, from in
        guard let (target, _) = Self.address([UInt8](data), at: 3) else { return }
        datagrams.withLock { $0.append(target) }
        // The header said where to: sent back as it is, it says where from.
        relaySocket.withLock { $0 }?.send(data, to: from)
      }
      relaySocket.withLock { $0 = made }
      relay = made
    }
    let relayPort = relay?.localPort
    let factory = NetworkFactory()
    let opened = await factory.listen(
      port: 0, accept: { channel in Task { await Self.serve(channel, relayPort: relayPort, connects: connects) } }, failed: {})
    guard let listener = opened else {
      relay?.close()
      throw ChannelError.refused("no listener")
    }
    return EchoSOCKS(port: listener.port, listener: listener, relay: relay, connects: connects, datagrams: datagrams, factory: factory)
  }

  func stop() {
    listener.close()
    relay?.close()
  }

  /// ATYP, the address and the port at `offset`, as "host:port", and how many bytes that took.
  static func address(_ bytes: [UInt8], at offset: Int) -> (String, Int)? {
    guard bytes.count > offset else { return nil }
    var index = offset + 1
    let host: String
    switch bytes[offset] {
    case 1:
      guard bytes.count >= index + 6 else { return nil }
      host = bytes[index..<index + 4].map(String.init).joined(separator: ".")
      index += 4
    case 3:
      guard bytes.count > index else { return nil }
      let length = Int(bytes[index])
      guard bytes.count >= index + 1 + length + 2 else { return nil }
      host = String(decoding: bytes[(index + 1)..<(index + 1 + length)], as: UTF8.self)
      index += 1 + length
    default:
      return nil
    }
    let port = Int(bytes[index]) << 8 | Int(bytes[index + 1])
    return ("\(host):\(port)", index + 2 - offset)
  }

  private static func serve(_ channel: any PeerChannel, relayPort: UInt16?, connects: Locked<[String]>) async {
    defer { channel.close() }
    do {
      try await channel.open(timeout: .seconds(5))
      let hello = [UInt8](try await channel.receive(exactly: 2))
      _ = try await channel.receive(exactly: Int(hello[1]))
      try await channel.send(Data([5, 0]))
      var request = [UInt8](try await channel.receive(exactly: 4))
      switch request[3] {
      case 1: request += [UInt8](try await channel.receive(exactly: 6))
      case 3:
        let length = [UInt8](try await channel.receive(exactly: 1))
        request += length + [UInt8](try await channel.receive(exactly: Int(length[0]) + 2))
      default: return
      }
      guard let (target, _) = address(request, at: 3) else { return }
      connects.withLock { $0.append(target) }
      if request[1] == 3 {
        guard let relayPort else { return try await channel.send(Data([5, 7, 0, 1, 0, 0, 0, 0, 0, 0])) }
        try await channel.send(Data([5, 0, 0, 1, 127, 0, 0, 1, UInt8(relayPort >> 8), UInt8(relayPort & 0xFF)]))
        // The association lasts as long as this connection.
        while true { _ = try await channel.receive(exactly: 1) }
      }
      try await channel.send(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]))
      while true {
        let data = try await channel.receive(upTo: 65_536)
        if !data.isEmpty { try await channel.send(data) }
      }
    } catch {}
  }
}
