import Foundation
import Synchronization
import Testing

@testable import DownloadKit

/// Whole downloads from the test's own servers: good ones, and ones that ignore ranges, cut off, stall, change their file,
/// lie, are busy, lead where links may not go, or expire.
@Suite("Downloads", .serialized, .timeLimit(.minutes(5)))
struct EngineTests {
  // MARK: Servers that behave

  @Test func aGoodServerGivesTheFileOverSeveralConnections() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 24 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/big.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      // Slow enough per connection that more of them help.
      response.delay = .milliseconds(4)
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/big.bin"))
    #expect(status.state == .done)
    #expect(status.error == nil)
    #expect(status.size == size)
    #expect(status.received == size)
    #expect(status.name == "big.bin")
    #expect(status.warnings.isEmpty)
    #expect(status.canContinue)
    #expect(status.check.result == .nothingToCheck)
    #expect(status.check.message != nil)
    let file = try #require(status.file)
    #expect(file.lastPathComponent == "big.bin")
    #expect(file.deletingLastPathComponent().path == rig.scratch.downloads.path)
    #expect(try Data(contentsOf: file) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/big.bin" }
    // Each further connection asks for its own part, and only of the same file.
    #expect(parts.contains { ($0.range?.first ?? 0) > 0 && $0["if-range"] == "\"v1\"" })
    #expect(parts.allSatisfy { $0["accept-encoding"] == "identity" && $0["cookie"] == nil && $0["authorization"] == nil })
    #if os(macOS)
    let quarantine = try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
    #expect(quarantine?["LSQuarantineAgentName"] as? String == "Swirl")
    #endif
  }

  @Test(arguments: [0, 1, 65_537] as [Int64])
  func filesOfAFewBytes(_ size: Int64) async throws {
    let rig = try await Rig()
    defer { rig.close() }
    rig.server.route("files.example") { request in
      guard request.path == "/small.bin" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size)
    }
    let status = try await rig.download(try rig.request("http://files.example/small.bin"))
    #expect(status.state == .done)
    #expect(status.size == size)
    #expect(status.progress == 1)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
  }

  @Test func aSlowServerStillGivesAllOfIt() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 4 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/slow.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.chunk = 16 << 10
      response.delay = .milliseconds(5)
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/slow.bin"))
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    #expect(rig.server.requests(to: "files.example").contains { ($0.range?.first ?? 0) > 0 })
  }

  @Test func aDownloadsOwnSpeedLimitHolds() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 2 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/limited.bin" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size)
    }
    var request = try rig.request("http://files.example/limited.bin")
    request.speedLimit = 1 << 20
    let start = ContinuousClock.now
    let status = try await rig.download(request)
    #expect(status.state == .done)
    // The apps show the download's own limit as it has it.
    #expect(status.speedLimit == 1 << 20)
    // A second's worth comes at once, the rest at the limit. Slower machines only take longer.
    #expect(ContinuousClock.now - start >= .milliseconds(800))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
  }

  // MARK: Destinations that aren't this device

  /// A file far larger than this Mac could keep goes to a stream destination, which checks every byte and keeps none.
  @Test func aFileOf100GBGoesToAStreamWithoutTheDisk() async throws {
    let streams = TestStreams(keeps: false)
    let rig = try await Rig { $0.streams = streams }
    defer { rig.close() }
    let size: Int64 = 100 << 30
    rig.server.route("files.example") { request in
      guard request.path == "/huge.iso" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(4)
      return response
    }
    let request = DownloadRequest(url: try #require(URL(string: "http://files.example/huge.iso")), destination: .stream("Films"), looksForChecksumFile: false)
    try await rig.engine.add(request)
    try await rig.engine.waitFor(request.id) { $0.received >= 8 << 20 }
    let running = try #require(await rig.engine.status(of: request.id))
    #expect(running.size == size)
    #expect(running.place == "Cloud › Films")
    #expect(running.file == nil)
    await rig.engine.pause(request.id)
    try await rig.engine.waitFor(request.id) { $0.state == .paused }
    let stream = try #require(streams.opened.first)
    #expect(stream.name == "huge.iso")
    #expect(stream.count >= 8 << 20)
    #expect(!stream.isWrong)
    // Several connections, each loading close to where the stream is.
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/huge.iso" }
    #expect(parts.contains { ($0.range?.first ?? 0) > 0 })
    #expect(parts.allSatisfy { ($0.range?.first ?? 0) < 64 << 20 })
    // This destination can't go on with a file later, so what it got is given up there. Nothing was written here.
    #expect(stream.isCancelled)
    #expect(!stream.isFinished)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.scratch.downloads.path).isEmpty)
  }

  @Test func aStreamGetsTheFileInOrderAndChecked() async throws {
    let streams = TestStreams(keeps: true)
    let rig = try await Rig { $0.streams = streams }
    defer { rig.close() }
    let size: Int64 = 6 << 20
    let content = TestServer.content(Int(size))
    rig.server.route("files.example") { request in
      guard request.path == "/backup.tar" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(2)
      return response
    }
    let digest = DownloadDigest(.sha256, DigestHasher.hash(content, .sha256), from: .byHand)
    let request = DownloadRequest(
      url: try #require(URL(string: "http://files.example/backup.tar")), destination: .stream("Backups"), digests: [digest], looksForChecksumFile: false)
    let status = try await rig.download(request)
    #expect(status.state == .done)
    #expect(status.check == DownloadCheck(.matched, algorithm: .sha256, origin: .byHand))
    #expect(status.place == "Cloud › Backups")
    #expect(status.file == nil)
    let stream = try #require(streams.opened.last)
    #expect(stream.isFinished)
    #expect(!stream.isCancelled)
    #expect(stream.data == content)
  }

  @Test func aStreamThatDoesntAddUpIsGivenUp() async throws {
    let streams = TestStreams(keeps: true)
    let rig = try await Rig { $0.streams = streams }
    defer { rig.close() }
    rig.server.route("files.example") { request in
      guard request.path == "/backup.tar" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: 1 << 20)
    }
    let wrong = DownloadDigest(.sha256, Data(repeating: 1, count: 32), from: .byHand)
    let request = DownloadRequest(
      url: try #require(URL(string: "http://files.example/backup.tar")), destination: .stream("Backups"), digests: [wrong], looksForChecksumFile: false)
    let status = try await rig.download(request)
    #expect(status.state == .failed)
    #expect(status.error == .checksum(.sha256))
    let stream = try #require(streams.opened.last)
    #expect(stream.isCancelled)
    #expect(!stream.isFinished)
  }

  // MARK: Servers that can't or won't send parts

  /// SFTP and FTP come through the app's own sources. Their files are loaded like a web server's, over several connections.
  @Test func aServerThatIsntAWebServerGoesThroughItsSource() async throws {
    let reads = Count()
    let size: Int64 = 8 << 20
    let rig = try await Rig { $0.sources = ["sftp": TestSource(size: size, reads: reads)] }
    defer { rig.close() }
    let request = DownloadRequest(url: try #require(URL(string: "sftp://host.example/home/file.bin")), destination: .folder(rig.scratch.downloads))
    let status = try await rig.download(request)
    #expect(status.state == .done)
    #expect(status.name == "file.bin")
    #expect(status.canContinue)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    #expect(reads.current > 1)
  }

  /// An SFTP or FTP mirror that a stranger names, such as in a Metalink file, may not lead into the same network either.
  @Test func aMirrorThatIsntAWebServerMayNotLeadNearby() async throws {
    let reads = Count()
    let rig = try await Rig(names: ["nas.example": ["192.168.1.20"]]) { $0.sources = ["sftp": TestSource(size: 1 << 20, reads: reads)] }
    defer { rig.close() }
    rig.server.route("files.example") { _ in TestServer.Response(status: 404) }
    let status = try await rig.download(try rig.request("http://files.example/file.bin", mirrors: ["sftp://nas.example/home/file.bin"]))
    #expect(status.state == .failed)
    // Whichever place was asked first, the one nearby never was.
    #expect(reads.current == 0)
    #expect(status.sources.first { $0.host == "nas.example" }?.problem == .localAddress(host: "nas.example"))
  }

  @Test func aServerThatIgnoresRangesSendsTheWholeFile() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 3 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/whole.bin" else { return TestServer.Response(status: 404) }
      return TestServer.Response(body: .generated(0..<size, TestServer.byte))
    }
    let status = try await rig.download(try rig.request("http://files.example/whole.bin"))
    #expect(status.state == .done)
    #expect(!status.canContinue)
    #expect(status.warnings == [.cannotContinue])
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    #expect(rig.server.requests(to: "files.example").filter { $0.path == "/whole.bin" }.count == 1)
  }

  @Test func aServerThatCantContinueIsAskedAgainFromTheStart() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 3 << 20
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/whole.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.Response(body: .generated(0..<size, TestServer.byte))
      if asked.next() == 1 { response.cutAfter = 1 << 20 }
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/whole.bin"))
    #expect(status.state == .done)
    #expect(status.warnings.contains(.cannotContinue))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/whole.bin" }
    #expect(parts.count == 2)
    // Nothing shows it's the same file, so nothing is asked for but all of it.
    #expect(parts.last?["range"] == nil)
    #expect(parts.allSatisfy { $0["if-range"] == nil })
  }

  @Test func aFirstAnswerThatStartsElsewhereMeansTheWholeFile() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 2 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/odd.bin" else { return TestServer.Response(status: 404) }
      guard request.range != nil else { return TestServer.Response(body: .generated(0..<size, TestServer.byte)) }
      return TestServer.Response(
        status: 206, headers: ["Content-Range": "bytes 100-\(size - 1)/\(size)", "ETag": "\"v1\""], body: .generated(100..<size, TestServer.byte))
    }
    let status = try await rig.download(try rig.request("http://files.example/odd.bin"))
    #expect(status.state == .done)
    #expect(status.warnings == [.cannotContinue])
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/odd.bin" }
    #expect(parts.count == 2)
    #expect(parts.last?["range"] == nil)
  }

  @Test func laterPartsThatStartElsewhereAreRefused() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 12 << 20
    rig.server.route("files.example") { request in
      guard request.path == "/odd.bin" else { return TestServer.Response(status: 404) }
      if let range = request.range, range.first > 0 {
        // Whatever part was asked for, the start of the file comes.
        return TestServer.Response(
          status: 206, headers: ["Content-Range": "bytes 0-\(size - 1)/\(size)", "ETag": "\"v1\""], body: .generated(0..<size, TestServer.byte))
      }
      var response = TestServer.file(request, size: size)
      // Slow enough that other connections are worth it everywhere.
      response.delay = .milliseconds(20)
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/odd.bin"))
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/odd.bin" }
    #expect(parts.contains { ($0.range?.first ?? 0) > 0 })
    // After two parts that didn't fit, the rest came in a whole answer, with what was there already passed over. After one, the
    // first connection may have brought it all.
    if parts.count(where: { ($0.range?.first ?? 0) > 0 }) >= 2 {
      #expect(parts.dropFirst().contains { $0["range"] == nil })
      #expect((status.sources.first?.errors ?? 0) >= 2)
    }
  }

  // MARK: Servers that break off, stall or change

  @Test func aConnectionThatBreaksGoesOnWhereItStopped() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 4 << 20
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/cut.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      if asked.next() == 1 { response.cutAfter = 1 << 20 }
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/cut.bin"))
    #expect(status.state == .done)
    #expect(!status.warnings.contains(.startedOver))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/cut.bin" }
    #expect(parts.count >= 2)
    #expect(parts.dropFirst().allSatisfy { ($0.range?.first ?? 0) > 0 && $0["if-range"] == "\"v1\"" })
    // Nothing was loaded twice but what was on its way when the connection broke, of which Linux keeps more.
    #expect(rig.server.bytesServed(by: "files.example") <= size + (2 << 20))
  }

  /// Whoever reads slowly holds the server, and gets every byte once and in order. Where holding a request sends it again, as
  /// on Android and Linux, the same bytes came twice.
  @Test func aSlowReaderGetsEveryByteOnce() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 12 << 20
    rig.server.route("files.example") { TestServer.file($0, size: size) }
    let client = WebClient(network: rig.server.network())
    let connection = client.makeConnection()
    defer { connection.close() }
    let answer = try await client.send(WebClient.Request(url: try #require(URL(string: "http://files.example/slow.bin"))), on: connection)
    var data = Data(), pauses = 0
    while let chunk = try await answer.exchange.next() {
      data.append(chunk)
      // Long enough that far more than what may wait would have come.
      if data.count > (pauses + 1) * (3 << 20) {
        pauses += 1
        try await Task.sleep(for: .milliseconds(700))
      }
    }
    #expect(pauses >= 2)
    #expect(data == TestServer.content(Int(size)))
    #expect(rig.server.requests(to: "files.example").count == 1)
  }

  /// A slow download is seen to move long before a megabyte came.
  @Test func aSlowDownloadShowsWhatArrived() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    rig.server.route("files.example") { request in
      var response = TestServer.file(request, size: 8 << 20)
      response.delay = .milliseconds(200)
      return response
    }
    let request = try rig.request("http://files.example/crawling.bin")
    try await rig.engine.add(request)
    try await rig.engine.waitFor(request.id) { $0.received > 0 && $0.received < 1 << 20 }
    await rig.engine.remove(request.id)
  }

  @Test func aConnectionThatStallsStartsAgainWhereItWas() async throws {
    var timing = DownloadEngine.Timing.quick
    timing.stall = .seconds(1)
    let rig = try await Rig(timing: timing)
    defer { rig.close() }
    let size: Int64 = 512 << 10
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/stall.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      if asked.next() == 1 { response.stallAfter = 256 << 10 }
      return response
    }
    let status = try await rig.download(try rig.request("http://files.example/stall.bin"))
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/stall.bin" }
    #expect(parts.count == 2)
    #expect(parts.last?.range?.first == 256 << 10)
    #expect(status.sources.first?.errors == 1)
  }

  /// Connections over a network that's gone stay quiet until they time out. When the app says the network changed, they
  /// start again at once, where they were, and that isn't held against the server.
  @Test func aNetworkChangeStartsQuietConnectionsAgain() async throws {
    var timing = DownloadEngine.Timing.quick
    timing.stall = .seconds(60)
    let rig = try await Rig(timing: timing)
    defer { rig.close() }
    let size: Int64 = 512 << 10
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/moving.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      if asked.next() == 1 { response.stallAfter = 128 << 10 }
      return response
    }
    let request = try rig.request("http://files.example/moving.bin")
    try await rig.engine.add(request)
    let engine = rig.engine
    let finished = Task { try await engine.finished(request.id) }
    // Only a connection that's been quiet for a moment counts as one over the old network.
    for _ in 0..<100 where asked.current < 2 {
      try await Task.sleep(for: .milliseconds(300))
      await engine.networkChanged(isAvailable: true)
    }
    let status = try await finished.value
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    #expect(status.sources.first?.errors == 0)
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/moving.bin" }
    #expect(parts.count == 2)
    #expect(parts.last?.range?.first == 128 << 10)
  }

  /// Told once, right after a connection's last bytes, as when the device goes straight from Wi-Fi to mobile data: it's
  /// quiet for less than a second then, so it doesn't count as one over the old network yet. It's watched instead, and the
  /// download goes on within a few seconds, not after its timeout of ten minutes.
  @Test func aNetworkChangeToldOnceGoesOnWithinSeconds() async throws {
    var timing = DownloadEngine.Timing.quick
    timing.stall = .seconds(600)
    let rig = try await Rig(timing: timing)
    defer { rig.close() }
    let size: Int64 = 512 << 10
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/moved.bin" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      if asked.next() == 1 { response.stallAfter = 128 << 10 }
      return response
    }
    let request = try rig.request("http://files.example/moved.bin")
    try await rig.engine.add(request)
    let engine = rig.engine
    let finished = Task { try await engine.finished(request.id) }
    // The last bytes are on their way, and nothing comes after them.
    while rig.server.bytesServed(by: "files.example") < 128 << 10 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: .milliseconds(200))
    let changed = ContinuousClock.now
    await engine.networkChanged(isAvailable: true)
    while asked.current < 2, ContinuousClock.now - changed < .seconds(10) { try await Task.sleep(for: .milliseconds(20)) }
    let waited = ContinuousClock.now - changed
    #expect(asked.current >= 2)
    // The engine's own wait is a second and the stall timeout is ten minutes, so this only has to tell those two apart.
    #expect(waited < .seconds(5), "It went on after \(waited)")
    let status = try await finished.value
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    #expect(status.sources.first?.errors == 0)
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/moved.bin" }
    #expect(parts.last?.range?.first == 128 << 10)
  }

  @Test func aFileThatChangesOnTheServerStartsOver() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 4 << 20
    let newer: @Sendable (Int64) -> UInt8 = { TestServer.byte($0 &+ 7) }
    let asked = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/report.bin" else { return TestServer.Response(status: 404) }
      guard asked.next() > 1 else {
        var response = TestServer.file(request, size: size)
        response.cutAfter = 1 << 20
        return response
      }
      // By then it's another file, a little longer.
      return TestServer.file(request, size: size + 1_000, etag: "\"v2\"", byte: newer)
    }
    let status = try await rig.download(try rig.request("http://files.example/report.bin"))
    #expect(status.state == .done)
    #expect(status.size == size + 1_000)
    #expect(status.warnings.contains(.startedOver))
    #expect(try rig.content(of: status) == TestServer.content(Int(size) + 1_000, newer))
  }

  @Test func aBusyServerGetsOneConnectionFromThenOn() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 12 << 20
    let refused = Count()
    rig.server.route("files.example") { request in
      guard request.path == "/first.bin" || request.path == "/second.bin" else { return TestServer.Response(status: 404) }
      if request.path == "/first.bin", (request.range?.first ?? 0) > 0, refused.next() == 1 {
        return TestServer.Response(status: 429, headers: ["Retry-After": "0"])
      }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(4)
      return response
    }
    let first = try await rig.download(try rig.request("http://files.example/first.bin"))
    #expect(first.state == .done)
    #expect(refused.current >= 1)
    #expect(try rig.content(of: first) == TestServer.content(Int(size)))
    // The next download from that server, while the app runs, asks it with one connection only.
    let second = try await rig.download(try rig.request("http://files.example/second.bin"))
    #expect(second.state == .done)
    let parts = rig.server.requests(to: "files.example").filter { $0.path == "/second.bin" }
    #expect(parts.count == 1)
    #expect(parts.first?.range?.first == 0)
  }

  // MARK: Mirrors

  /// A Metalink file names two places with hashes of each part. One of them sends wrong bytes: its parts fail their check,
  /// it's left, and the rest comes from the other.
  @Test func aMirrorThatSendsWrongPartsIsLeft() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 16 << 20
    let content = TestServer.content(Int(size))
    let length = 1 << 20
    let hashes = stride(from: 0, to: content.count, by: length).map { DigestHasher.hash(content[$0..<min($0 + length, content.count)], .sha256) }
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <metalink xmlns="urn:ietf:params:xml:ns:metalink">
        <file name="tool.iso">
          <size>\(size)</size>
          <hash type="sha-256">\(hex(DigestHasher.hash(content, .sha256)))</hash>
          <pieces length="\(length)" type="sha-256">\(hashes.map { "<hash>\(hex($0))</hash>" }.joined())</pieces>
          <url priority="1">http://files.example/tool.iso</url>
          <url priority="2">http://mirror.example/tool.iso</url>
        </file>
      </metalink>
      """
    let file = try #require(try Metalink(Data(xml.utf8)).files.first)
    #expect(file.pieces?.hashes.count == 16)
    let request = try #require(file.request(into: .folder(rig.scratch.downloads)))
    rig.server.route("files.example") { request in
      guard request.path == "/tool.iso" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(4)
      return response
    }
    rig.server.route("mirror.example") { request in
      guard request.path == "/tool.iso" else { return TestServer.Response(status: 404) }
      // Every byte it sends is wrong.
      return TestServer.file(request, size: size, etag: "\"m1\"", byte: { TestServer.byte($0) ^ 0xFF })
    }
    let status = try await rig.download(request)
    #expect(status.state == .done)
    #expect(status.check == DownloadCheck(.matched, algorithm: .sha256, origin: .metalink))
    #expect(status.warnings.contains(.sourceDropped(host: "mirror.example")))
    #expect(status.sources.map(\.host) == ["files.example", "mirror.example"])
    #expect(status.sources.last?.state == .dropped)
    #expect(rig.server.requests(to: "mirror.example").contains { $0.path == "/tool.iso" })
    #expect(try rig.content(of: status) == content)
  }

  /// Without hashes of parts, only the whole file's checksum shows something's wrong. Then what the mirror sent is loaded
  /// from the address the person gave once more, and compared.
  @Test func aMirrorThatLiesIsFoundByTheChecksum() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 8 << 20
    let content = TestServer.content(Int(size))
    rig.server.route("files.example") { request in
      guard request.path == "/tool.iso" else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(4)
      return response
    }
    rig.server.route("mirror.example") { request in
      guard request.path == "/tool.iso" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size, etag: "\"m1\"", byte: { TestServer.byte($0) ^ 0xFF })
    }
    let digest = DownloadDigest(.sha256, DigestHasher.hash(content, .sha256), from: .byHand)
    let request = try rig.request("http://files.example/tool.iso", mirrors: ["http://mirror.example/tool.iso"], digests: [digest])
    let status = try await rig.download(request)
    #expect(status.state == .done)
    #expect(status.check == DownloadCheck(.matched, algorithm: .sha256, origin: .byHand))
    #expect(status.warnings.contains(.sourceDropped(host: "mirror.example")))
    #expect(try rig.content(of: status) == content)
  }

  // MARK: Checksums from elsewhere

  @Test func aChecksumPublishedNextToTheFileIsChecked() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 2 << 20
    let content = TestServer.content(Int(size))
    let sums = "\(hex(DigestHasher.hash(Data("other".utf8), .sha256)))  other.zip\n\(hex(DigestHasher.hash(content, .sha256)))  tool.zip\n"
    rig.server.route("files.example") { request in
      switch request.path {
      case "/dl/tool.zip": TestServer.file(request, size: size)
      case "/dl/SHA256SUMS": TestServer.Response(body: .data(Data(sums.utf8)))
      default: TestServer.Response(status: 404)
      }
    }
    var request = try rig.request("http://files.example/dl/tool.zip")
    request.looksForChecksumFile = true
    let status = try await rig.download(request)
    #expect(status.state == .done)
    #expect(status.check == DownloadCheck(.matched, algorithm: .sha256, origin: .checksumFile))
    #expect(rig.server.requests(to: "files.example").contains { $0.path == "/dl/tool.zip.sha256" })
  }

  @Test func aFileThatDoesntMatchItsPublishedChecksumFails() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let sums = "\(String(repeating: "ab", count: 32))  tool.zip\n"
    rig.server.route("files.example") { request in
      switch request.path {
      case "/dl/tool.zip": TestServer.file(request, size: 1 << 20)
      case "/dl/tool.zip.sha256": TestServer.Response(body: .data(Data(sums.utf8)))
      default: TestServer.Response(status: 404)
      }
    }
    var request = try rig.request("http://files.example/dl/tool.zip")
    request.looksForChecksumFile = true
    let status = try await rig.download(request)
    #expect(status.state == .failed)
    #expect(status.error == .checksum(.sha256))
  }

  @Test func aChecksumTheServerSendsIsChecked() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 2 << 20
    let digest = DigestHasher.hash(TestServer.content(Int(size)), .sha256)
    rig.server.route("files.example") { request in
      guard request.path == "/tool.zip" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size, headers: ["Repr-Digest": "sha-256=:\(digest.base64EncodedString()):"])
    }
    let status = try await rig.download(try rig.request("http://files.example/tool.zip"))
    #expect(status.state == .done)
    #expect(status.check == DownloadCheck(.matched, algorithm: .sha256, origin: .server))
  }

  // MARK: Where links lead

  @Test(arguments: [
    ("http://127.0.0.1:8080/secret", DownloadError.localAddress(host: "127.0.0.1")),
    ("http://intranet.example/secret", DownloadError.localAddress(host: "intranet.example")),
    ("http://198.51.100.77/secret", DownloadError.localAddress(host: "198.51.100.77")),
    ("http://[::1]/secret", DownloadError.localAddress(host: "::1")),
    ("http://router/", DownloadError.localAddress(host: "router")),
    ("http://files2.example:25/", DownloadError.blockedPort(25)),
    ("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567", DownloadError.unsupported(scheme: "magnet")),
  ])
  func redirectsWhereLinksMayNotLead(_ target: String, _ expected: DownloadError) async throws {
    let rig = try await Rig(names: ["intranet.example": ["10.0.0.5"]])
    defer { rig.close() }
    rig.server.route("files.example") { _ in TestServer.Response(status: 302, headers: ["Location": target]) }
    let status = try await rig.download(try rig.request("http://files.example/go"))
    #expect(status.state == .failed)
    #expect(status.error == expected)
    // Nothing was asked of the place it led to, and the server wasn't asked again.
    #expect(rig.server.requests(to: "files.example").count == 1)
    #expect(rig.server.requests(to: "intranet.example").isEmpty)
    #expect(rig.server.requests(to: "127.0.0.1").isEmpty)
  }

  @Test func whatThePersonTypedMayBeNearbyButLinksFromOutsideMayNotLeadThere() async throws {
    let rig = try await Rig(names: ["nas.example": ["192.168.1.20"]])
    defer { rig.close() }
    rig.server.route("nas.example") { request in
      guard request.path == "/file.bin" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: 1 << 20)
    }
    rig.server.route("files.example") { _ in TestServer.Response(status: 302, headers: ["Location": "http://nas.example/file.bin"]) }
    var typed = try rig.request("http://nas.example/file.bin")
    typed.allowsLocalAddresses = true
    let nearby = try await rig.download(typed)
    #expect(nearby.state == .done)
    #expect(try rig.content(of: nearby) == TestServer.content(1 << 20))
    // A public address the person typed still may not lead into the same network.
    var outside = try rig.request("http://files.example/go")
    outside.allowsLocalAddresses = true
    let refused = try await rig.download(outside)
    #expect(refused.state == .failed)
    #expect(refused.error == .localAddress(host: "nas.example"))
    #expect(rig.server.requests(to: "nas.example").count == 1)
  }

  @Test func signInsStayWithTheirOwnServer() async throws {
    let signIn = DownloadSignIn(user: "ann", password: "pw", cookies: "session=abc", headers: ["X-Token": "secret"])
    let rig = try await Rig { $0.signIns = TestSignIns(given: signIn) }
    defer { rig.close() }
    let size: Int64 = 1 << 20
    let basic = "Basic " + Data("ann:pw".utf8).base64EncodedString()
    rig.server.route("files.example") { request in
      guard request.path == "/private.bin" else { return TestServer.Response(status: 404) }
      guard request["authorization"] == basic else { return TestServer.Response(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"files\""]) }
      return TestServer.Response(status: 302, headers: ["Location": "http://cdn.example/private.bin"])
    }
    rig.server.route("cdn.example") { request in
      guard request.path == "/private.bin" else { return TestServer.Response(status: 404) }
      return TestServer.file(request, size: size)
    }
    let status = try await rig.download(try rig.request("http://files.example/private.bin"))
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let own = rig.server.requests(to: "files.example")
    #expect(own.contains { $0["authorization"] == basic && $0["cookie"] == "session=abc" && $0["x-token"] == "secret" })
    // Where its server sent the download on, none of it goes.
    let elsewhere = rig.server.requests(to: "cdn.example")
    #expect(!elsewhere.isEmpty)
    #expect(elsewhere.allSatisfy { $0["authorization"] == nil && $0["cookie"] == nil && $0["x-token"] == nil })
  }

  // MARK: Pauses, the app ending, and links that expire

  @Test func aPausedDownloadGoesOnWhereItWas() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 24 << 20
    rig.route(slowFile: "/paused.bin", size: size)
    let request = try rig.request("http://files.example/paused.bin")
    try await rig.engine.add(request)
    try await rig.engine.waitFor(request.id) { $0.received >= 1 << 20 }
    await rig.engine.pause(request.id)
    try await rig.engine.waitFor(request.id) { $0.state == .paused }
    let paused = try #require(await rig.engine.status(of: request.id))
    #expect(paused.received >= 1 << 20)
    #expect(paused.received < size)
    #expect(paused.canContinue)
    #expect(paused.file?.lastPathComponent == "paused.bin.part")
    let before = rig.server.requests(to: "files.example").count
    await rig.engine.resume(request.id)
    let status = try await rig.engine.finished(request.id)
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let after = rig.server.requests(to: "files.example").dropFirst(before)
    #expect(after.contains { ($0.range?.first ?? 0) > 0 && $0["if-range"] == "\"v1\"" })
    #expect(!after.contains { $0.range?.first == 0 })
  }

  @Test func aDownloadGoesOnAfterTheAppEnds() async throws {
    let rig = try await Rig()
    defer { rig.close() }
    let size: Int64 = 24 << 20
    rig.route(slowFile: "/kept.bin", size: size)
    let request = try rig.request("http://files.example/kept.bin")
    try await rig.engine.add(request)
    try await rig.engine.waitFor(request.id) { $0.received >= 1 << 20 }
    await rig.engine.shutdown()
    // As after the app ended, also by a crash: all that's known is what was saved.
    let again = DownloadEngine(configuration: rig.configuration)
    await again.restore()
    let restored = try #require(await again.all.first)
    #expect(restored.id == request.id)
    #expect(restored.received >= 1 << 20)
    let status = try await again.finished(request.id)
    #expect(status.state == .done)
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
  }

  @Test func anExpiredLinkIsRenewedAndGoesOnWithTheSameFile() async throws {
    let renewals = Count()
    let rig = try await Rig { configuration in
      configuration.renewLink = { _, old in
        renewals.next()
        return old.absoluteString.hasSuffix("?token=1") ? URL(string: "http://files.example/file.bin?token=2") : nil
      }
    }
    defer { rig.close() }
    let size: Int64 = 4 << 20
    let served = Count()
    rig.server.route("files.example") { request in
      switch request.path {
      case "/file.bin?token=1":
        // The link works once, and has expired by the time the connection breaks.
        guard served.next() == 1 else { return TestServer.Response(status: 403) }
        var response = TestServer.file(request, size: size)
        response.cutAfter = 1 << 20
        return response
      case "/file.bin?token=2":
        return TestServer.file(request, size: size)
      default:
        return TestServer.Response(status: 404)
      }
    }
    let status = try await rig.download(try rig.request("http://files.example/file.bin?token=1"))
    #expect(status.state == .done)
    #expect(renewals.current == 1)
    #expect(status.url.absoluteString == "http://files.example/file.bin?token=2")
    #expect(!status.warnings.contains(.startedOver))
    #expect(try rig.content(of: status) == TestServer.content(Int(size)))
    let renewed = rig.server.requests(to: "files.example").filter { $0.path == "/file.bin?token=2" }
    #expect(!renewed.isEmpty)
    #expect(renewed.allSatisfy { ($0.range?.first ?? 0) > 0 && $0["if-range"] == "\"v1\"" })
  }

  @Test func aRenewedLinkToAnotherFileStartsOver() async throws {
    let rig = try await Rig { configuration in
      configuration.renewLink = { _, _ in URL(string: "http://files.example/file.bin?token=2") }
    }
    defer { rig.close() }
    let size: Int64 = 4 << 20
    let other: @Sendable (Int64) -> UInt8 = { TestServer.byte($0) &+ 1 }
    let served = Count()
    rig.server.route("files.example") { request in
      switch request.path {
      case "/file.bin?token=1":
        guard served.next() == 1 else { return TestServer.Response(status: 403) }
        var response = TestServer.file(request, size: size)
        response.cutAfter = 1 << 20
        return response
      case "/file.bin?token=2":
        return TestServer.file(request, size: size, etag: "\"v2\"", byte: other)
      default:
        return TestServer.Response(status: 404)
      }
    }
    let status = try await rig.download(try rig.request("http://files.example/file.bin?token=1"))
    #expect(status.state == .done)
    #expect(status.warnings.contains(.startedOver))
    #expect(try rig.content(of: status) == TestServer.content(Int(size), other))
  }
}

// MARK: The test's own parts

/// A server, a folder and an engine for one test.
private struct Rig {
  let server: TestServer
  let scratch: Scratch
  let configuration: DownloadEngine.Configuration
  let engine: DownloadEngine

  init(
    names: [String: [String]] = [:], timing: DownloadEngine.Timing = .quick, _ configure: (inout DownloadEngine.Configuration) -> Void = { _ in }
  ) async throws {
    server = try await TestServer.start()
    scratch = try Scratch()
    var configuration = DownloadEngine.Configuration(folder: scratch.state)
    configuration.network = server.network(names: names)
    configuration.timing = timing
    configure(&configuration)
    self.configuration = configuration
    engine = DownloadEngine(configuration: configuration)
  }

  /// A download into the test's folder. It only looks for checksum files where a test wants it to.
  func request(_ link: String, mirrors: [String] = [], digests: [DownloadDigest] = []) throws -> DownloadRequest {
    DownloadRequest(
      url: try #require(URL(string: link)), mirrors: try mirrors.map { DownloadMirror(try #require(URL(string: $0))) }, destination: .folder(scratch.downloads),
      digests: digests, looksForChecksumFile: false)
  }

  /// Adds a download, and waits until it's done or failed.
  func download(_ request: DownloadRequest) async throws -> DownloadStatus {
    try await engine.add(request)
    return try await engine.finished(request.id)
  }

  func content(of status: DownloadStatus) throws -> Data { try Data(contentsOf: try #require(status.file)) }

  /// A file at "files.example" that each connection gets at about 3 MB a second, so that a test can stop it halfway.
  func route(slowFile path: String, size: Int64) {
    server.route("files.example") { request in
      guard request.path == path else { return TestServer.Response(status: 404) }
      var response = TestServer.file(request, size: size)
      response.delay = .milliseconds(20)
      return response
    }
  }

  func close() {
    server.stop()
    scratch.remove()
  }
}

/// A destination that isn't this device, such as cloud storage. It keeps small files in memory; for large ones, it compares
/// each byte with the test file's and only counts them.
private final class TestStreams: DownloadStreams {
  let keeps: Bool
  private let streams = Mutex<[TestStream]>([])

  init(keeps: Bool) { self.keeps = keeps }

  var opened: [TestStream] { streams.withLock { $0 } }

  func open(_ place: String, name: String, size: Int64?, type: String?, resuming: Data?) async throws -> any DownloadStream {
    let stream = TestStream(name: name, keeps: keeps)
    streams.withLock { $0.append(stream) }
    return stream
  }

  func fetcher(for place: String) -> (any DownloadFetcher)? { nil }

  func describe(_ place: String) -> String? { "Cloud › \(place)" }
}

private final class TestStream: DownloadStream {
  private struct State {
    var data = Data()
    var count: Int64 = 0
    var isWrong = false
    var isFinished = false
    var isCancelled = false
  }
  let name: String
  let keeps: Bool
  private let state = Mutex(State())

  init(name: String, keeps: Bool) {
    self.name = name
    self.keeps = keeps
  }

  var start: Int64 { 0 }

  func write(_ data: Data) async throws {
    let keeps = keeps
    state.withLock { state in
      if keeps {
        state.data.append(data)
      } else if data != Data((state.count..<state.count + Int64(data.count)).map(TestServer.byte)) {
        state.isWrong = true
      }
      state.count += Int64(data.count)
    }
  }

  func finish() async throws { state.withLock { $0.isFinished = true } }
  func cancel() async { state.withLock { $0.isCancelled = true } }
  func checkpoint() async -> Data? { nil }

  var data: Data { state.withLock { $0.data } }
  var count: Int64 { state.withLock { $0.count } }
  var isWrong: Bool { state.withLock { $0.isWrong } }
  var isFinished: Bool { state.withLock { $0.isFinished } }
  var isCancelled: Bool { state.withLock { $0.isCancelled } }
}

private struct TestSignIns: DownloadSignIns {
  var given: DownloadSignIn
  func signIn(for download: DownloadID) async -> DownloadSignIn? { given }
}

/// A server that isn't a web server, such as SFTP through CloudStorage, with the test file. It reads a little slowly, so
/// that more connections help.
private struct TestSource: DownloadSource {
  let size: Int64
  let reads: Count

  func describe(_ url: URL) async throws -> DownloadSourceFile {
    DownloadSourceFile(size: size, fingerprint: "1700000000-\(size)", name: "file.bin", readsFromAnywhere: true)
  }

  func read(_ url: URL, from offset: Int64, count: Int64?, fingerprint: String?, into deliver: @escaping @Sendable (Data) async throws -> Bool) async throws {
    reads.next()
    guard fingerprint == "1700000000-\(size)" else { throw DownloadError.changed }
    let end = count.map { min(offset + $0, size) } ?? size
    var position = offset
    while position < end {
      let length = min(Int64(64 << 10), end - position)
      guard try await deliver(Data((position..<position + length).map(TestServer.byte))) else { return }
      position += length
      try await Task.sleep(for: .milliseconds(4))
    }
  }

  var connectionsPerServer: Int { 4 }
}

private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
