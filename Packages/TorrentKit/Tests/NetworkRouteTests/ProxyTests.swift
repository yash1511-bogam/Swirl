import Foundation
import Network
import Testing
@testable import NetworkRoute

/// The proxy clients against proxies on this Mac that do what each test needs: work, refuse, say nonsense, say nothing or
/// hang up. A wrong password, a slow proxy and a vanishing one each get their own clear answer.
@Suite("Proxies", .timeLimit(.minutes(1)))
struct ProxyTests {
  static let login = ProxyLogin(username: "swirl", password: "pa:ss wörd")

  static func route(_ kind: ProxyServer.Kind, _ server: LoopbackServer, login: ProxyLogin? = nil) -> ProxyRoute {
    ProxyRoute(
      server: ProxyServer(kind: kind, host: "127.0.0.1", port: server.port, username: login?.username ?? "", password: login?.password ?? ""),
      binding: nil)
  }

  static func failure(_ work: () async throws -> Void) async -> RouteError? {
    do {
      try await work()
      return nil
    } catch {
      return error as? RouteError
    }
  }

  @Test func socksCarriesAndLeavesTheNameToTheProxy() async throws {
    let requests = Notes<SOCKS5.Bound>()
    let proxy = try await FakeSOCKS(login: Self.login).start(noting: requests)
    defer { proxy.stop() }
    let stream = try await NetworkRouter.tunnel(through: Self.route(.socks5, proxy, login: Self.login), to: .name("example.com"), port: 443, timeout: .seconds(10))
    defer { stream.close() }
    try await stream.send(Data("hello".utf8))
    #expect(try await stream.receive(exactly: 5) == Data("hello".utf8))
    #expect(requests.all == [SOCKS5.Bound(host: .name("example.com"), port: 443)])
  }

  @Test func socksWithIPv6() async throws {
    let requests = Notes<SOCKS5.Bound>()
    let proxy = try await FakeSOCKS().start(noting: requests)
    defer { proxy.stop() }
    let target = try #require(RouteHost("2001:db8::7"))
    let stream = try await NetworkRouter.tunnel(through: Self.route(.socks5, proxy), to: target, port: 6881, timeout: .seconds(10))
    stream.close()
    #expect(requests.all == [SOCKS5.Bound(host: target, port: 6881)])
  }

  @Test func socksSaysWhatWentWrong() async throws {
    let cases: [(FakeSOCKS, ProxyLogin?, RouteError)] = [
      (FakeSOCKS(login: Self.login), nil, .proxy(.needsLogin)),
      (FakeSOCKS(login: Self.login), ProxyLogin(username: "swirl", password: "wrong"), .proxy(.wrongLogin)),
      (FakeSOCKS(behavior: .refuses(2)), nil, .proxy(.refused)),
      (FakeSOCKS(behavior: .refuses(5)), nil, .proxy(.destinationRefused)),
      (FakeSOCKS(behavior: .refuses(4)), nil, .proxy(.destinationUnreachable)),
      (FakeSOCKS(behavior: .garbage), nil, .proxy(.notAProxy)),
      (FakeSOCKS(behavior: .hangsUp), nil, .proxy(.vanished)),
    ]
    for (fake, login, expected) in cases {
      let proxy = try await fake.start(noting: Notes())
      defer { proxy.stop() }
      let error = await Self.failure {
        _ = try await NetworkRouter.tunnel(through: Self.route(.socks5, proxy, login: login), to: .name("example.com"), port: 80, timeout: .seconds(10))
      }
      #expect(error == expected)
    }
  }

  @Test func aSlowProxyIsGivenUpOn() async throws {
    let proxy = try await FakeSOCKS(behavior: .silent).start(noting: Notes())
    defer { proxy.stop() }
    let error = await Self.failure {
      _ = try await NetworkRouter.tunnel(through: Self.route(.socks5, proxy), to: .name("example.com"), port: 80, timeout: .milliseconds(300))
    }
    #expect(error == .proxy(.timedOut))
  }

