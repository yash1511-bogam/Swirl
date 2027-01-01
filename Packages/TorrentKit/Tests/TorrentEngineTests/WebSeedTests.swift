import DownloadKit
import Foundation
import Synchronization
import Testing

@testable import TorrentCore
@testable import TorrentEngine

/// Web seeds (BEP 19 and BEP 17) against servers in the test: a torrent arrives from them alone, together with a peer, and
/// at a destination that isn't this Mac, and servers that lie, stall, lead to this device or send too much are dealt with.
@Suite("Web seeds", .serialized)
struct WebSeedTests {
  /// Short waits, so that a test of a server that stalls takes seconds.
  static let quick = WebSeedTiming(
    stall: .seconds(1), deadline: .seconds(30), firstRetry: .milliseconds(200), longestRetry: .seconds(3_600), idle: .milliseconds(100),
    routeWait: .milliseconds(100), tuning: .seconds(2))

  /// A torrent of folders, names that need care in an address, an empty file and, in hybrid torrents, padding between files.
  struct Fixture {
    let workspace = LoopbackTransferTests.Workspace()
    let server: WebSeedServer
    let content: URL
    let torrent: Data
    let metainfo: Metainfo
    /// The torrent's files by their path, as a server has them: "Web Album/CD 1/…".
    let files: [String: Data]

    static let names = ["CD 1/01 – Ünïcode #1?.bin": 300_000, "notes & more+.txt": 12_345, "empty.txt": 0, "big.raw": 1_500_000]

