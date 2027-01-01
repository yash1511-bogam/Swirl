#if canImport(Security)
import Foundation
import Network
import NetworkRoute
import Synchronization
import Testing
@testable import RemoteKit

/// Remote control goes the way the route says for it: while that isn't there it waits and goes no other way, it's bound to
/// the route's interface or goes through the relay, and what it opened ends as soon as the way changes. Whatever has to
/// happen does so because of a change, never because of time passing, so a busy Mac doesn't change the outcome.
@Suite("Remote control's way", .timeLimit(.minutes(1)))
struct RemoteRouteTests {
  static let wifi = DeviceInterface(name: "en0", index: 4, medium: .wifi, addresses: [NumericAddress("192.168.1.20")!], isDefault: true)
  static let tunnel = DeviceInterface(name: "utun4", index: 20, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("10.8.0.2")!])
  static let server = RemoteEndpoint.address(RemoteAddress(host: "192.0.2.10", port: 7443)!)
  static let nearby = RemoteEndpoint.service(name: "Mac mini", domain: "local.")
  static let proxy = ProxyServer(kind: .socks5, host: "proxy.example", port: 1080)

  @Test func waitsForTheVPNAndIsBoundToIt() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    router.updateInterfaces([Self.wifi])
    // Without the VPN nothing goes, not even straight there, and it says why.
    await #expect(throws: RemoteError.unreachable(RouteWait.noVPN.description)) {
      try await RemoteRoute.connecting(to: Self.server, router: router, relay: relay, waitingAtMost: .zero)
    }
    await #expect(throws: RouteError.notReady(.noVPN)) { try await RemoteRoute.listening(router: router) }
    #expect(await RemoteRoute.browsing(router: router).hold == .waiting(.noVPN))
    let waiting = Task { try await RemoteRoute.connecting(to: Self.server, router: router, relay: relay, waitingAtMost: nil) }
    router.updateInterfaces([Self.wifi, Self.tunnel])
    let way = try await waiting.value
    #expect(way.route.binding?.name == "utun4")
    #expect(way.relay == nil)
    // Bound at the socket or not at all: an interface that only the system's monitor could hand over never connects.
    #expect(throws: RemoteError.unreachable(RouteError.cantBind("utun4").localizedDescription)) { try RemoteRoute.apply(way, to: .tcp) }
    #expect(try await RemoteRoute.listening(router: router).binding?.name == "utun4")
  }

  @Test func offIsSaidAtOnce() async {
    let router = NetworkRouter(rules: RouteRules(kinds: [.remoteControl: .off]), watchesNetworks: false)
    await #expect(throws: RemoteError.unreachable(RouteOff.chosen.description)) {
      try await RemoteRoute.connecting(to: Self.server, router: router, relay: LocalRelay(router: router), waitingAtMost: nil)
    }
    await #expect(throws: RouteError.off(.chosen)) { try await RemoteRoute.listening(router: router) }
    #expect(await RemoteRoute.browsing(router: router).hold == .off(.chosen))
  }

  @Test func anExceptionGoesStraightThere() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn, exceptions: [.localNetwork]), watchesNetworks: false)
    router.updateInterfaces([Self.wifi])
    let home = RemoteEndpoint.address(try #require(RemoteAddress(host: "192.168.1.5", port: 7443)))
    let way = try await RemoteRoute.connecting(to: home, router: router, relay: LocalRelay(router: router), waitingAtMost: .zero)
    #expect(way.route.decision == .direct)
    // A server found nearby has no address that an exception could match, so it waits for the VPN like everything else.
    await #expect(throws: RemoteError.unreachable(RouteWait.noVPN.description)) {
      try await RemoteRoute.connecting(to: Self.nearby, router: router, relay: LocalRelay(router: router), waitingAtMost: .zero)
    }
  }

  @Test func throughTheProxyOnlyByAddress() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: Self.proxy), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = try await RemoteRoute.connecting(to: Self.server, router: router, relay: relay, waitingAtMost: .zero)
    #expect(way.relay?.kind == .remoteControl)
    #expect(way.relay?.port == relay.port)
    try RemoteRoute.apply(way, to: .tcp)
    // Only multicast DNS knows where a server found nearby is, and neither the proxy nor anything else may ask it now.
    await #expect(throws: RemoteError.unreachable(RouteError.off(.notThroughProxy).localizedDescription)) {
      try await RemoteRoute.connecting(to: Self.nearby, router: router, relay: relay, waitingAtMost: .zero)
    }
    await #expect(throws: RouteError.off(.notThroughProxy)) { try await RemoteRoute.listening(router: router) }
    #expect(await RemoteRoute.browsing(router: router).hold == .throughProxy)
  }

  @Test func whatItOpenedEndsOnceTheWayChanges() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let server = try Loopback()
    let port = try await server.start()
    defer { server.stop() }
    let endpoint = RemoteEndpoint.address(try #require(RemoteAddress(host: "127.0.0.1", port: port)))
    let way = try await RemoteRoute.connecting(to: endpoint, router: router, relay: LocalRelay(router: router), waitingAtMost: .zero)
    let connection = NWConnection(to: endpoint.network, using: .tcp)
    let watch = RemoteRoute.hold(connection, by: way.route, router: router)
    try await Opening.ready(connection, queue: DispatchQueue(label: "Swirl.test.connection"), within: .seconds(30))
    let link = TLSLink(connection, facts: LinkFacts(peerKey: Data(), ownKey: Data(), binding: Data(), address: nil), watch: watch)
    defer { link.close() }
    // Only through the VPN from now on, which isn't there.
    router.configure(RouteRules(everything: .vpn))
    await #expect(throws: RemoteError.closed) { try await link.receive(maximum: 1) }
    // Opened again, it waits, and starts nothing meanwhile.
    await #expect(throws: RemoteError.unreachable(RouteWait.lookingForNetworks.description)) {
      try await RemoteRoute.connecting(to: Self.server, router: router, relay: LocalRelay(router: router), waitingAtMost: .zero)
    }
  }

  @Test func theSearchFollowsTheWay() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    router.updateInterfaces([Self.wifi])
    let browser = RemoteBrowser(router: router)
    browser.start()
    defer { browser.stop() }
    var results = browser.results.makeAsyncIterator()
    #expect(await results.next() == .held(.waiting(.noVPN)))
    router.configure(RouteRules(everything: .vpn, kinds: [.remoteControl: .proxy], proxy: Self.proxy))
    var latest: RemoteBrowser.Search?
    repeat { latest = await results.next() } while latest != nil && latest != .held(.throughProxy)
    #expect(latest == .held(.throughProxy))
  }
}

