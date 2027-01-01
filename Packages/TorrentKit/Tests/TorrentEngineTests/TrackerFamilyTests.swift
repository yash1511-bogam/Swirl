import Foundation
import Network
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// HTTP trackers over IPv4 and IPv6 each by itself (BEP 7): a tracker on this Mac's loopback for both kinds of address gets
/// one announcement over each, with a result of its own in the status; its answers are read strictly, within their limits;
/// and redirects go nowhere they shouldn't.
@Suite("HTTP trackers by kind of address", .timeLimit(.minutes(1)))
struct TrackerFamilyTests {
  /// An HTTP tracker on this Mac, on one port for IPv4 and IPv6, that answers the way it's told and remembers what it was
  /// asked and from where. An answer of nil says nothing and keeps the connection open.
  final class LoopbackTracker: Sendable {
    struct Asked: Sendable {
      var from: PeerAddress
      var target: String
      /// By name in small letters.
      var fields: [String: String]

      var path: String { String(target.prefix { $0 != "?" }) }
      var queryText: String { target.firstIndex(of: "?").map { String(target[target.index(after: $0)...]) } ?? "" }
      var query: [String: String] {
        var values: [String: String] = [:]
        for pair in queryText.split(separator: "&") {
          let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          values[String(parts[0])] = parts.count > 1 ? String(parts[1]) : ""
        }
        return values
      }
      /// The port it was asked on, from its Host field.
      var port: String { fields["host"].flatMap { $0.split(separator: ":").last.map(String.init) } ?? "" }
    }

    typealias Answer = @Sendable (Asked) -> Data?

    let port: UInt16
    private let listener: NWListener
    private let asked = Mutex<[Asked]>([])
    private let silent = Mutex<[NWConnection]>([])
    private let answer: Answer

    private init(listener: NWListener, port: UInt16, answer: @escaping Answer) {
      self.listener = listener
      self.port = port
      self.answer = answer
    }

    var requests: [Asked] { asked.withLock { $0 } }

    static func start(_ answer: @escaping Answer) async throws -> LoopbackTracker {
      // On every address of this Mac, so that 127.0.0.1 and ::1 both reach it.
      let listener = try NWListener(using: .tcp)
      let (ready, continuation) = AsyncStream<UInt16>.makeStream()
      listener.stateUpdateHandler = { [weak listener] state in
        if case .ready = state, let port = listener?.port { continuation.yield(port.rawValue) }
        if case .failed = state { continuation.finish() }
      }
      let holder = Locked<LoopbackTracker?>(nil)
      listener.newConnectionHandler = { connection in
        guard let tracker = holder.withLock({ $0 }) else { return connection.cancel() }
        tracker.serve(connection)
      }
      listener.start(queue: .global())
      guard let port = await ready.first(where: { _ in true }) else {
        listener.cancel()
        throw URLError(.cannotConnectToHost)
      }
      let tracker = LoopbackTracker(listener: listener, port: port, answer: answer)
      holder.withLock { $0 = tracker }
      return tracker
    }

    func stop() {
      listener.cancel()
      for connection in silent.withLock({ $0 }) { connection.cancel() }
    }

