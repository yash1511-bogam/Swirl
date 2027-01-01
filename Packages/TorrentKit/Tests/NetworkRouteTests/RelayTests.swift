import Foundation
import Network
import Testing
@testable import NetworkRoute

/// The relay that programs use: only with its password, only from this device, and only the way the route says.
@Suite("Relay", .timeLimit(.minutes(1)))
struct RelayTests {
  static func relay(_ rules: RouteRules = RouteRules(), waiting: Duration = .seconds(30)) -> (NetworkRouter, LocalRelay) {
    let router = NetworkRouter(rules: rules, watchesNetworks: false)
    return (router, LocalRelay(router: router, waitTime: waiting))
  }

  /// A SOCKS5 CONNECT through the relay, with the relay's own client side.
  static func socks(_ relay: LocalRelay, kind: TrafficKind, to host: RouteHost, port: UInt16, password: String? = nil) async throws -> NWStream {
    let stream = try await dialLoopback(try await relay.start())
    do {
      try await SOCKS5.connect(stream, to: host, port: port, login: ProxyLogin(username: kind.rawValue, password: password ?? relay.secret))
    } catch {
      stream.close()
      throw error
    }
    return stream
  }

  /// The same as Android's `URLSession` signs in, which can't say its kind.
  static func sharedSocks(_ relay: LocalRelay, to host: RouteHost, port: UInt16) async throws -> NWStream {
    let stream = try await dialLoopback(try await relay.start())
    do {
      try await SOCKS5.connect(stream, to: host, port: port, login: ProxyLogin(username: LocalRelay.sharedUser, password: relay.secret))
    } catch {
      stream.close()
      throw error
    }
    return stream
  }