  @Test func aProxyThatIsntThere() async throws {
    let gone = try await LoopbackServer.echo()
    await gone.stopAndWait()
    let error = await Self.failure {
      _ = try await NetworkRouter.tunnel(through: Self.route(.socks5, gone), to: .name("example.com"), port: 80, timeout: .seconds(5))
    }
    guard case .proxy(.unreachable)? = error else {
      Issue.record("\(String(describing: error))")
      return
    }
  }

  @Test func httpConnectKeepsWhatCameWithTheAnswer() async throws {
    let requests = Notes<String>()
    let proxy = try await FakeHTTPProxy(login: Self.login, extra: Data("SSH-2.0-Test\r\n".utf8)).start(noting: requests)
    defer { proxy.stop() }
    let stream = try await NetworkRouter.tunnel(
      through: Self.route(.http, proxy, login: Self.login), to: try #require(RouteHost("2001:db8::1")), port: 22, timeout: .seconds(10))
    defer { stream.close() }
    #expect(try await stream.receive(exactly: 14) == Data("SSH-2.0-Test\r\n".utf8))
    try await stream.send(Data("ping".utf8))
    #expect(try await stream.receive(exactly: 4) == Data("ping".utf8))
    #expect(requests.all == ["CONNECT [2001:db8::1]:22 HTTP/1.1"])
  }

  @Test func httpConnectSaysWhatWentWrong() async throws {
    let digest = Data("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Digest realm=\"x\"\r\n\r\n".utf8)
    let huge = Data(("HTTP/1.1 200 OK\r\n" + String(repeating: "X-Filler: 0123456789abcdef0123456789abcdef\r\n", count: 600)).utf8)
    let cases: [(FakeHTTPProxy, ProxyLogin?, RouteError)] = [
      (FakeHTTPProxy(login: Self.login), nil, .proxy(.needsLogin)),
      (FakeHTTPProxy(login: Self.login), ProxyLogin(username: "swirl", password: "wrong"), .proxy(.wrongLogin)),
      (FakeHTTPProxy(answer: digest), Self.login, .proxy(.unsupportedLogin)),
      (FakeHTTPProxy(answer: Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8)), nil, .proxy(.refused)),
      (FakeHTTPProxy(answer: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8)), nil, .proxy(.destinationUnreachable)),
      (FakeHTTPProxy(answer: Data("HTTP/1.1 418 I'm a teapot\r\n\r\n".utf8)), nil, .proxy(.failed(418))),
      (FakeHTTPProxy(answer: Data("SSH-2.0-OpenSSH_9.9\r\n\r\n".utf8)), nil, .proxy(.notAProxy)),
      (FakeHTTPProxy(answer: Data("HTTP/1.1 200 OK\nX: y\n\n".utf8)), nil, .proxy(.vanished)),
      (FakeHTTPProxy(answer: huge), nil, .proxy(.notAProxy)),
      (FakeHTTPProxy(answer: Data("HTTP/1.1 200 OK\r\nBad Name: x\r\n\r\n".utf8)), nil, .proxy(.notAProxy)),
    ]
    for (fake, login, expected) in cases {
      let proxy = try await fake.start(noting: Notes())
      defer { proxy.stop() }
      let error = await Self.failure {
        _ = try await NetworkRouter.tunnel(through: Self.route(.http, proxy, login: login), to: .name("example.com"), port: 443, timeout: .seconds(10))
      }
      #expect(error == expected, "\(String(describing: fake.answer.map { String(decoding: $0.prefix(40), as: UTF8.self) }))")
    }
  }

  @Test func aSlowHTTPProxyIsGivenUpOn() async throws {
    let proxy = try await FakeHTTPProxy(isSilent: true).start(noting: Notes())
    defer { proxy.stop() }
    let error = await Self.failure {
      _ = try await NetworkRouter.tunnel(through: Self.route(.http, proxy), to: .name("example.com"), port: 443, timeout: .milliseconds(300))
    }
    #expect(error == .proxy(.timedOut))
  }

  /// A SOCKS5 proxy's answers come from whoever is at its address: a damaged one is refused, and none is read past its end.
  @Test func damagedSOCKSAnswersAreRefused() async throws {
    let choices: [([UInt8], ProxyLogin?, ProxyError)] = [
      ([4, 0], nil, .notAProxy), ([5, 1], nil, .unsupportedLogin), ([5, 0xFF], nil, .needsLogin), ([5, 0xFF], Self.login, .unsupportedLogin),
      ([5, 2], nil, .needsLogin), ([5, 2, 2, 0], Self.login, .notAProxy), ([5, 2, 1, 1], Self.login, .wrongLogin),
    ]
    for (bytes, login, expected) in choices {
      await #expect(throws: expected, "\(bytes)") { try await SOCKS5.negotiate(RouteFuzz.MemoryStream(Data(bytes)), login: login) }
    }
    // Some proxies answer a sign-in with SOCKS's own version.
    try await SOCKS5.negotiate(RouteFuzz.MemoryStream(Data([5, 2, 5, 0])), login: Self.login)

    let replies: [([UInt8], SOCKS5.Command, ProxyError)] = [
      ([4, 0, 0, 1, 10, 0, 0, 1, 0, 80], .connect, .notAProxy), ([5, 0, 1, 1, 10, 0, 0, 1, 0, 80], .connect, .notAProxy),
      ([5, 0, 0, 9, 10, 0, 0, 1, 0, 80], .connect, .notAProxy), ([5, 0, 0, 3, 0, 0, 80], .connect, .notAProxy),
      ([5, 7, 0, 1, 0, 0, 0, 0, 0, 0], .associate, .udpRefused), ([5, 7, 0, 1, 0, 0, 0, 0, 0, 0], .connect, .failed(7)),
      ([5, 0xFF, 0, 1, 0, 0, 0, 0, 0, 0], .connect, .failed(255)),
    ]
    for (bytes, command, expected) in replies {
      await #expect(throws: expected, "\(bytes)") { _ = try await SOCKS5.readReply(from: RouteFuzz.MemoryStream(Data(bytes)), for: command) }
    }
    // Cut off anywhere, it's the end of the connection, never an answer.
    let whole: [UInt8] = [5, 0, 0, 3, 9] + Array("relay.net".utf8) + [0x13, 0x88]
    for length in 0..<whole.count {
      await #expect(throws: RouteError.closed, "\(length)") {
        _ = try await SOCKS5.readReply(from: RouteFuzz.MemoryStream(Data(whole.prefix(length))), for: .associate)
      }
    }
    #expect(try await SOCKS5.readReply(from: RouteFuzz.MemoryStream(Data(whole)), for: .associate) == SOCKS5.Bound(host: .name("relay.net"), port: 5_000))
    // A name that can't be one is no place to send to.
    let spaces = try await SOCKS5.readReply(from: RouteFuzz.MemoryStream(Data([5, 0, 0, 3, 3, 0x20, 0x20, 0x20, 0, 80])), for: .associate)
    #expect(spaces.host == nil)
  }

  /// Heads come from proxies, servers and programs: what could be read two ways, or has no end, is refused (RFC 9112).
  @Test func damagedHeadsAreRefused() throws {
    let damaged: [String] = [
      "HTTP/1.1 200 OK\r\nX: a\rb", "HTTP/1.1 200 OK\nX: y", "HTTP/1.1 200 OK\r\n folded: line", "HTTP/1.1 200 OK\r\nX\u{0}: y",
      "HTTP/1.1 200 OK\r\nNo colon", "HTTP/1.1 200 OK\r\n: no name", "HTTP/1.1 200 OK\r\nBad Name: x", "GET / HTTP/2.0", "GET /",
      "GET  HTTP/1.1", "", "HTTP/1.1\t200 OK", "HTTP/1.1 200 OK\r\n" + String(repeating: "X: y\r\n", count: 100) + "X: y",
    ]
    for text in damaged {
      #expect(throws: HTTPProblem.malformed, "\(text.debugDescription)") { _ = try HTTPHead.parse(Data(text.utf8)) }
    }
    let answer = try HTTPHead.parse(Data("HTTP/1.0 407 Login\r\nProxy-Authenticate: Basic realm=\"x\"\r\nproxy-authenticate:  NTLM \t".utf8))
    #expect(answer.status == 407)
    #expect(answer.values("Proxy-Authenticate") == ["Basic realm=\"x\"", "NTLM"])
    let statuses: [(String, Int?)] = [("HTTP/1.1 099 Odd", nil), ("HTTP/1.1 2000 OK", nil), ("HTTP/1.1 ２００ OK", nil), ("HTTP/1.1 200", 200), ("GET / HTTP/1.1", nil)]
    for (text, status) in statuses {
      #expect(try HTTPHead.parse(Data(text.utf8)).status == status, "\(text)")
    }
  }

  /// Bodies that are read whole, such as playlists: by their length or in chunks, and never beyond the limit or a damaged chunk.
  @Test func damagedBodiesAreRefused() async throws {
    func body(_ fields: String, _ rest: String) async throws -> Data {
      let head = try HTTPHead.parse(Data(("HTTP/1.1 200 OK" + fields).utf8))
      return try await HTTPHead.readBody(head, after: Data(rest.utf8), from: RouteFuzz.MemoryStream(Data()), limit: 64)
    }
    #expect(try await body("\r\nTransfer-Encoding: chunked", "4;x=y\r\nWiki\r\n5\r\npedia\r\n0\r\nTrailer: z\r\n\r\n") == Data("Wikipedia".utf8))
    #expect(try await body("\r\nContent-Length: 2", "okay") == Data("ok".utf8))
    #expect(try await body("", "until the end") == Data("until the end".utf8))
    let damaged: [(String, String, HTTPProblem)] = [
      ("\r\nTransfer-Encoding: gzip, chunked", "", .malformed), ("\r\nTransfer-Encoding: chunked", "zz\r\n", .malformed),
      ("\r\nTransfer-Encoding: chunked", "-1\r\n", .malformed), ("\r\nTransfer-Encoding: chunked", "4\r\nWikiXX", .malformed),
      ("\r\nTransfer-Encoding: chunked", "1000000000000000\r\n", .malformed), ("\r\nTransfer-Encoding: chunked", "41\r\n", .tooLarge),
      ("\r\nTransfer-Encoding: chunked", String(repeating: "0", count: 5_000), .tooLarge), ("\r\nContent-Length: -1", "", .malformed),
      ("\r\nContent-Length: 1e3", "", .malformed), ("\r\nContent-Length: 0x10", "", .malformed), ("\r\nContent-Length: 65", "", .tooLarge),
      ("", String(repeating: "x", count: 65), .tooLarge),
    ]
    for (fields, rest, expected) in damaged {
      await #expect(throws: expected, "\(fields.debugDescription) \(rest.prefix(20).debugDescription)") { _ = try await body(fields, rest) }
    }
  }

  @Test func connectionsThroughTheRouterCloseWhenTheWayChanges() async throws {
    let proxy = try await FakeSOCKS().start(noting: Notes())
    defer { proxy.stop() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    let stream = try await router.connect(.outgoingPeers, to: "198.51.100.7", port: 6881)
    #expect(stream.route.proxy?.server == server)
    try await stream.send(Data("x".utf8))
    #expect(try await stream.receive(exactly: 1) == Data("x".utf8))
    router.configure(RouteRules(everything: .off))
    await #expect(throws: RouteError.self) { _ = try await stream.receive(upTo: 10) }
  }
}