    private func serve(_ connection: NWConnection) {
      connection.start(queue: .global())
      read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
        var buffer = buffer
        if let data { buffer.append(data) }
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
          if isComplete || error != nil || buffer.count > 65_536 { connection.cancel() } else { read(connection, buffer) }
          return
        }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, first[0] == "GET", first[2] == "HTTP/1.1", let from = PeerAddress(endpoint: connection.endpoint) else {
          return connection.cancel()
        }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
          guard let colon = line.firstIndex(of: ":") else { continue }
          fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Asked(from: from, target: String(first[1]), fields: fields)
        asked.withLock { $0.append(request) }
        guard let reply = answer(request) else {
          silent.withLock { $0.append(connection) }
          return
        }
        connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
      }
    }
  }

  // MARK: Answers

  static func ok(_ body: Data, _ fields: String = "") -> Data {
    Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\n\(fields)\r\n".utf8) + body
  }

  static func redirect(_ location: String) -> Data { Data("HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\n\r\n".utf8) }

  static let ipv4Peers = [PeerAddress(host: "93.184.216.34", port: 6881), PeerAddress(host: "198.51.100.7", port: 6882)]
  static let ipv6Peers = [PeerAddress(host: "2a01:4f8::7", port: 6881)]

  /// What a tracker that keeps each kind of address by itself answers: peers of that kind, and the address it saw (BEP 24).
  static func answer(for from: PeerAddress) -> Data {
    let seen: [UInt8] = from.isIPv6 ? [UInt8](repeating: 0, count: 15) + [1] : [127, 0, 0, 1]
    var body = Data("d11:external ip\(seen.count):".utf8) + Data(seen) + Data("8:intervali1800e".utf8)
    if from.isIPv6 {
      body += Data("5:peers0:6:peers618:".utf8) + Data([0x2A, 0x01, 0x04, 0xF8] + [UInt8](repeating: 0, count: 11) + [7, 0x1A, 0xE1])
    } else {
      body += Data("5:peers12:".utf8) + Data([93, 184, 216, 34, 0x1A, 0xE1, 198, 51, 100, 7, 0x1A, 0xE2])
    }
    return body + Data("e".utf8)
  }

  static func request() -> AnnounceRequest {
    AnnounceRequest(
      infoHash: TrackerTests.hash(3), peerID: Data(repeating: 7, count: 20), port: 6881, uploaded: 0, downloaded: 0, left: 1, event: .started,
      numWant: 50, key: 99)
  }

  /// Packs with the system's gzip.
  static func gzip(_ data: Data) throws -> Data {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), packed = Pipe(), process = Process()
    try data.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    process.executableURL = URL(filePath: "/usr/bin/gzip")
    process.arguments = ["-c", file.path]
    process.standardOutput = packed
    try process.run()
    let result = packed.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return result
  }

  /// Loads from a tracker that always answers the same way, over IPv4.
  static func load(_ answer: Data?, timeout: Duration = .seconds(20)) async throws -> Data {
    let tracker = try await LoopbackTracker.start { _ in answer }
    defer { tracker.stop() }
    let request = TrackerHTTP.Request(url: URL(string: "http://localhost:\(tracker.port)/announce")!, family: .ipv4, timeout: timeout)
    return try await TrackerHTTP.load(request, factory: NetworkFactory())
  }

  static func failure(_ answer: Data?, timeout: Duration = .seconds(20)) async -> TrackerError? {
    do {
      _ = try await load(answer, timeout: timeout)
      return nil
    } catch {
      return error as? TrackerError
    }
  }

  // MARK: Each kind by itself

  /// Whether "localhost" is this machine over both kinds of address, which a container without IPv6 doesn't have. Such a
  /// machine can't take part in what needs both.
  static func hasBothLoopbacks() async -> Bool {
    let found = (try? await NetworkFactory().resolve("localhost", port: 1, traffic: .tracker)) ?? []
    return Set(found.map(\.family)) == Set(AddressFamily.allCases)
  }

  @Test func eachKindOfAddressGetsAnAnnouncementOfItsOwn() async throws {
    guard await Self.hasBothLoopbacks() else { return }
    let tracker = try await LoopbackTracker.start { asked in Self.ok(Self.answer(for: asked.from)) }
    defer { tracker.stop() }
    let client = HTTPTrackerClient(url: URL(string: "http://localhost:\(tracker.port)/announce?passkey=abc")!, network: SessionNetwork())
    #expect(await client.families() == [.ipv4, .ipv6])
    for family in AddressFamily.allCases {
      var request = Self.request()
      request.family = family
      let response = try await client.announce(request)
      #expect(response.family == family)
      #expect(response.peers == (family == .ipv4 ? Self.ipv4Peers : Self.ipv6Peers))
      #expect(response.externalAddress == (family == .ipv4 ? "127.0.0.1" : "::1"))
    }
    let asked = tracker.requests
    #expect(asked.map(\.from.host) == ["127.0.0.1", "::1"])
    for request in asked {
      // BEP 7: the connection's own address is the only hint. Others in the query would let anyone announce someone else.
      #expect(request.query["ipv4"] == nil && request.query["ipv6"] == nil && request.query["ip"] == nil)
      #expect(request.query["passkey"] == "abc")
      #expect(request.query["key"] == "00000063")
      #expect(request.query["port"] == "6881")
      #expect(request.query["event"] == "started")
      #expect(request.fields["host"] == "localhost:\(tracker.port)")
      #expect(request.fields["user-agent"] == TrackerHTTP.userAgent)
      #expect(request.fields["accept-encoding"] == "gzip")
      #expect(request.fields["authorization"] == nil)
    }
  }

  @Test func theTrackerStatusHasAResultForEachKind() async throws {
    guard await Self.hasBothLoopbacks() else { return }
    let tracker = try await LoopbackTracker.start { asked in Self.ok(Self.answer(for: asked.from)) }
    defer { tracker.stop() }
    let announcer = TrackerAnnouncer(tiers: [["http://localhost:\(tracker.port)/announce"]], network: SessionNetwork(), scheduler: TrackerScheduler())
    let found = Locked<[PeerAddress]>([])
    await TrackerTests.announce(announcer, TrackerTests.hash(1)) { peers in found.withLock { $0 += peers } }
    let status = try #require(await announcer.allStatuses.first)
    #expect(status.state == .working)
    #expect(status.families.map(\.family) == [.ipv4, .ipv6])
    #expect(status.families.map(\.state) == [.working, .working])
    #expect(status.families.map(\.peersReceived) == [2, 1])
    #expect(status.peersReceived == 3)
    #expect(Set(found.withLock { $0 }) == Set(Self.ipv4Peers + Self.ipv6Peers))
    #expect(tracker.requests.count == 2)
    #expect(Set(tracker.requests.map(\.from.family)) == [.ipv4, .ipv6])
  }

  /// The router forwards another port than the local one over IPv4 only, so each kind of address hears its own.
  @Test func eachKindOfAddressHearsItsOwnPort() async throws {
    guard await Self.hasBothLoopbacks() else { return }
    let tracker = try await LoopbackTracker.start { asked in Self.ok(Self.answer(for: asked.from)) }
    defer { tracker.stop() }
    let announcer = TrackerAnnouncer(tiers: [["http://localhost:\(tracker.port)/announce"]], network: SessionNetwork(), scheduler: TrackerScheduler())
    await announcer.announceDue(
      infoHash: TrackerTests.hash(6), peerID: Data(repeating: 7, count: 20), port: 41031, ipv6Port: 41030, uploaded: 0, downloaded: 0, left: 1,
      event: .started, numWant: 50, key: 99)
    let asked = tracker.requests
    #expect(Set(asked.map(\.from.family)) == [.ipv4, .ipv6])
    for request in asked { #expect(request.query["port"] == (request.from.family == .ipv4 ? "41031" : "41030")) }
  }

  /// Scrapes go once, over IPv4 first, like UDP trackers'.
  @Test func scrapesAskOnce() async throws {
    let hash = TrackerTests.hash(5)
    let tracker = try await LoopbackTracker.start { _ in
      Self.ok(Data("d5:filesd20:".utf8) + hash + Data("d8:completei4e10:downloadedi9e10:incompletei2eeee".utf8))
    }
    defer { tracker.stop() }
    let client = HTTPTrackerClient(url: URL(string: "http://localhost:\(tracker.port)/announce")!, network: SessionNetwork())
    let answer = try await client.scrape([hash])
    #expect(answer.counts[hash]?.seeders == 4)
    #expect(answer.counts[hash]?.leechers == 2)
    #expect(tracker.requests.map(\.path) == ["/scrape"])
    #expect(tracker.requests.map(\.from.family) == [.ipv4])
  }

  /// A login goes to the tracker in a header, never in the address, and not on to another server.
  @Test func aLoginOnlyGoesToItsOwnServer() async throws {
    let tracker = try await LoopbackTracker.start { asked in
      asked.path == "/announce" ? Self.redirect("http://127.0.0.1:\(asked.port)/other?\(asked.queryText)") : Self.ok(Self.answer(for: asked.from))
    }
    defer { tracker.stop() }
    let client = HTTPTrackerClient(url: URL(string: "http://name:secret@localhost:\(tracker.port)/announce")!, network: SessionNetwork())
    var request = Self.request()
    request.family = .ipv4
    _ = try await client.announce(request)
    let asked = tracker.requests
    #expect(asked.map(\.path) == ["/announce", "/other"])
    #expect(asked.first?.fields["authorization"] == "Basic " + Data("name:secret".utf8).base64EncodedString())
    #expect(asked.last?.fields["authorization"] == nil)
    #expect(!asked.contains { $0.target.contains("secret") })
  }

  @Test func onceWhereTheKindCantBeChosen() async {
    // An address in numbers has one kind, and without a session there's no route to choose by.
    #expect(await HTTPTrackerClient(url: URL(string: "http://127.0.0.1:1/announce")!, network: SessionNetwork()).families() == [nil])
    #expect(await HTTPTrackerClient(url: URL(string: "http://localhost:1/announce")!).families() == [nil])
    // A proxy looks the name up and connects by itself.
    let proxied = SessionNetwork(factory: NetworkFactory(policy: ThroughProxy()))
    #expect(await HTTPTrackerClient(url: URL(string: "http://localhost:1/announce")!, network: proxied).families() == [nil])
  }

  struct ThroughProxy: NetworkPolicy {
    struct Maker: PeerChannelMaker {
      var identity: String { "test proxy" }
      func channel(to address: PeerAddress, for request: NetworkRequest) throws -> any PeerChannel { throw NetworkRefusal.unsupported }
    }

    func decide(_ request: NetworkRequest) -> NetworkDecision { .proxied(Maker()) }
  }

  @Test func onlyKindsThatReachBeyondTheHomeCount() {
    var state = NetworkState()
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: nil) == [.ipv4, .ipv6])
    state.outgoing = [.ipv4: "192.168.1.20", .ipv6: "fd12:3456::20"]
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: nil) == [.ipv4])
    state.outgoing[.ipv6] = "fe80::20"
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: nil) == [.ipv4])
    state.outgoing[.ipv6] = "2a02:8070::20"
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: nil) == [.ipv4, .ipv6])
    // Bound to a VPN with IPv4 only, the IPv6 of the Wi-Fi doesn't count.
    state.addresses = [LocalAddress(interface: "utun4", host: "10.8.0.2"), LocalAddress(interface: "en0", host: "2a02:8070::20")]
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: NetworkInterface(name: "utun4", index: 20, kind: .other)) == [.ipv4])
    #expect(TrackerHTTP.deviceFamilies(state, boundTo: NetworkInterface(name: "en0", index: 4, kind: .wifi)) == [.ipv6])
  }

  // MARK: Requests

  @Test func theRequestIsPlainHTTP11() throws {
    let target = try TrackerHTTP.Target(URL(string: "https://tracker.example:8443/a/announce?passkey=x%20y&info_hash=%12")!)
    #expect(target.isSecure && target.port == 8443 && target.host == "tracker.example")
    #expect(target.authority == "tracker.example:8443")
    #expect(target.path == "/a/announce?passkey=x%20y&info_hash=%12")
    let head = TrackerHTTP.requestHead(target, fields: TrackerHTTP.fields(userAgent: "Swirl/1.0", authorization: "Basic eA=="))
    #expect(
      String(decoding: head, as: UTF8.self)
        == "GET /a/announce?passkey=x%20y&info_hash=%12 HTTP/1.1\r\nHost: tracker.example:8443\r\nUser-Agent: Swirl/1.0\r\n"
        + "Accept-Encoding: gzip\r\nConnection: close\r\nAuthorization: Basic eA==\r\n\r\n")
    let six = try TrackerHTTP.Target(URL(string: "http://[2001:db8::1]/announce")!)
    #expect(six.host == "2001:db8::1" && six.port == 80 && six.authority == "[2001:db8::1]" && six.path == "/announce")
    #expect(throws: TrackerError.self) { try TrackerHTTP.Target(URL(string: "udp://tracker.example:80/announce")!) }
  }

  // MARK: Answers

  @Test func goodAnswersInEveryFraming() async throws {
    let body = Data("d8:intervali1800e5:peers0:e".utf8)
    // By its length, in chunks with an extension and a trailer, up to the end, after an interim answer, in HTTP/1.0, packed.
    let chunked = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;part=1\r\nd8:in\r\n16\r\n".utf8) + body.dropFirst(5)
      + Data("\r\n0\r\nX-Check: 1\r\n\r\n".utf8)
    let answers = [
      Self.ok(body), chunked, Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8) + body,
      Data("HTTP/1.1 100 Continue\r\n\r\n".utf8) + Self.ok(body), Data("HTTP/1.0 200 OK\r\n\r\n".utf8) + body,
      Self.ok(try Self.gzip(body), "Content-Encoding: gzip\r\n"),
    ]
    for answer in answers { #expect(try await Self.load(answer) == body) }
  }

  @Test func damagedAndOversizedAnswersAreRefused() async throws {
    func invalid(_ error: TrackerError?) -> Bool { if case .invalidResponse? = error { true } else { false } }
    func tooLarge(_ error: TrackerError?) -> Bool {
      if case .network(let why)? = error { why == LimitedLoader.Problem.tooLarge.localizedDescription } else { false }
    }
    #expect(invalid(await Self.failure(Data("HTTP/1.1 200 OK\nContent-Length: 2\n\nde".utf8))))
    #expect(invalid(await Self.failure(Data("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nde".utf8))))
    #expect(invalid(await Self.failure(Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nde\r\n0\r\n\r\n".utf8))))
    #expect(invalid(await Self.failure(Self.ok(Data("de".utf8), "Content-Encoding: gzip\r\n"))))
    #expect(invalid(await Self.failure(Data("HTTP/1.1 101 Switching Protocols\r\n\r\n".utf8))))
    #expect(tooLarge(await Self.failure(Data("HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\n\r\n".utf8))))
    #expect(tooLarge(await Self.failure(Data("HTTP/1.1 200 OK\r\n\r\n".utf8) + Data(count: 3 << 20))))
    #expect(tooLarge(await Self.failure(Data("HTTP/1.1 200 OK\r\nX-Long: \(String(repeating: "a", count: 20_000))\r\n\r\n".utf8))))
    // 20 KB that unpack to 20 MB.
    let bomb = try Self.gzip(Data(count: 20 << 20))
    #expect(bomb.count < 100_000)
    #expect(tooLarge(await Self.failure(Self.ok(bomb, "Content-Encoding: gzip\r\n"))))
    // Errors say only their status.
    if case .failure(let why)? = await Self.failure(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 3\r\n\r\nnot".utf8)) {
      #expect(why == "HTTP 404")
    } else {
      Issue.record("a 404 wasn't a failure")
    }
  }

  @Test func aTrackerThatSaysNothingTimesOut() async {
    guard case .timedOut? = await Self.failure(nil, timeout: .seconds(1)) else {
      Issue.record("it didn't time out")
      return
    }
  }

  @Test func theReaderTakesAnswersInPiecesOfAnySize() throws {
    let whole = Data("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2 ; x=\"y\"\r\nde\r\n0\r\n\r\n".utf8)
    for size in [1, 2, 3, 7, 64] {
      var reader = HTTPResponseReader(bodyLimit: 100)
      for start in stride(from: 0, to: whole.count, by: size) { try reader.take(Data(whole[start..<min(start + size, whole.count)])) }
      #expect(reader.isComplete)
      #expect(reader.head?.status == 200)
      #expect(reader.body == Data("abcde".utf8))
    }
  }

  @Test func theReaderRefusesWhatsDamaged() {
    func problem(_ text: String, limit: Int = 100, ends: Bool = false) -> HTTPResponseProblem? {
      var reader = HTTPResponseReader(bodyLimit: limit)
      do throws(HTTPResponseProblem) {
        try reader.take(Data(text.utf8))
        if ends { try reader.end() }
        return nil
      } catch {
        return error
      }
    }
    let malformed: [String] = [
      "HTTP/1.1 200 OK\nContent-Length: 0\n\n", "HTTP/2 200\r\n\r\n", "HTTP/1.1 20 OK\r\n\r\n", "HTTP/1.1 999 What\r\n\r\n", "HTTP/1.1 200OK\r\n\r\n",
      "ICY 200 OK\r\n\r\n", "HTTP/1.1 200 OK\r\nX-A: 1\r\n folded\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length : 0\r\n\r\n",
      "HTTP/1.1 200 OK\r\nX-A: a\u{1}b\r\n\r\n", "HTTP/1.1 200 OK\r\nX-A: a\rb\r\n\r\n", "HTTP/1.1 200 OK\r\nNo colon\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\nde", "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Length: 0x2\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n",
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\ndeX\r\n",
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2 x\r\n", "HTTP/1.1 101 Switching Protocols\r\n\r\n",
      String(repeating: "HTTP/1.1 100 Continue\r\n\r\n", count: 5) + "HTTP/1.1 200 OK\r\n\r\n",
      "HTTP/1.1 200 OK\r\n" + (0..<101).map { "X-\($0): 1\r\n" }.joined() + "\r\n",
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1;" + String(repeating: "x", count: 2000) + "\r\n",
    ]
    for text in malformed { #expect(problem(text) == .malformed, "\(text.prefix(60))") }
    let tooLarge: [String] = [
      "HTTP/1.1 200 OK\r\nContent-Length: 101\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n" + String(repeating: "x", count: 101),
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n65\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFF\r\n",
      "HTTP/1.1 200 OK\r\nX-Long: " + String(repeating: "a", count: 17_000),
    ]
    for text in tooLarge { #expect(problem(text) == .tooLarge, "\(text.prefix(60))") }
    #expect(problem("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nab", ends: true) == .truncated)
    #expect(problem("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab", ends: true) == .truncated)
    #expect(problem("HTTP/1.1 200 O", ends: true) == .truncated)
    #expect(problem("HTTP/1.1 200 OK\r\n\r\nabc", ends: true) == nil)
    #expect(problem("HTTP/1.1 204 No Content\r\nContent-Length: 50\r\n\r\n") == nil)
  }

  /// Whatever comes, the reader ends in one piece, and keeps no more than its limit.
  @Test func damagedAnswersNeverGetThrough() {
    var seed: UInt64 = 0x5EED_F00D
    func next() -> UInt64 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return seed >> 33
    }
    let good = [
      Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8),
      Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\nT: 1\r\n\r\n".utf8),
      Data("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.0 302 Found\r\nLocation: /x\r\n\r\n".utf8),
    ]
    for _ in 0..<3000 {
      var bytes = [UInt8](good[Int(next() % UInt64(good.count))])
      for _ in 0..<(1 + next() % 4) {
        let index = Int(next() % UInt64(bytes.count))
        switch next() % 3 {
        case 0: bytes[index] = UInt8(truncatingIfNeeded: next())
        case 1: bytes.remove(at: index)
        default: bytes.insert(UInt8(truncatingIfNeeded: next()), at: index)
        }
        if bytes.isEmpty { bytes = [0] }
      }
      var reader = HTTPResponseReader(bodyLimit: 8)
      var start = 0
      while start < bytes.count {
        let end = min(bytes.count, start + 1 + Int(next() % 9))
        guard (try? reader.take(Data(bytes[start..<end]))) != nil else { break }
        start = end
      }
      #expect(reader.body.count <= 8)
    }
  }

  // MARK: Redirects

  @Test func redirectsStayWithinTheirKindOfAddress() async throws {
    guard await Self.hasBothLoopbacks() else { return }
    let body = Data("d8:intervali1800e5:peers0:e".utf8)
    let tracker = try await LoopbackTracker.start { asked -> Data? in
      switch asked.path {
      case "/announce": return Self.redirect("/moved?\(asked.queryText)")
      case "/moved": return Self.ok(body)
      case "/elsewhere": return Self.redirect("ftp://localhost/announce")
      case "/loop": return Self.redirect("/loop")
      default: return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)
      }
    }
    defer { tracker.stop() }
    let base = "http://localhost:\(tracker.port)"
    func load(_ path: String) async throws -> Data {
      try await TrackerHTTP.load(TrackerHTTP.Request(url: URL(string: base + path)!, family: .ipv6), factory: NetworkFactory())
    }
    func isRefused(_ path: String) async -> Bool {
      do {
        _ = try await load(path)
        return false
      } catch {
        if case .failure(let why)? = error as? TrackerError { return why == TrackerHTTP.refusedRedirect }
        return false
      }
    }
    // A tracker in the home, here this Mac, may send Swirl on within it, over the same kind of address.
    #expect(try await load("/announce?a=1") == body)
    #expect(tracker.requests.map(\.target) == ["/announce?a=1", "/moved?a=1"])
    #expect(tracker.requests.allSatisfy { $0.from.family == .ipv6 })
    #expect(await isRefused("/elsewhere"))
    #expect(await isRefused("/loop"))
    #expect(tracker.requests.filter { $0.path == "/loop" }.count == TrackerHTTP.redirectLimit + 1)
  }

  @Test func redirectsFromTheInternetStayOutOfTheHome() {
    let from = URL(string: "http://tracker.example/announce")!
    func follows(_ location: String, isLocal: Bool = false) -> Bool { TrackerHTTP.redirect(location, from: from, isLocalTracker: isLocal) != nil }
    #expect(follows("http://other.example/announce"))
    #expect(follows("https://tracker.example/announce"))
    #expect(follows("/elsewhere?x=1"))
    for location in [
      "ftp://tracker.example/announce", "udp://tracker.example:80/announce", "http://192.168.1.1/announce", "http://10.0.0.1/announce",
      "http://localhost/announce", "http://[::1]/announce", "http://[fd00::1]/announce", "http://0.0.0.0/announce", "http://nas/announce",
      "http://printer.local/announce", "http://2130706433/announce", "http://name:secret@other.example/announce",
    ] {
      #expect(!follows(location), "\(location)")
    }
    // A tracker in the home that the person added may send Swirl on within it.
    #expect(follows("http://192.168.1.1/announce", isLocal: true))
    // Never from HTTPS back to HTTP.
    #expect(TrackerHTTP.redirect("http://tracker.example/", from: URL(string: "https://tracker.example/announce")!, isLocalTracker: false) == nil)
    // The addresses a name has count too, once they're looked up.
    #expect(TrackerHTTP.isLocalAddress(PeerAddress(host: "10.0.0.1", port: 80)))
    #expect(TrackerHTTP.isLocalAddress(PeerAddress(host: "fe80::1", port: 80)))
    #expect(TrackerHTTP.isLocalAddress(PeerAddress(host: "127.0.0.1", port: 80)))
    #expect(!TrackerHTTP.isLocalAddress(PeerAddress(host: "93.184.216.34", port: 80)))
    // Logins stay with their server, also when it moves to HTTPS.
    #expect(TrackerHTTP.isSameServer(from, URL(string: "https://tracker.example/announce")!))
    #expect(!TrackerHTTP.isSameServer(from, URL(string: "http://tracker.example:8080/announce")!))
    #expect(!TrackerHTTP.isSameServer(from, URL(string: "http://other.example/announce")!))
  }
}
