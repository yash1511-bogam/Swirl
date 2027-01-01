import Foundation
import Network
import NetworkRoute
import Synchronization
import Testing
@testable import CloudStorage

/// Cloud traffic takes the route's way: straight there, through the relay, or not at all. While what the route needs isn't
/// there, it waits, and nothing goes another way meanwhile. Nothing here leaves this Mac: requests are answered by `RouteRecorder`,
/// and servers have names that don't exist.
@Suite("Cloud traffic and the route", .timeLimit(.minutes(1)))
struct CloudRouteTests {
  static let proxy = ProxyServer(kind: .socks5, host: "proxy.example", port: 1080, username: "me", password: "secret")

  /// A route that needs the VPN on a device whose networks nobody has reported yet: everything waits.
  static func waiting() -> NetworkRouter { NetworkRouter(rules: RouteRules(everything: .vpn), watchesNetworks: false) }

  static func way(_ router: NetworkRouter, _ relay: LocalRelay) -> HTTPClient.Way {
    HTTPClient.makeWay(router: router, relay: relay) { $0.protocolClasses = [RouteRecorder.self] }
  }

  static func get(_ url: URL, through way: HTTPClient.Way) async throws {
    _ = try await HTTPClient.$taskWay.withValue(way) {
      try await HTTPClient.send(attempts: 1, problem: { _ in nil }) { URLRequest(url: url) }
    }
  }

  @Test func turnedOffNothingIsSent() async throws {
    let router = NetworkRouter(rules: RouteRules(kinds: [.cloud: .off]), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let url = try #require(URL(string: "https://off.example/bucket/file"))
    await #expect(throws: CloudError.route(RouteOff.chosen.description, waits: false)) { try await Self.get(url, through: Self.way(router, relay)) }
    #expect(RouteRecorder.count(of: "off.example") == 0)
    #expect(relay.port == nil)
    #expect(!CloudError.route("", waits: false).isTemporary)
    #expect(CloudError.route("", waits: true).isTemporary)
  }

  /// However long it takes, nothing arrives while the VPN that's required isn't there, and then it goes.
  @Test func itWaitsForTheWayAndThenGoes() async throws {
    let router = Self.waiting()
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let url = try #require(URL(string: "https://waits.example/bucket/file"))
    let way = Self.way(router, relay)
    defer { way.sessions.invalidate() }
    let stopped = Task { try await Self.get(url, through: way) }
    let going = Task { try await Self.get(url, through: way) }
    try await Task.sleep(for: .milliseconds(300))
    #expect(RouteRecorder.count(of: "waits.example") == 0)
    stopped.cancel()
    await #expect(throws: CancellationError.self) { try await stopped.value }
    #expect(RouteRecorder.count(of: "waits.example") == 0)
    router.configure(RouteRules())
    try await going.value
    #expect(RouteRecorder.count(of: "waits.example") == 1)
  }

  /// Through a proxy, the sessions go through the relay, with no way around it, and keep what cloud traffic always has. A way
  /// that changed gets a session of its own.
  @Test func throughAProxyTheSessionsUseTheRelay() async throws {
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: Self.proxy), watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let way = HTTPClient.makeWay(router: router, relay: relay)
    defer { way.sessions.invalidate() }
    let url = try #require(URL(string: "https://bucket.example/file"))
    func session() async throws -> URLSession {
      var made: URLSession?
      let task = try await way.sessions.task(for: url) { (session: URLSession) -> URLSessionDataTask in
        made = session
        return session.dataTask(with: url)
      }
      task.cancel()
      return try #require(made)
    }
    let relayed = try await session()
    #expect(relay.port != nil)
    #expect(relayed.configuration.proxyConfigurations.count == 1)
    #expect(relayed.configuration.proxyConfigurations.first?.allowFailover == false)
    #expect(relayed.configuration.httpShouldSetCookies == false)
    #expect(relayed.configuration.timeoutIntervalForRequest == 60)
    router.configure(RouteRules())
    let direct = try await session()
    #expect(direct !== relayed)
    #expect(direct.configuration.proxyConfigurations.isEmpty)
  }