extension Result where Failure == RemoteBrowser.Hold {
  /// Why the search may not look, or nil when it may.
  fileprivate var hold: RemoteBrowser.Hold? {
    if case .failure(let hold) = self { hold } else { nil }
  }
}

/// A TCP server on 127.0.0.1 that takes connections and keeps them open.
private final class Loopback: Sendable {
  private let listener: NWListener
  private let taken = Mutex<[NWConnection]>([])
  private let queue = DispatchQueue(label: "Swirl.test.loopback")

  init() throws {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    listener = try NWListener(using: parameters)
  }

  /// Listens, and gives back the port.
  func start() async throws -> UInt16 {
    let listener = listener, queue = queue
    listener.newConnectionHandler = { [weak self] connection in
      self?.taken.withLock { $0.append(connection) }
      connection.start(queue: queue)
    }
    let ready = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
      switch state {
      case .ready: ready.continuation.yield(listener?.port?.rawValue)
      case .failed, .cancelled: ready.continuation.yield(nil)
      default: break
      }
    }
    listener.start(queue: queue)
    for await port in ready.stream {
      if let port { return port }
      break
    }
    throw RemoteError.closed
  }

  func stop() {
    listener.cancel()
    for connection in taken.withLock({ $0 }) { connection.cancel() }
  }
}
#endif