  @Test func carriesWithThePassword() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let stream = try await Self.socks(relay, kind: .mediaTools, to: .address(NumericAddress("127.0.0.1")!), port: echo.port)
    defer { stream.close() }
    try await stream.send(Data("hello".utf8))
    #expect(try await stream.receive(exactly: 5) == Data("hello".utf8))
  }

  @Test func refusesWithoutThePassword() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let port = try await relay.start()
    // Without signing in at all.
    let plain = try await dialLoopback(port)
    try await plain.send(Data([5, 1, 0]))
    let reply = [UInt8](try await plain.receive(exactly: 2))
    #expect(reply == [5, 0xFF])
    plain.close()
    // With a wrong password, and with a name that's no kind of traffic.
    await #expect(throws: ProxyError.wrongLogin) {
      _ = try await Self.socks(relay, kind: .mediaTools, to: .name("example.com"), port: 80, password: "guess")
    }
    let stranger = try await dialLoopback(port)
    defer { stranger.close() }
    await #expect(throws: ProxyError.wrongLogin) {
      try await SOCKS5.connect(stranger, to: .name("example.com"), port: 80, login: ProxyLogin(username: "nobody", password: relay.secret))
    }
  }

  @Test func onlyThisDevice() throws {
    // Made from bytes, which Network.framework and Linux's stand-in for it both take.
    let six = try #require(IPv6Address(Data(repeating: 0, count: 15) + Data([1])))
    let mapped = try #require(IPv6Address(Data(repeating: 0, count: 10) + Data([0xFF, 0xFF, 127, 0, 0, 1])))
    let home = try #require(IPv4Address(Data([192, 168, 1, 2])))
    #expect(LocalRelay.isLoopback(.hostPort(host: .ipv4(.loopback), port: 1)))
    #expect(LocalRelay.isLoopback(.hostPort(host: .ipv6(six), port: 1)))
    #expect(LocalRelay.isLoopback(.hostPort(host: .ipv6(mapped), port: 1)))
    #expect(!LocalRelay.isLoopback(.hostPort(host: .ipv4(home), port: 1)))
    #expect(!LocalRelay.isLoopback(.hostPort(host: .name("localhost", nil), port: 1)))
  }

  @Test func eachStartHasItsOwnPassword() async throws {
    let one = LocalRelay(router: NetworkRouter(watchesNetworks: false)), two = LocalRelay(router: NetworkRouter(watchesNetworks: false))
    #expect(one.secret != two.secret)
    #expect(one.secret.count == 32)
    #expect(LocalRelay.same("abc", "abc"))
    #expect(!LocalRelay.same("abc", "abd"))
    #expect(!LocalRelay.same("abc", "abcd"))
    // After a stop, nothing that was given out before works anymore.
    defer { one.stop() }
    let user = TrafficKind.mediaTools.rawValue
    let before = try await one.access(for: .mediaTools)
    #expect(one.access(user: user, password: before.password) == .kind(.mediaTools))
    one.stop()
    #expect(one.port == nil)
    let after = try await one.access(for: .mediaTools)
    #expect(after.password != before.password)
    #expect(after.playerToken != before.playerToken)
    #expect(one.access(user: user, password: before.password) == nil)
    #expect(one.access(user: user, password: after.password) == .kind(.mediaTools))
  }

  @Test func whatIsOffStaysOff() async throws {
    var rules = RouteRules()
    rules.kinds[.mediaTools] = .off
    let (_, relay) = Self.relay(rules)
    defer { relay.stop() }
    // Not allowed by the rules (RFC 1928's code 2), without connecting anywhere.
    await #expect(throws: ProxyError.refused) {
      _ = try await Self.socks(relay, kind: .mediaTools, to: .address(NumericAddress("192.0.2.1")!), port: 80)
    }
  }

  @Test func waitsForTheRouteAndThenSaysSo() async throws {
    let (_, relay) = Self.relay(RouteRules(everything: .vpn), waiting: .milliseconds(200))
    defer { relay.stop() }
    await #expect(throws: ProxyError.destinationUnreachable) {
      _ = try await Self.socks(relay, kind: .mediaTools, to: .address(NumericAddress("192.0.2.1")!), port: 80)
    }
  }

  /// Web downloads keep links from elsewhere away from this device and the same network, and the relay looks names up once
  /// more: a name that led to the internet for their check mustn't lead home for the connection. Refused as the rules refuse
  /// (RFC 1928's code 2), in numbers before connecting, and for a name once it's clear where the connection went.
  @Test func webDownloadsStayOnTheInternet() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let home = RouteHost.address(NumericAddress("127.0.0.1")!)
    await #expect(throws: ProxyError.refused) { _ = try await Self.socks(relay, kind: .webDownloads, to: home, port: echo.port) }
    await #expect(throws: ProxyError.refused) { _ = try await Self.socks(relay, kind: .webSeeds, to: .name("localhost"), port: echo.port) }
    // Only DownloadKit's finding that the person typed it lets one through, and only to that place.
    relay.expect(.webDownloads, to: "127.0.0.1", port: echo.port, mayBeLocal: true)
    await #expect(throws: ProxyError.refused) { _ = try await Self.socks(relay, kind: .webSeeds, to: home, port: echo.port) }
    let typed = try await Self.socks(relay, kind: .webDownloads, to: home, port: echo.port)
    defer { typed.close() }
    try await typed.send(Data("typed".utf8))
    #expect(try await typed.receive(exactly: 5) == Data("typed".utf8))
    // Other kinds go where they go, as before.
    let tools = try await Self.socks(relay, kind: .mediaTools, to: home, port: echo.port)
    tools.close()
  }

  /// On Android everything `URLSession` loads comes as one: there, what DownloadKit found about a place decides.
  @Test func whatURLSessionLoadsOnAndroidKeepsToWhatDownloadsFound() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let home = RouteHost.address(NumericAddress("127.0.0.1")!)
    let feed = try await Self.sharedSocks(relay, to: home, port: echo.port)
    feed.close()
    relay.expect(.webDownloads, to: "127.0.0.1", port: echo.port, mayBeLocal: false)
    await #expect(throws: ProxyError.refused) { _ = try await Self.sharedSocks(relay, to: home, port: echo.port) }
  }

  /// The same ranges that DownloadKit keeps links from elsewhere away from.
  @Test func addressesOnTheInternet() throws {
    for text in ["8.8.8.8", "203.0.113.9", "2001:db8::1", "2002:808:808::1", "64:ff9b::808:808"] {
      let address = try #require(NumericAddress(text))
      #expect(address.isPublic, "\(text)")
    }
    let nearby = [
      "127.0.0.1", "10.1.2.3", "172.20.0.1", "192.168.1.20", "169.254.1.1", "100.100.1.1", "0.0.0.0", "224.0.0.251", "255.255.255.255",
      "::1", "::", "::ffff:192.168.1.20", "fd00::5", "fe80::1%en0", "fec0::1", "ff02::1", "2002:c0a8:0114::1", "64:ff9b::a00:1", "64:ff9b:1::1",
    ]
    for text in nearby {
      let address = try #require(NumericAddress(text))
      #expect(!address.isPublic, "\(text)")
    }
  }

  /// When the way changes, what the relay carries ends at once.
  @Test func closesWhenTheWayChanges() async throws {
    let (router, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let stream = try await Self.socks(relay, kind: .mediaTools, to: .address(NumericAddress("127.0.0.1")!), port: echo.port)
    defer { stream.close() }
    try await stream.send(Data("a".utf8))
    #expect(try await stream.receive(exactly: 1) == Data("a".utf8))
    var rules = RouteRules()
    rules.kinds[.mediaTools] = .off
    router.configure(rules)
    await #expect(throws: RouteError.self) { _ = try await stream.receive(upTo: 10) }
  }

  @Test func httpAsksForThePasswordAndTakesItOnTheSameConnection() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let stream = try await dialLoopback(try await relay.start())
    defer { stream.close() }
    try await stream.send(Data("CONNECT 127.0.0.1:\(echo.port) HTTP/1.1\r\nHost: 127.0.0.1:\(echo.port)\r\n\r\n".utf8))
    let first = try await HTTPHead.read(from: stream, limit: 4_096)
    #expect(first.head.status == 407)
    #expect(first.head.value("Proxy-Authenticate") == "Basic realm=\"Swirl\"")
    let login = HTTPConnect.basic(ProxyLogin(username: TrafficKind.mediaTools.rawValue, password: relay.secret))
    try await stream.send(Data("CONNECT 127.0.0.1:\(echo.port) HTTP/1.1\r\nProxy-Authorization: Basic \(login)\r\n\r\n".utf8))
    let second = try await HTTPHead.read(from: stream, limit: 4_096, after: first.rest)
    #expect(second.head.status == 200)
    try await stream.send(Data("tunnel".utf8))
    #expect(try await PrefixedStream(stream, prefix: second.rest).receive(exactly: 6) == Data("tunnel".utf8))
  }

  /// FFmpeg and yt-dlp ask for plain HTTP in absolute form. The server gets it in origin form, without the relay's password.
  @Test func forwardsPlainHTTP() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let seen = Notes<String>()
    let origin = try await LoopbackServer.start { stream in
      guard let request = try? await HTTPHead.read(from: stream, limit: 16_384) else { return }
      seen.add(request.head.start.joined(separator: " "))
      seen.add(request.head.value("Proxy-Authorization") ?? "none")
      seen.add(request.head.value("Connection") ?? "")
      _ = try? await stream.send(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok".utf8))
    }
    defer { origin.stop() }
    let access = try await relay.access(for: .mediaTools)
    let stream = try await dialLoopback(access.port)
    defer { stream.close() }
    let login = HTTPConnect.basic(ProxyLogin(username: access.username, password: access.password))
    let request = "GET http://127.0.0.1:\(origin.port)/v/1?x=2 HTTP/1.1\r\nHost: 127.0.0.1:\(origin.port)\r\nProxy-Authorization: Basic \(login)\r\n"
      + "Proxy-Connection: keep-alive\r\n\r\n"
    try await stream.send(Data(request.utf8))
    let answer = String(decoding: await readAll(stream), as: UTF8.self)
    #expect(answer.hasSuffix("\r\n\r\nok"))
    #expect(seen.all == ["GET /v/1?x=2 HTTP/1.1", "none", "close"])
  }

  /// macOS's ssh reaches the relay through `nc`, which can only send bytes: a ticket says where to, once.
  @Test func ticketsWorkOnce() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let ticket = try await relay.ticket(for: .sftp, to: "127.0.0.1", port: echo.port)
    let token = try #require(ticket.environment[RelayTicket.variable])
    let stream = try await dialLoopback(ticket.port)
    defer { stream.close() }
    try await stream.send(Data("SWIRL \(token)\r\nSSH-2.0-Client\r\n".utf8))
    #expect(try await stream.receive(exactly: 16) == Data("SSH-2.0-Client\r\n".utf8))
    let again = try await dialLoopback(ticket.port)
    defer { again.close() }
    try await again.send(Data("SWIRL \(token)\r\nhello".utf8))
    await #expect(throws: RouteError.self) { _ = try await again.receive(exactly: 5) }
  }

  @Test func ticketsForSSH() {
    let ticket = RelayTicket(port: 50_123, token: "T0k-en_")
    #expect(ticket.sshOptions.first == "-o")
    #expect(ticket.sshOptions.last == "ProxyCommand=/bin/sh -c '{ printf \"SWIRL %%s\\r\\n\" \"$SWIRL_RELAY_TICKET\"; exec /bin/cat; } | exec /usr/bin/nc 127.0.0.1 50123'")
    #expect(!ticket.sshOptions.joined().contains("T0k-en_"))
    #expect(ticket.environment == ["SWIRL_RELAY_TICKET": "T0k-en_"])
  }

  @Test func whatProgramsAreGiven() async throws {
    let (_, relay) = Self.relay()
    defer { relay.stop() }
    let access = try await relay.access(for: .mediaTools)
    #expect(access.proxyURL.absoluteString == "http://mediaTools:\(relay.secret)@127.0.0.1:\(access.port)")
    #expect(access.socksURL.scheme == "socks5h")
    #expect(access.environment["http_proxy"] == access.proxyURL.absoluteString)
    #expect(access.environment["https_proxy"] == access.proxyURL.absoluteString)
    #expect(access.environment["no_proxy"] == "localhost,127.0.0.1,::1")
    #expect(access.ytdlpArguments == ["--proxy", access.proxyURL.absoluteString])
    #expect(access.sandboxAddress == "localhost:\(access.port)")
    #expect(!access.description.contains(relay.secret))
    #expect(!String(reflecting: access).contains(relay.secret))
  }
}
