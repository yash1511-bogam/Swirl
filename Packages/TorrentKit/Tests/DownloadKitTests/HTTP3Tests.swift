import Foundation
import NetworkRoute
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import DownloadKit

/// HTTP/3 is asked for where a server said it has it, the system has it, and the route lets QUIC go straight there; which
/// version a connection used is what the system's metrics say.
@Suite("HTTP/3", .timeLimit(.minutes(2)))
struct HTTP3Tests {
  private let url = URL(string: "https://files.example/big.iso")!

  @Test func whatServersSay() throws {
    let origin = try #require(WebOrigin(url))
    #expect(HTTP3Servers.http3(in: #"h3=":443"; ma=3600"#, for: origin) == 3_600)
    #expect(HTTP3Servers.http3(in: #"h2=":443", h3=":443""#, for: origin) == HTTP3Servers.usual)
    #expect(HTTP3Servers.http3(in: #"h3="files.example:443"; ma="60"; persist=1"#, for: origin) == 60)
    #expect(HTTP3Servers.http3(in: #"h3="FILES.example:443""#, for: origin) == HTTP3Servers.usual)
    // Another port or another server isn't where the system goes when it's asked for HTTP/3.
    #expect(HTTP3Servers.http3(in: #"h3=":8443""#, for: origin) == nil)
    #expect(HTTP3Servers.http3(in: #"h3="other.example:443""#, for: origin) == nil)
    #expect(HTTP3Servers.http3(in: "clear", for: origin) == nil)
    #expect(HTTP3Servers.http3(in: #"h2=":443""#, for: origin) == nil)
  }