    init(format: TorrentCreator.Format = .hybrid, webSeeds: [String], scripts: [String] = []) async throws {
      // Their own names here: `self` can't be used before everything in it is set.
      let folder = workspace, running = try await WebSeedServer.start()
      server = running
      var isReady = false
      defer {
        if !isReady {
          running.stop()
          folder.cleanup()
        }
      }
      content = workspace.seedDirectory.appending(path: "Web Album")
      var generator = SystemRandomNumberGenerator()
      for (name, size) in Self.names {
        let url = content.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<size).map { _ in UInt8.random(in: 0...255, using: &generator) }).write(to: url)
      }
      var options = TorrentCreator.Options()
      options.format = format
      options.pieceLength = 32 * 1024
      options.webSeeds = webSeeds
      var made = try TorrentCreator().create(from: content, options: options)
      if !scripts.isEmpty {
        // BEP 17's key sits beside the info dictionary, so the info hash stays the same.
        guard case .dictionary(var root) = try Bencode.decode(made) else { throw CancellationError() }
        root[Data("httpseeds".utf8)] = .list(scripts.map(BencodeValue.string))
        made = Bencode.encode(.dictionary(root))
      }
      torrent = made
      metainfo = try Metainfo(data: made)
      var files: [String: Data] = [:]
      for file in metainfo.info.files where !file.isPadding {
        files[([metainfo.info.name] + file.path).joined(separator: "/")] = try Data(contentsOf: content.appending(path: file.path.joined(separator: "/")))
      }
      self.files = files
      isReady = true
    }

    /// Every byte of the torrent in order, with zeros for padding, as a script reads them.
    var pieceSpace: Data {
      var space = Data()
      for file in metainfo.info.files {
        space.append(file.isPadding ? Data(count: Int(file.length)) : files[([metainfo.info.name] + file.path).joined(separator: "/")] ?? Data())
      }
      return space
    }

    /// A server with the torrent's files under `/pub/`.
    func serveFiles(_ host: String, delay: Duration = .zero, chunk: Int = 64 << 10, lacking: Set<String> = [], change: (@Sendable (Data) -> Data)? = nil) {
      let files = files
      server.route(host) { request in
        guard request.name.hasPrefix("/pub/") else { return WebSeedServer.Response(status: 404) }
        let name = String(request.name.dropFirst(5))
        guard !lacking.contains(name), let data = files[name] else { return WebSeedServer.Response(status: 404) }
        var response = WebSeedServer.file(request, data)
        if let change { response.body = change(response.body) }
        response.delay = delay
        response.chunk = chunk
        return response
      }
    }

    func leecher() async -> TorrentSession {
      let session = workspace.session("leech", directory: workspace.leechDirectory, encryption: .prefer)
      session.useWebSeedWay(WebSeedWay(network: server.network(), timing: WebSeedTests.quick))
      await session.start()
      return session
    }

    /// The files arrived as they are.
    func check(in folder: URL) throws {
      for (name, data) in files { #expect(try Data(contentsOf: folder.appending(path: name)) == data, "\(name) differs") }
    }

    func cleanup() {
      server.stop()
      workspace.cleanup()
    }
  }

  static func status(_ session: TorrentSession, _ id: TorrentID, host: String) async -> WebSeedStatus? {
    await session.details(for: id)?.webSeeds.first { $0.host == host }
  }

  @Test(arguments: [TorrentCreator.Format.v1, .v2, .hybrid]) func downloadsFromWebSeedsAlone(_ format: TorrentCreator.Format) async throws {
    let fixture = try await Fixture(format: format, webSeeds: ["http://seed.example/pub/"])
    defer { fixture.cleanup() }
    fixture.serveFiles("seed.example")
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: fixture.torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)
    let seed = try #require(await Self.status(session, id, host: "seed.example"))
    #expect(seed.downloaded > 0 && seed.origin == .torrent && seed.kind == .files)
    let asked = fixture.server.requests(to: "seed.example")
    // Parts of files, never the empty one, never padding, and nothing that signs in.
    #expect(!asked.isEmpty && asked.allSatisfy { $0["range"] != nil })
    #expect(!asked.contains { $0.name.hasSuffix("empty.txt") || $0.name.contains(".pad") })
    #expect(asked.allSatisfy { $0["cookie"] == nil && $0["authorization"] == nil && $0["referer"] == nil })
    #expect(asked.contains { $0.path.contains("/pub/Web%20Album/CD%201/01%20%E2%80%93%20") && $0.path.contains("%231%3F.bin") })
    await session.shutdown()
  }

  @Test func togetherWithAPeer() async throws {
    // The web server lacks one file, which can only come from the peer.
    let fixture = try await Fixture(webSeeds: ["http://seed.example/pub/"])
    defer { fixture.cleanup() }
    fixture.serveFiles("seed.example", lacking: ["Web Album/notes & more+.txt"])
    let seeder = fixture.workspace.session("seed", directory: fixture.workspace.seedDirectory, encryption: .prefer)
    seeder.useWebSeedWay(WebSeedWay(network: fixture.server.network(), timing: Self.quick))
    defer { Task { await seeder.shutdown() } }
    await seeder.start()
    let id = try await seeder.add(torrentFile: fixture.torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    // Slowly, so that the web seed has its share.
    await seeder.setLimits(id, download: nil, upload: 16_000)
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    _ = try await session.add(torrentFile: fixture.torrent)
    await session.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)
    let seed = try #require(await Self.status(session, id, host: "seed.example"))
    #expect(seed.downloaded > 0 && seed.state != .failed)
    #expect(fixture.server.requests(to: "seed.example").contains { $0.name.hasSuffix("notes & more+.txt") })
    await session.shutdown()
    await seeder.shutdown()
  }

  @Test func straightToTheCloud() async throws {
    let fixture = try await Fixture(webSeeds: ["http://seed.example/pub/"])
    defer { fixture.cleanup() }
    fixture.serveFiles("seed.example")
    let destination = DestinationTests.Destination()
    let session = fixture.workspace.session("leech", directory: fixture.workspace.leechDirectory, encryption: .prefer)
    defer { Task { await session.shutdown() } }
    session.useWebSeedWay(WebSeedWay(network: fixture.server.network(), timing: Self.quick))
    session.setDestinations { name in
      guard name == "my cloud" else { return .unavailable(message: "The connection was removed.") }
      return .ready(destination) { _ in false }
    }
    await session.start()
    let id = try await session.add(torrentFile: fixture.torrent, options: DestinationTests.added())
    _ = try await DestinationTests.wait(session, id) { $0.isComplete }
    let arrived = destination.state.withLock { $0.files }
    for (name, data) in fixture.files { #expect(arrived[name] == data, "\(name) differs") }
    // Nothing was kept on this Mac.
    #expect((try? FileManager.default.subpathsOfDirectory(atPath: fixture.workspace.leechDirectory.path)) ?? [] == [])
    await session.shutdown()
  }

  /// Servers that lie, lead to this device, send too much, are busy for an hour or go quiet: the torrent still arrives,
  /// from the one that's honest and slow, and each of the others ends where it should.
  @Test func hostileServers() async throws {
    let hosts = ["liar", "local", "flood", "busy", "stall", "seed"]
    let fixture = try await Fixture(webSeeds: hosts.map { "http://\($0).example/pub/" })
    defer { fixture.cleanup() }
    fixture.serveFiles("seed.example", delay: .milliseconds(20), chunk: 16 << 10)
    fixture.serveFiles("liar.example") { Data($0.map { $0 ^ 0x5A }) }
    fixture.server.route("local.example") { _ in WebSeedServer.Response(status: 302, headers: ["Location": "http://127.0.0.1/pub/x"]) }
    let files = fixture.files
    fixture.server.route("flood.example") { request in
      guard let data = files[String(request.name.dropFirst(5))] else { return WebSeedServer.Response(status: 404) }
      // The part that was asked for, and then much more.
      var response = WebSeedServer.file(request, data)
      response.body += Data(count: 100_000)
      return response
    }
    fixture.server.route("busy.example") { _ in WebSeedServer.Response(status: 503, headers: ["Retry-After": "3600"]) }
    fixture.server.route("stall.example") { request in
      guard let data = files[String(request.name.dropFirst(5))] else { return WebSeedServer.Response(status: 404) }
      var response = WebSeedServer.file(request, data)
      response.stallAfter = 1_000
      return response
    }
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: fixture.torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)

    let liar = try #require(await Self.status(session, id, host: "liar.example"))
    #expect(liar.state == .failed && liar.message == WebSeedProblem.wrongData.message)
    let local = try #require(await Self.status(session, id, host: "local.example"))
    #expect(local.state == .failed && local.message == WebSeedProblem.server(.localAddress(host: "127.0.0.1")).message)
    #expect(fixture.server.requests(to: "127.0.0.1").isEmpty)
    let flood = try #require(await Self.status(session, id, host: "flood.example"))
    #expect(flood.state == .failed && flood.message == WebSeedProblem.server(.tooMuch).message)
    let busy = try #require(await Self.status(session, id, host: "busy.example"))
    #expect(busy.state == .waiting && (busy.retryDate ?? .distantPast) > Date().addingTimeInterval(1_800))
    let stall = try #require(await Self.status(session, id, host: "stall.example"))
    #expect(stall.state != .failed)
    // What failed stays failed after a restart, and the person can let it try again.
    await session.setWebSeedEnabled(id, url: "http://liar.example/pub/", enabled: false)
    await session.setWebSeedEnabled(id, url: "http://liar.example/pub/", enabled: true)
    #expect(await Self.status(session, id, host: "liar.example")?.state != .failed)
    await session.shutdown()
  }

  /// BEP 17: a script that's asked for pieces by the info hash, and says in the body of a 503 how long to wait.
  @Test func scriptsHandOutPieces() async throws {
    let fixture = try await Fixture(format: .v1, webSeeds: [], scripts: ["http://script.example/seed.php"])
    defer { fixture.cleanup() }
    let space = fixture.pieceSpace, info = fixture.metainfo.info
    let busy = Tally()
    fixture.server.route("script.example") { request in
      let query = request.query
      guard request.name == "/seed.php", query["info_hash"] == info.infoHashes.v1, let text = query["piece"].flatMap({ String(data: $0, encoding: .ascii) }),
        let piece = Int(text), piece >= 0, piece < info.pieceCount
      else { return WebSeedServer.Response(status: 404) }
      if busy.next() == 1 { return WebSeedServer.Response(status: 503, body: Data("1".utf8)) }
      let start = piece * info.pieceLength, data = Data(space[start..<min(start + info.pieceLength, space.count)])
      guard let ranges = query["ranges"].flatMap({ String(data: $0, encoding: .ascii) }) else { return WebSeedServer.Response(body: data) }
      var body = Data()
      for range in ranges.split(separator: ",") {
        let bounds = range.split(separator: "-").compactMap { Int($0) }
        guard bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < data.count else { return WebSeedServer.Response(status: 400) }
        body += data[bounds[0]...bounds[1]]
      }
      return WebSeedServer.Response(body: body)
    }
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    let id = try await session.add(torrentFile: fixture.torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)
    let script = try #require(await Self.status(session, id, host: "script.example"))
    #expect(script.kind == .script && script.downloaded > 0)
    #expect(busy.current > 1)
    await session.shutdown()
  }

  @Test func addedRemovedAndTurnedOff() async throws {
    let fixture = try await Fixture(webSeeds: [])
    defer { fixture.cleanup() }
    fixture.serveFiles("seed.example")
    let session = await fixture.leecher()
    defer { Task { await session.shutdown() } }
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(torrentFile: fixture.torrent, options: options)
    await #expect(throws: WebSeedError.notAnAddress) { try await session.addWebSeed(id, url: "ftp://seed.example/pub/") }
    try await session.addWebSeed(id, url: "http://seed.example/pub/")
    try await session.addWebSeed(id, url: "http://other.example/pub/")
    await session.removeWebSeed(id, url: "http://other.example/pub/")
    #expect(await session.details(for: id)?.webSeeds.map(\.url) == ["http://seed.example/pub/"])
    #expect(await Self.status(session, id, host: "seed.example")?.origin == .person)
    await session.setWebSeedsEnabled(id, enabled: false)
    #expect(await session.details(for: id)?.webSeedsAreOff == true)
    #expect(await Self.status(session, id, host: "seed.example")?.state == .off)
    await session.setWebSeedsEnabled(id, enabled: true)
    await session.resume([id])
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    try fixture.check(in: fixture.workspace.leechDirectory)
    await session.shutdown()
  }
}

/// A number that the test's handlers count with, since they run on the server's threads.
final class Tally: Sendable {
  private let value = Mutex(0)

  @discardableResult
  func next() -> Int {
    value.withLock { value in
      value += 1
      return value
    }
  }

  var current: Int { value.withLock { $0 } }
}