  /// FTP goes straight there only while the route says so. Otherwise curl, and the client of its own on iOS, get the relay as a
  /// SOCKS5 proxy that looks the name up itself.
  @Test func ftpGetsTheRelayUnlessItsDirect() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let direct = try await FTPWay.current(to: "ftp.example", router: router, relay: relay)
    #expect(direct.proxy == nil)
    #expect(relay.port == nil)
    router.configure(RouteRules(everything: .proxy, proxy: Self.proxy))
    let relayed = try await FTPWay.current(to: "ftp.example", router: router, relay: relay)
    let port = try #require(relay.port)
    let proxy = try #require(relayed.proxy)
    #expect(proxy.hasPrefix("socks5h://ftp:"))
    #expect(proxy.hasSuffix("@127.0.0.1:\(port)"))
    #expect(relayed != direct)
    // It has the relay's password, which is never in what's written about it.
    #expect(String(describing: relayed) == "relay")
    #expect(String(reflecting: relayed) == "relay")
    #expect(!Mirror(reflecting: relayed).children.contains { $0.label == "proxy" })
    // Traffic to this device itself never leaves it.
    #expect(try await FTPWay.current(to: "127.0.0.1", router: router, relay: relay).proxy == nil)
    router.configure(RouteRules(kinds: [.ftp: .off]))
    await #expect(throws: CloudError.route(RouteOff.chosen.description, waits: false)) {
      _ = try await FTPWay.current(to: "ftp.example", router: router, relay: relay)
    }
    let drive = FTPDrive(
      CloudAccount(provider: .ftp, name: "", values: [.host: "ftp.example", .username: "me", .password: "secret"]), router: router, relay: relay)
    await #expect(throws: CloudError.route(RouteOff.chosen.description, waits: false)) { _ = try await drive.list("") }
  }

  /// The SSH client of phones connects only once the route is ready, and not at all while it's off.
  @Test func sftpOnPhonesWaitsForTheRoute() async throws {
    let account = CloudAccount(provider: .sftp, name: "", values: [.host: "sftp.example", .username: "me", .password: "secret"])
    let off = NetworkRouter(rules: RouteRules(kinds: [.sftp: .off]), watchesNetworks: false)
    await #expect(throws: CloudError.route(RouteOff.chosen.description, waits: false)) { _ = try await SecureShell.start(account, router: off) }
    let waiting = Self.waiting()
    let attempt = Task { _ = try await SecureShell.start(account, router: waiting) }
    try await Task.sleep(for: .milliseconds(300))
    attempt.cancel()
    await #expect(throws: CancellationError.self) { try await attempt.value }
  }

  #if os(macOS)
  /// macOS's ssh goes by itself while the way is straight there, and otherwise through a ticket for the relay, which is never
  /// in its command line.
  @Test func macOSsSSHGetsATicketForTheRelay() async throws {
    let account = CloudAccount(provider: .sftp, name: "", values: [.host: "sftp.example", .port: "2222", .username: "me"])
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let direct = try await SSHSession.way(to: account, router: router, relay: relay)
    #expect(direct.ticket == nil)
    #expect(SSHSession.relayed(direct).options.isEmpty)
    #expect(SSHSession.relayed(direct).environment.isEmpty)
    router.configure(RouteRules(everything: .proxy, proxy: Self.proxy))
    let way = try await SSHSession.way(to: account, router: router, relay: relay)
    let ticket = try #require(way.ticket)
    let (options, environment) = SSHSession.relayed(way)
    let token = try #require(environment[RelayTicket.variable])
    #expect(options.contains { $0.hasPrefix("ProxyCommand=/bin/sh -c ") && $0.hasSuffix(" 127.0.0.1 \(ticket.port)'") })
    #expect(options.contains("CheckHostIP=no"))
    #expect(!options.joined().contains(token))
    router.configure(RouteRules(kinds: [.sftp: .off]))
    await #expect(throws: CloudError.route(RouteOff.chosen.description, waits: false)) {
      _ = try await SSHSession.way(to: account, router: router, relay: relay)
    }
  }

  /// ssh runs a ProxyCommand as `exec` and the command, in /bin/sh, with `%%` as `%`. Run that way, the relay's command hands
  /// its ticket over and then the bytes, to a server on this Mac.
  @Test func sshsProxyCommandReachesTheServer() async throws {
    let router = NetworkRouter(watchesNetworks: false)
    let relay = LocalRelay(router: router)
    defer { relay.stop() }
    let server = try #require(await CloudFuzz.Loopback.open())
    defer { server.close() }
    let ticket = try await relay.ticket(for: .sftp, to: "127.0.0.1", port: server.port)
    let option = try #require(ticket.sshOptions.last)
    let shell = Process(), input = Pipe()
    shell.executableURL = URL(filePath: "/bin/sh")
    shell.arguments = ["-c", "exec " + option.dropFirst("ProxyCommand=".count).replacingOccurrences(of: "%%", with: "%")]
    shell.environment = ["PATH": "/usr/bin:/bin"].merging(ticket.environment) { $1 }
    shell.standardInput = input
    shell.standardOutput = FileHandle.nullDevice
    shell.standardError = FileHandle.nullDevice
    // A shell that ended early must fail the test, not end the process that runs it.
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try shell.run()
    defer {
      try? input.fileHandleForWriting.close()
      if shell.isRunning { shell.terminate() }
    }
    let hello = Data("SSH-2.0-Test\r\n".utf8)
    try input.fileHandleForWriting.write(contentsOf: hello)
    let link = try #require(await server.accept(within: .seconds(20)))
    defer { link.close() }
    var received = Data()
    while received.count < hello.count, let more = await link.receive() { received += more }
    #expect(received == hello)
  }
  #endif
}

/// Answers every request inside the test with an empty success, and counts them by their server: what isn't counted never went
/// anywhere.
private final class RouteRecorder: URLProtocol {
  private static let hosts = Mutex<[String: Int]>([:])

  static func count(of host: String) -> Int { hosts.withLock { $0[host] ?? 0 } }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}
  override func startLoading() {
    guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    Self.hosts.withLock { $0[url.host() ?? "", default: 0] += 1 }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }
}
