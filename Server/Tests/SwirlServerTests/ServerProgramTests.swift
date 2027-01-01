// Swirl Server's program builds on Linux only (Glibc, the engine's Linux part), and so do its tests.
#if os(Linux)
import Foundation
import CLinux
import Glibc
import Testing

@testable import ServerCore
@testable import SwirlServer

private let defaults = ServerDefaults(data: "/srv/swirl-test", downloads: "/srv/swirl-test/downloads", cache: "/srv/swirl-test/cache")

/// Two people, streaming with one conversion at a time, and a name that must never show on the status address.
private func makeSettings(_ extra: String = "") throws -> ServerSettings {
  let text = """
    [server]
    stop-within = 2
    [streaming]
    listen = ["127.0.0.1:8472"]
    address = "http://nas.local:8472/"
    conversions = 1
    [[users]]
    name = "annabelle"
    [users.settings]
    uploadLimit = 10
    [[users]]
    name = "bartholomew"
    """ + extra
  return try ServerSettings.read(Data(text.utf8), file: "server.toml", defaults: defaults)
}

/// A supervisor whose engines were never started: everything it says then, without a process.
private func makeSupervisor(_ settings: ServerSettings) -> Supervisor {
  Supervisor(settings: settings, starts: [:], executable: "/nonexistent/swirl-server", environment: [])
}

/// The program as people and services use it, without starting an engine: what wrong use of it ends with, what an
/// engine reads at its start, and what the server answers while no engine runs.
@Suite("Swirl Server's program", .serialized, .timeLimit(.minutes(1)))
struct ServerProgramTests {
  /// systemd and scripts read the exit codes: 64 for a wrong command line, 78 for settings that can't be used, 0 for help.
  @MainActor @Test func endsWrongUseWithItsCode() async {
    #expect(await Commands.main(["--help"]) == 0)
    #expect(await Commands.main(["--config"]) == 64)
    #expect(await Commands.main(["frobnicate"]) == 64)
    #expect(await Commands.main(["check", "--frobnicate"]) == 64)
    #expect(await Commands.main(["restore"]) == 64)
    // A file that was named but isn't there is never replaced by the defaults.
    let missing = FileManager.default.temporaryDirectory.appending(path: "swirl-\(UUID().uuidString)/server.toml").path
    #expect(await Commands.main(["check", "--config", missing]) == 78)
    #expect(await Commands.main(["restore", "1.0", "--config", missing]) == 78)
  }

