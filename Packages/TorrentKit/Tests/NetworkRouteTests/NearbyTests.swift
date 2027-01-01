import Foundation
import Network
import Testing
@testable import NetworkRoute

/// What a paired device that doesn't manage a server can't have it visit: this device and the networks around it, by number,
/// by name, and wherever a name or a redirect leads by the time the connection is made (Docs/REMOTE.md, "Rights").
@Suite("Nearby", .timeLimit(.minutes(1)))
struct NearbyTests {
  @Test func addressesNearby() throws {
    let nearby = [
      "127.0.0.1", "127.1.2.3", "0.0.0.0", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "100.64.0.1",
      "100.127.255.254", "198.18.0.1", "::1", "::", "fe80::1", "fd00::1", "fc00::1", "::ffff:192.168.1.1", "::ffff:127.0.0.1", "64:ff9b::a00:1",
      "2002:c0a8:101::1", "ff02::1", "224.0.0.251",
    ]
    for text in nearby { #expect(Nearby.isNearby(try #require(NumericAddress(text))), "\(text)") }
    for text in ["8.8.8.8", "203.0.113.9", "2606:4700::1111", "64:ff9b::808:808"] { #expect(!Nearby.isNearby(try #require(NumericAddress(text))), "\(text)") }
    // This device's own address is nearby, also a public one, in either way of writing it.
    let own = [try #require(NumericAddress("203.0.113.9"))]
    #expect(Nearby.isNearby(try #require(NumericAddress("203.0.113.9")), own: own))
    #expect(Nearby.isNearby(try #require(NumericAddress("::ffff:203.0.113.9")), own: own))
  }

  @Test func peersAreAddressesInNumbersOnTheInternet() {
    #expect(Nearby.isOnTheInternet(numeric: "8.8.8.8"))
    #expect(Nearby.isOnTheInternet(numeric: "[2606:4700::1111]"))
    for host in ["192.168.1.1", "::ffff:10.0.0.1", "fe80::1%en0", "[::1]", "localhost", "tracker.example", "nas", "", "8.8.8.8:80"] {
      #expect(!Nearby.isOnTheInternet(numeric: host), "\(host)")
    }
  }

  @Test func localNames() {
    for name in ["localhost", "localhost.", "x.localhost", "nas", "printer.local", "router.lan", "box.home", "server.internal", "a.home.arpa", "pc.corp"] {
      #expect(Nearby.isLocalName(name), "\(name)")
    }
    for name in ["example.com", "tracker.opentrackr.org", "203.0.113.9"] { #expect(!Nearby.isLocalName(name), "\(name)") }
  }

  /// Refused before anything is asked: numbers nearby, local names and names the system reads as numbers of its own. A name
  /// that's looked up is only refused when it leads nearby; one that can't be found is left to the connection's own check.
  @Test func refusesHostsNearbyBeforeAnythingIsSent() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    for host in ["127.0.0.1", "[::1]", "10.0.0.8", "100.64.1.1", "[fd12::1]", "[::ffff:192.168.0.1]", "localhost", "nas", "printer.local", "x.localhost"] {
      await #expect(throws: RouteError.localDestination, "\(host)") { try await Nearby.check(host: host, for: .mediaTools, router: router) }
    }
    for host in ["127.1", "0x7f.1", "1.2.3.999"] {
      await #expect(throws: RouteError.badDestination, "\(host)") { try await Nearby.check(host: host, for: .trackers, router: router) }
    }
    await #expect(throws: RouteError.badDestination) { try await Nearby.check(host: "a b", for: .mediaTools, router: router) }
    try await Nearby.check(host: "203.0.113.9", for: .mediaTools, router: router)
    try await Nearby.check(host: "[2606:4700::1111]", for: .mediaTools, router: router)
  }

  @Test func refusesAddressesThatArentOnTheWeb() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    for text in ["http://192.168.1.1/admin", "https://localhost:8443/", "http://[::1]:9091/transmission/rpc", "http://169.254.169.254/latest/meta-data/"] {
      let url = try #require(URL(string: text))
      await #expect(throws: RouteError.localDestination, "\(text)") { try await Nearby.check(url, for: .mediaTools, router: router) }
    }
    for text in ["file:///etc/passwd", "ftp://203.0.113.9/", "rtsp://203.0.113.9/live", "udp://203.0.113.9:6969/announce", "ytsearch:cats"] {
      let url = try #require(URL(string: text))
      await #expect(throws: RouteError.badDestination, "\(text)") { try await Nearby.check(url, for: .mediaTools, router: router) }
    }
    // A UDP tracker is an address where trackers allow it.
    try await Nearby.check(try #require(URL(string: "udp://203.0.113.9:6969/announce")), for: .trackers, allowsUDP: true, router: router)
    let local = try #require(URL(string: "udp://10.0.0.1:6969/announce"))
    await #expect(throws: RouteError.localDestination) { try await Nearby.check(local, for: .trackers, allowsUDP: true, router: router) }
  }

  // MARK: The relay

  /// A SOCKS5 CONNECT through the relay with a name of the caller's choosing.
  static func socks(_ relay: LocalRelay, user: String, to host: RouteHost, port: UInt16) async throws -> NWStream {
    let stream = try await dialLoopback(try await relay.start())
    do {
      try await SOCKS5.connect(stream, to: host, port: port, login: ProxyLogin(username: user, password: relay.secret))
    } catch {
      stream.close()
      throw error
    }
    return stream
  }

  @Test func theToolsAccessThatKeepsToTheInternet() async throws {
    let (_, relay) = RelayTests.relay()
    defer { relay.stop() }
    let usual = try await relay.access(for: .mediaTools)
    let afar = try await relay.access(for: .mediaTools, keepingToTheInternet: true)
    #expect(!usual.keepsToTheInternet)
    #expect(afar.keepsToTheInternet)
    #expect(afar.kind == .mediaTools)
    #expect(relay.access(user: afar.username, password: afar.password) == .internet(.mediaTools))
    #expect(relay.access(user: usual.username, password: usual.password) == .kind(.mediaTools))
    // Not a kind with the mark, nor the mark alone.
    #expect(relay.access(user: "nothing" + LocalRelay.internetMark, password: afar.password) == nil)
    #expect(relay.access(user: LocalRelay.internetMark, password: afar.password) == nil)
    // Nothing on this device goes around the relay for it, where every connection is checked.
    #expect(usual.environment["no_proxy"] == "localhost,127.0.0.1,::1")
    #expect(afar.environment["no_proxy"] == nil && afar.environment["NO_PROXY"] == nil)
    #expect(afar.environment["https_proxy"] == afar.proxyURL.absoluteString)
    #expect(afar.ytdlpArguments == ["--proxy", afar.proxyURL.absoluteString])
  }

  /// yt-dlp and FFmpeg for a video from afar: refused in numbers before connecting, and for a name once it's clear where the
  /// connection went, which is also how a redirect to such a place ends, since each redirect is a connection of its own.
  @Test func theToolsFromAfarReachOnlyTheInternet() async throws {
    let (_, relay) = RelayTests.relay()
    defer { relay.stop() }
    let echo = try await LoopbackServer.echo()
    defer { echo.stop() }
    let user = TrafficKind.mediaTools.rawValue + LocalRelay.internetMark
    for host in [RouteHost.address(NumericAddress("127.0.0.1")!), .address(NumericAddress("::ffff:127.0.0.1")!), .name("localhost")] {
      await #expect(throws: ProxyError.refused, "\(host)") { _ = try await Self.socks(relay, user: user, to: host, port: echo.port) }
    }
    // What the person asks for on the server itself goes where it goes, as before.
    let usual = try await Self.socks(relay, user: TrafficKind.mediaTools.rawValue, to: .address(NumericAddress("127.0.0.1")!), port: echo.port)
    defer { usual.close() }
    try await usual.send(Data("here".utf8))
    #expect(try await usual.receive(exactly: 4) == Data("here".utf8))
  }
}