  @Test(arguments: [
    "", "h3", "h3=", "h3=:443", #"h3=":443"#, #"=":443""#, #"h3=":99999""#, #"h3=":-1""#, #"h3=":""#, #"h3="\":443""#, ";;;,,,",
    #"h3=":443"; ma=-5"#, #"h3=":443"; ma=99999999999999999999"#, #"h3=":443"; ma=soon"#,
    String(repeating: #"h2=":1", "#, count: 40) + #"h3=":443""#, String(repeating: "x", count: 2_000) + #", h3=":443""#,
  ])
  func damagedOrHostileFields(_ field: String) throws {
    let origin = try #require(WebOrigin(url))
    #expect(HTTP3Servers.http3(in: field, for: origin) == nil)
  }

  @Test func whatIsKeptAndForHowLong() {
    let servers = HTTP3Servers()
    let now = Date()
    #expect(!servers.has(url, now: now))
    servers.note(#"h3=":443"; ma=60"#, from: url, now: now)
    #expect(servers.has(url, now: now))
    // The same server, whatever the path or the case of its name.
    #expect(servers.has(URL(string: "https://FILES.example/other/file.zip")!, now: now))
    #expect(!servers.has(URL(string: "https://files.example:8443/big.iso")!, now: now))
    #expect(!servers.has(url, now: now.addingTimeInterval(61)))
    // A new field replaces what the server said before, and an answer without one changes nothing.
    servers.note(#"h3=":443""#, from: url, now: now)
    servers.note(nil, from: url, now: now)
    #expect(servers.has(url, now: now))
    servers.note(#"h2=":443""#, from: url, now: now)
    #expect(!servers.has(url, now: now))
    servers.note(#"h3=":443""#, from: url, now: now)
    servers.note("clear", from: url, now: now)
    #expect(!servers.has(url, now: now))
    // A week at most, whatever the server says.
    servers.note(#"h3=":443"; ma=99999999"#, from: url, now: now)
    #expect(servers.has(url, now: now.addingTimeInterval(HTTP3Servers.longest - 1)))
    #expect(!servers.has(url, now: now.addingTimeInterval(HTTP3Servers.longest + 1)))
    // HTTP/3 is always encrypted, so an unencrypted server's word isn't kept.
    let plain = URL(string: "http://files.example/big.iso")!
    servers.note(#"h3=":80""#, from: plain, now: now)
    #expect(!servers.has(plain, now: now))
  }

  @Test func keptForAFewServersOnly() {
    let servers = HTTP3Servers()
    for index in 0..<(HTTP3Servers.limit + 40) { servers.note(#"h3=":443""#, from: URL(string: "https://s\(index).example/")!) }
    #expect(servers.count == HTTP3Servers.limit)
  }

  @Test func askedForOnlyWhereTheRouteGoesStraightThere() {
    let servers = HTTP3Servers()
    servers.note(#"h3=":443""#, from: url)
    let direct = RoutedDownloadNetwork(router: NetworkRouter(rules: RouteRules(everything: .direct), watchesNetworks: false))
    var request = URLRequest(url: url)
    servers.prepare(&request, for: url, host: "files.example", network: direct)
    #if canImport(Darwin)
    #expect(direct.allowsHTTP3(to: "files.example"))
    #expect(request.assumesHTTP3Capable)
    #else
    // FoundationNetworking has no HTTP/3.
    #expect(!direct.allowsHTTP3(to: "files.example"))
    #endif
    // Through the VPN, a proxy or nowhere, the way isn't direct, and the relay carries TCP only.
    for choice in [RouteChoice.vpn, .proxy, .off] {
      let network = RoutedDownloadNetwork(router: NetworkRouter(rules: RouteRules(everything: choice), watchesNetworks: false))
      #expect(!network.allowsHTTP3(to: "files.example"))
      var other = URLRequest(url: url)
      servers.prepare(&other, for: url, host: "files.example", network: network)
      #if canImport(Darwin)
      #expect(!other.assumesHTTP3Capable)
      #endif
    }
    // Only web downloads go direct here, so web seeds don't ask for it.
    let mixed = NetworkRouter(rules: RouteRules(everything: .off, kinds: [.webDownloads: .direct]), watchesNetworks: false)
    #expect(!RoutedDownloadNetwork(.webSeeds, router: mixed).allowsHTTP3(to: "files.example"))
    // A server that said nothing is asked the usual way first, and so is any server through a network that doesn't allow it.
    let quiet = URL(string: "https://quiet.example/file")!
    var first = URLRequest(url: quiet)
    servers.prepare(&first, for: quiet, host: "quiet.example", network: direct)
    var tested = URLRequest(url: url)
    servers.prepare(&tested, for: url, host: "files.example", network: NoHTTP3Network())
    #if canImport(Darwin)
    #expect(!first.assumesHTTP3Capable)
    #expect(!tested.assumesHTTP3Capable)
    #endif
  }

  @Test func versionNames() {
    #expect(HTTPVersion.name("h3") == "h3")
    #expect(HTTPVersion.name("h3-29") == "h3")
    #expect(HTTPVersion.name("H2") == "h2")
    #expect(HTTPVersion.name("http/1.1") == "http/1.1")
    #expect(HTTPVersion.name(" ") == nil)
    #expect(HTTPVersion.name(String(repeating: "h", count: 100)) == nil)
    #expect(HTTPVersion.name(nil) == nil)
  }

  /// The version comes from the system's metrics of the request, not from a guess: the test's server speaks HTTP/1.1.
  @Test func theVersionUsedIsWhatTheSystemSays() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    server.route("plain.example") { _ in TestServer.Response(status: 200, headers: ["Alt-Svc": #"h3=":443""#], body: .data(Data("hello".utf8))) }
    let servers = HTTP3Servers()
    let client = WebClient(network: server.network(), http3: servers)
    let (data, answer) = try await client.load(WebClient.Request(url: URL(string: "http://plain.example/file")!), limit: 1_024)
    #expect(data == Data("hello".utf8))
    #expect(answer.facts.alternatives == #"h3=":443""#)
    #if canImport(Darwin)
    // The system's metrics can come a moment after the body, later on a busy machine.
    for _ in 0..<250 where !answer.exchange.details.isKnown { try await Task.sleep(for: .milliseconds(20)) }
    #expect(answer.exchange.details.transport == "http/1.1")
    #else
    #expect(answer.exchange.details.transport == nil)
    #endif
    // HTTP/3 is always encrypted, so what an unencrypted server says about it isn't kept.
    #expect(servers.count == 0)
  }
}

/// A network that reaches nothing and never allows HTTP/3, as networks do unless they say otherwise.
private struct NoHTTP3Network: DownloadNetwork {
  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    FixedDownloadSession(URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil))
  }

  func addresses(of host: String) async throws -> [String]? { ["203.0.113.9"] }

  var connectsDirectly: Bool { true }
}