  /// Everything after `connections` is swirl's own, also --help, --version and --config, which swirl connections takes.
  @MainActor @Test func passesConnectionsOnAsTheyAre() {
    #expect(Commands.request(["connections", "--help"]) == .command("connections", config: nil, rest: ["--help"]))
    #expect(Commands.request(["connections", "add", "s3", "--version", "-h"]) == .command("connections", config: nil, rest: ["add", "s3", "--version", "-h"]))
    #expect(
      Commands.request(["--config", "/etc/swirl/a.toml", "connections", "list", "--config", "/b.toml"])
        == .command("connections", config: "/etc/swirl/a.toml", rest: ["list", "--config", "/b.toml"]))
    #expect(Commands.request(["connections"]) == .command("connections", config: nil, rest: []))
    // The others are as before.
    #expect(Commands.request(["check", "--help"]) == .help)
    #expect(Commands.request(["--version"]) == .command("version", config: nil, rest: []))
    #expect(Commands.request([]) == .command("run", config: nil, rest: []))
    #expect(Commands.request(["pair", "--user", "anna"]) == .command("pair", config: nil, rest: ["--user", "anna"]))
    if case .wrong = Commands.request(["check", "--frobnicate"]) {} else { Issue.record("an unknown option is a mistake") }
  }

  /// What the server sends an engine at its start is what the engine reads. One it can't read ends it with 64, and then
  /// it's never started again.
  @MainActor @Test func engineReadsItsStartMessage() throws {
    let settings = try makeSettings(), user = settings.users[0], key = Data((0..<32).map { UInt8($0) })
    let message = Commands.startMessage(user, settings, memory: 96 << 20, key: key, journal: true)
    let start = try JSONDecoder().decode(EngineChild.Start.self, from: message)
    #expect(start.user == user.number && start.key == key && start.memory == 96 << 20 && start.journal)
    #expect(start.version == Version.number && start.logLevel == settings.logLevel.rawValue)
    #expect(start.options["dataDir"]?.value as? String == user.data)
    #expect(start.options["downloadDir"]?.value as? String == user.downloads)
    #expect(start.options["cacheDir"]?.value as? String == user.cache)
    #expect(start.options["deviceClass"]?.value as? String == "server")
    #expect(Set(start.settings.keys) == Set(user.settings.keys))
    #expect(start.settings["uploadLimit"]?.value as? Int == 10)
    // Without a key, a memory share or space, those are left out rather than made up.
    let plain = try JSONDecoder().decode(EngineChild.Start.self, from: Commands.startMessage(settings.users[1], settings, memory: nil, key: nil, journal: false))
    #expect(plain.key == nil && plain.memory == nil && plain.space == nil && plain.user == settings.users[1].number)
    // Each person's folders are their own.
    #expect(settings.users[0].data != settings.users[1].data && settings.users[0].cache != settings.users[1].cache)
  }

  /// The engines get nothing of the server's environment but what they need: a system's proxy would send their traffic
  /// around Swirl's own route.
  @MainActor @Test func givesEnginesOnlyWhatTheyNeed() {
    let allowed: Set<String> = ["PATH", "LANG", "TZ", "SSL_CERT_FILE", "SSL_CERT_DIR", "JOURNAL_STREAM"]
    let names = Commands.childEnvironment().map { String($0.prefix { $0 != "=" }) }
    #expect(Set(names).isSubset(of: allowed) && names.count == Set(names).count)
    #expect(names.contains("PATH") && Commands.childEnvironment().contains("LANG=C.UTF-8"))
  }

  /// The memory for what's on its way: a person's own amount stays theirs, the rest is shared, and nobody gets less than
  /// 32 MB, also when the server has too little for everyone.
  @Test func sharesMemory() throws {
    var settings = try makeSettings("\n[[users]]\nname = \"cleo\"\n")
    settings.memory = 512 << 20
    settings.users[2].memory = 128 << 20
    let shares = MemoryShare.split(settings)
    #expect(shares == [settings.users[0].number: 192 << 20, settings.users[1].number: 192 << 20, settings.users[2].number: 128 << 20])
    settings.memory = 100 << 20
    let short = MemoryShare.split(settings)
    #expect(short[settings.users[0].number] == 32 << 20 && short[settings.users[2].number] == 128 << 20)
  }

  /// Before any engine is ready, the status address says so, names nobody, and refuses what it doesn't serve.
  @Test func statusAddressBeforeTheEngines() async throws {
    let server = makeSupervisor(try makeSettings())
    let health = try await Self.served("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n", server)
    #expect(health.hasPrefix("HTTP/1.1 503 ") && health.hasSuffix("\r\n\r\nstarting\n"))
    let status = try await Self.served("GET /status HTTP/1.1\r\nHost: localhost\r\n\r\n", server)
    #expect(status.hasPrefix("HTTP/1.1 200 ") && status.contains("application/json"))
    let body = try #require(status.components(separatedBy: "\r\n\r\n").last)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
    #expect(object["users"] as? Int == 2 && object["running"] as? Int == 0 && object["failed"] as? Int == 0 && object["stopping"] as? Bool == false)
    let metrics = try await Self.served("GET /metrics HTTP/1.1\r\nHost: localhost\r\n\r\n", server)
    #expect(metrics.hasPrefix("HTTP/1.1 200 "))
    for answer in [health, status, metrics] { #expect(!answer.contains("annabelle") && !answer.contains("bartholomew") && !answer.contains("nas.local")) }
    #expect(try await Self.served("POST /health HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n", server).hasPrefix("HTTP/1.1 405 "))
    #expect(try await Self.served("GET /users HTTP/1.1\r\nHost: localhost\r\n\r\n", server).hasPrefix("HTTP/1.1 404 "))
    #expect(try await Self.served("GET /health HTTP/9.9\r\n\r\n", server).hasPrefix("HTTP/1.1 505 "))
  }

  /// A call to a person whose engine isn't running gets an answer that says so, at once, and never hangs: also for a
  /// person the server doesn't have.
  @Test func callsWithoutAnEngine() async throws {
    let server = makeSupervisor(try makeSettings())
    let answer = await server.call(user: 1, method: "torrent.list", arguments: Data("{}".utf8))
    #expect(answer == PersonEngine.notRunning)
    #expect(await server.call(user: 99, method: "torrent.list", arguments: Data("{}".utf8)) == PersonEngine.notRunning)
    #expect(await MainActor.run { EngineChild.errorCode(answer) } == "notRunning")
    #expect(await MainActor.run { EngineChild.errorCode(Data(#"{"ok":{"error":"none"}}"#.utf8)) } == nil)
    let engine = PersonEngine(number: 1, onEvent: { _, _, _ in }, onExit: { _, _ in })
    #expect(engine.phase == .stopped && engine.restarts == 0 && engine.uptime == nil && engine.problem == nil)
    #expect(await engine.call("torrent.list", Data("{}".utf8)) == PersonEngine.notRunning)
    #expect(await engine.numbers(within: .seconds(5)) == nil)
    #expect(await engine.ready(within: .seconds(5)) == "ended")
    // Nothing to signal: no process of anyone else's gets one.
    engine.signal(SIGKILL)
  }

  /// Playing from the server: a secret only for the engine's own address on the server, and whoever guesses wrong too
  /// often waits, while others go on.
  @Test func playingSecrets() async throws {
    let server = makeSupervisor(try makeSettings())
    #expect(await server.playAddress(user: 1, for: "http://example.com:8080/film.mkv") == nil)
    #expect(await server.playAddress(user: 1, for: "http://127.0.0.1/film.mkv") == nil)
    let address = try #require(await server.playAddress(user: 1, for: "http://127.0.0.1:43001/stream/abc/film.mkv"))
    #expect(address.hasPrefix("http://nas.local:8472/play/") && address.hasSuffix("/film.mkv"))
    let secret = try #require(address.split(separator: "/").dropLast().last.map(String.init))
    #expect(await server.open(secret, peer: "192.0.2.1")?.target == "http://127.0.0.1:43001/stream/abc/film.mkv")
    for _ in 0..<20 { #expect(await server.open("wrong-\(UUID().uuidString)", peer: "192.0.2.66") == nil) }
    #expect(await server.open(secret, peer: "192.0.2.66") == nil)
    #expect(await server.open(secret, peer: "192.0.2.1")?.user == 1)
  }

  /// At most the file's number of conversions at once, and 64 streams in all; each one that ends makes room again.
  @Test func limitsStreams() async throws {
    let server = makeSupervisor(try makeSettings())
    #expect(await server.beginStream(converting: true))
    #expect(await !server.beginStream(converting: true))
    await server.endStream(converting: true)
    #expect(await server.beginStream(converting: true))
    var streams = 1
    while await server.beginStream(converting: false) { streams += 1 }
    #expect(streams == 64)
    await server.endStream(converting: false)
    #expect(await server.beginStream(converting: false))
    // Ending more than began never goes below nothing.
    for _ in 0..<100 { await server.endStream(converting: true) }
    #expect(await server.beginStream(converting: true))
  }

  /// Stopping with no engine running ends at once, and from then on the server says that it's stopping.
  @Test func stopsWithoutEngines() async throws {
    let server = makeSupervisor(try makeSettings())
    await server.stop()
    #expect(await server.isStopping)
    let health = await server.health()
    #expect(!health.isHealthy && health.text == "stopping")
    let data = await server.status()
    let status = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(status["stopping"] as? Bool == true)
    // A second signal while stopping changes nothing that's done.
    await server.stop()
  }

  /// A file of the person's playlist beside the one that plays is found, but nothing that leaves its folder.
  @Test func keepsPlayingInsideTheFolder() throws {
    let target = try #require(URL(string: "http://127.0.0.1:43001/stream/abc/film.m3u8"))
    #expect(PlayServer.path(of: target, for: "") == "/stream/abc/film.m3u8")
    #expect(PlayServer.path(of: target, for: "part%201.ts") == "/stream/abc/part%201.ts")
    #expect(PlayServer.path(of: target, for: "low/part1.ts") == "/stream/abc/low/part1.ts")
    for tail in ["../secret", "a/../../b", "/etc/passwd", "a//b", "a\\b", "%2e%2e/x", "%2E%2E/x", "a%2fb", "a%5cb", "a%00b", String(repeating: "a", count: 1_025)] {
      #expect(PlayServer.path(of: target, for: tail) == nil, "\(tail.prefix(20))")
    }
    // Two dots inside a name are part of it; only a part that's "." or "..", or empty, or holds NUL, is refused.
    #expect(PlayServer.path(of: target, for: "Film..mkv") == "/stream/abc/Film..mkv")
    #expect(PlayServer.path(of: target, for: "low/Part..1..ts") == "/stream/abc/low/Part..1..ts")
    #expect(PlayServer.path(of: target, for: "...") == "/stream/abc/...")
    for tail in ["..", ".", "a/./b", "a/..", "./a", "a/", "a\u{0}b", "Film..mkv/../x"] {
      #expect(PlayServer.path(of: target, for: tail) == nil, "\(tail.prefix(20))")
    }
    let bare = try #require(URL(string: "http://127.0.0.1:43001"))
    #expect(PlayServer.path(of: bare, for: "part.ts") == "/part.ts")
  }

  /// A request written into one end of a socket pair, served as the status address's thread serves it, and the whole answer.
  private static func served(_ request: String, _ supervisor: Supervisor) async throws -> String {
    var pair: [Int32] = [-1, -1]
    let made = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair)
    try #require(made == 0)
    let (server, client) = (pair[0], pair[1])
    defer { close(client) }
    let bytes = Array(request.utf8)
    let sent = bytes.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
    if sent != bytes.count { close(server) }
    try #require(sent == bytes.count)
    // On a thread of its own, as the listener has it: it waits for the supervisor's answers there.
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let thread = Thread {
        StatusServer.serve(server, supervisor: supervisor)
        close(server)
        continuation.resume()
      }
      thread.start()
    }
    var answer = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = buffer.withUnsafeMutableBytes { read(client, $0.baseAddress, $0.count) }
      guard count > 0 else { break }
      answer.append(contentsOf: buffer[..<count])
    }
    return String(decoding: answer, as: UTF8.self)
  }
}
#endif
