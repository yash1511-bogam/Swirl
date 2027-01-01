import Foundation
import Testing
@testable import NetworkRoute

/// Waiting, cancelling, generations and changes. Whatever has to happen does so because of a change, never because of time
/// passing, so a busy Mac doesn't change the outcome.
@Suite("Router", .timeLimit(.minutes(1)))
struct RouterTests {
  static let wifi = RulesTests.wifi, tunnel = RulesTests.tunnel

  @Test func waitsForTheVPNAndGoesOnWhenItsThere() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    let waiting = Task { try await router.route(for: .outgoingPeers, host: RouteHost("198.51.100.7")) }
    // Nothing goes while it waits, also once the networks are known without a VPN.
    router.updateInterfaces([Self.wifi])
    #expect(router.decide(for: .outgoingPeers) == .waiting(.noVPN))
    router.updateInterfaces([Self.wifi, Self.tunnel])
    let route = try await waiting.value
    #expect(route.binding?.name == "utun4")
    #expect(router.isCurrent(route))
  }

  @Test func waitingCanBeCancelled() async {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    let waiting = Task { try await router.route(for: .cloud) }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
  }

  @Test func waitingHasALimit() async {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    await #expect(throws: RouteError.notReady(.lookingForNetworks)) { try await router.route(for: .cloud, waitingAtMost: .milliseconds(50)) }
    await #expect(throws: RouteError.notReady(.lookingForNetworks)) { try await router.route(for: .cloud, waitingAtMost: .zero) }
  }

  @Test func offIsSaidAtOnce() async {
    let router = NetworkRouter(rules: RouteRules(everything: .off), watchesNetworks: false)
    await #expect(throws: RouteError.off(.chosen)) { try await router.route(for: .trackers, host: RouteHost("tracker.example")) }
  }

  @Test func onlyWhatChangedGetsANewGeneration() {
    let router = NetworkRouter(watchesNetworks: false)
    let peers = router.generation(of: .outgoingPeers), cloud = router.generation(of: .cloud)
    var rules = RouteRules()
    rules.kinds[.cloud] = .off
    router.configure(rules)
    #expect(router.generation(of: .outgoingPeers) == peers)
    #expect(router.generation(of: .cloud) > cloud)
    // The same again changes nothing.
    let now = router.generation(of: .cloud)
    router.configure(rules)
    #expect(router.generation(of: .cloud) == now)
  }

  /// The emergency stop: once the VPN is gone, what used it is closed before anything else happens.
  @Test func closesWhatUsedAWayThatWentAway() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false)
    router.updateInterfaces([Self.wifi, Self.tunnel])
    let route = try await router.route(for: .outgoingPeers)
    let closed = Notes<Bool>()
    let watch = router.watch(route) { closed.add(true) }
    let changes = router.changes()
    router.updateInterfaces([Self.wifi])
    #expect(closed.all == [true])
    #expect(!router.isCurrent(route))
    var iterator = changes.makeAsyncIterator()
    let first = await iterator.next()
    let change = try #require(first)
    #expect(change.isEmergency)
    #expect(change.kinds.contains(.outgoingPeers))
    watch.cancel()
    // A route that's old already is closed right away.
    let late = Notes<Bool>()
    _ = router.watch(route) { late.add(true) }
    #expect(late.all == [true])
  }

  @Test func choosingAnotherWayIsNoEmergency() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let changes = router.changes()
    router.configure(RouteRules(everything: .off))
    var iterator = changes.makeAsyncIterator()
    let first = await iterator.next()
    let change = try #require(first)
    #expect(!change.isEmergency)
    #expect(change.kinds == Set(TrafficKind.allCases))
  }

  @Test func aWatchThatEndsSaysNothing() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let route = try await router.route(for: .web)
    let called = Notes<Bool>()
    router.watch(route) { called.add(true) }.cancel()
    router.configure(RouteRules(everything: .off))
    #expect(called.all.isEmpty)
  }

  @Test func refusedUDPTurnsOffWhatNeedsIt() {
    let proxy = RulesTests.proxy
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: proxy), watchesNetworks: false)
    let tcp = router.generation(of: .trackers, transport: .tcp)
    router.note(.refused, for: proxy)
    #expect(router.decide(for: .dht, transport: .udp) == .off(.proxyRefusedUDP))
    #expect(router.decide(for: .trackers, transport: .tcp).isReady)
    #expect(router.generation(of: .trackers, transport: .tcp) == tcp)
    // Another proxy is tried again.
    var other = proxy
    other.port = 1081
    router.configure(RouteRules(everything: .proxy, proxy: other))
    #expect(router.decide(for: .dht, transport: .udp).isReady)
  }

  @Test func sharedTrafficTakesTheMostCarefulWay() {
    var rules = RouteRules(everything: .direct)
    rules.kinds[.cloud] = .vpn
    rules.kinds[.trackers] = .off
    let router = NetworkRouter(rules: rules, watchesNetworks: false)
    let kinds: [TrafficKind] = [.web, .trackers, .cloud]
    #expect(router.decide(forAll: kinds, host: RouteHost("example.com"))?.1 == .waiting(.lookingForNetworks))
    router.updateInterfaces([Self.wifi, Self.tunnel])
    let chosen = router.decide(forAll: kinds, host: RouteHost("example.com"))
    #expect(chosen?.0 == .cloud)
    #expect(chosen?.1.binding?.name == "utun4")
    #expect(router.decide(forAll: [.trackers], host: nil) == nil)
  }
}
