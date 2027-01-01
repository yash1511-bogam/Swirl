import Foundation
import Network
import Testing
@testable import NetworkRoute

/// Sessions for one kind of traffic: nothing in between while the way is direct, the relay otherwise, and never one that the
/// route left behind. Nothing here leaves this Mac.
@Suite("Routed sessions", .timeLimit(.minutes(1)))
struct SessionTests {
  /// The session that the next task is made in. The task never starts.
  static func session(of routed: RoutedURLSession, for address: String = "http://127.0.0.1:9/") async throws -> URLSession {
    let url = try #require(URL(string: address))
    var made: URLSession?
    let task = try await routed.task(for: url) { (session: URLSession) -> URLSessionDataTask in
      made = session
      return session.dataTask(with: url)
    }
    task.cancel()
    return try #require(made)
  }

  @Test func directUntilTheWayChanges() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let routed = RoutedURLSession(.web, router: router, relay: relay)
    defer { routed.invalidate() }
    let first = try await Self.session(of: routed)
    #expect(try await Self.session(of: routed) === first)
    #expect(relay.port == nil)
    #if canImport(Darwin)
    #expect(first.configuration.proxyConfigurations.isEmpty)
    #endif
    var rules = RouteRules()
    rules.kinds[.web] = .off
    router.configure(rules)
    // Somewhere else, since this device itself is always reached directly.
    await #expect(throws: RouteError.off(.chosen)) { _ = try await Self.session(of: routed, for: "http://203.0.113.9/") }
  }

  /// What a direct session loads ends at once when the way changes, also halfway through.
  @Test func aChangeEndsWhatIsLoading() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let routed = RoutedURLSession(.web, router: router, relay: LocalRelay(router: router))
    defer { routed.invalidate() }
    let (asked, ask) = AsyncStream<Void>.makeStream()
    // Takes the request and never answers.
    let server = try await LoopbackServer.start { stream in
      _ = try? await stream.receive(upTo: 4_096)
      ask.yield()
      _ = await readAll(stream)
    }
    defer { server.stop() }
    let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))
    let (ended, end) = AsyncStream<Int?>.makeStream()
    let task = try await routed.task(for: url) { session in
      session.dataTask(with: url) { _, _, error in end.yield((error as? URLError)?.code.rawValue) }
    }
    task.resume()
    for await _ in asked { break }
    var rules = RouteRules()
    rules.kinds[.web] = .off
    router.configure(rules)
    var code: Int?
    for await result in ended {
      code = result
      break
    }
    #expect(code == URLError.Code.cancelled.rawValue)
  }

  /// A direct session follows UDP's way too, which HTTP/3 takes: a change of UDP for other kinds only, such as a proxy that
  /// refused it, leaves it as it is, and QUIC may still go straight there.
  @Test func udpOfOtherKindsLeavesADirectSessionAlone() async throws {
    var rules = RouteRules(everything: .proxy, proxy: RulesTests.proxy)
    rules.kinds[.web] = .direct
    let router = NetworkRouter(rules: rules, watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let web = RoutedURLSession(.web, router: router, relay: relay)
    defer { web.invalidate() }
    let first = try await Self.session(of: web)
    #expect(web.sendsUDPDirectly)
    #expect(!RoutedURLSession(.trackers, router: router, relay: relay).sendsUDPDirectly)
    router.note(.refused, for: RulesTests.proxy)
    #expect(try await Self.session(of: web) === first)
    #expect(web.sendsUDPDirectly)
  }

  #if canImport(Darwin)
  /// Through a proxy the relay is in between, with no way around it. A relay that started anew has another port and password,
  /// so the next task gets a new session.
  @Test func relayedSessionsFollowTheRelay() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: RulesTests.proxy), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let routed = RoutedURLSession(.web, router: router, relay: relay)
    defer { routed.invalidate() }
    let first = try await Self.session(of: routed)
    #expect(relay.port != nil)
    #expect(first.configuration.proxyConfigurations.count == 1)
    #expect(first.configuration.proxyConfigurations.first?.allowFailover == false)
    #expect(try await Self.session(of: routed) === first)
    relay.stop()
    let second = try await Self.session(of: routed)
    #expect(second !== first)
    #expect(relay.port != nil)
  }
  #endif
}
