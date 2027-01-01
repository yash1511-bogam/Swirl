import Foundation
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Trackers: spreading a thousand transfers over time, tiers that don't wait for a silent tracker, IPv4 and IPv6 each by
/// itself, keys, scrapes and their damaged answers, numbers for stopped transfers, and logins that never show.
@Suite("Trackers", .timeLimit(.minutes(1)))
struct TrackerTests {
  /// A tracker in memory that answers the way it's told and remembers what it was asked.
  final class FakeTracker: TrackerClient {
    struct State {
      var requests: [AnnounceRequest] = []
      var scrapes: [[Data]] = []
      var underWay = 0
      var mostAtOnce = 0
    }

    let state = Mutex(State())
    let kinds: [AddressFamily?]
    /// Never answers, until it's cancelled.
    let isSilent: Bool
    /// Fails over these kinds of address.
    let failing: Set<AddressFamily>
    let counts: [Data: TrackerCounts]
    /// Answers only once this ends, or at once without one.
    let gate: AsyncStream<Void>?

    init(
      kinds: [AddressFamily?] = [.ipv4], isSilent: Bool = false, failing: Set<AddressFamily> = [], counts: [Data: TrackerCounts] = [:],
      gate: AsyncStream<Void>? = nil
    ) {
      self.gate = gate
      self.kinds = kinds
      self.isSilent = isSilent
      self.failing = failing
      self.counts = counts
    }

    var scrapeLimit: Int { 2 }
    func families() async -> [AddressFamily?] { kinds }

    func announce(_ request: AnnounceRequest) async throws -> AnnounceResponse {
      state.withLock {
        $0.requests.append(request)
        $0.underWay += 1
        $0.mostAtOnce = max($0.mostAtOnce, $0.underWay)
      }
      defer { state.withLock { $0.underWay -= 1 } }
      if isSilent { try await Task.sleep(for: .seconds(120)) }
      if let gate { for await _ in gate {} }
      try await Task.sleep(for: .milliseconds(1))
      if let family = request.family, failing.contains(family) { throw TrackerError.timedOut }
      return AnnounceResponse(
        interval: 1800, minInterval: 900, peers: [PeerAddress(host: "93.184.216.34", port: 6881)], seeders: 3, leechers: 4, warning: "Be nice",
        trackerID: "abc", downloaded: 12, externalAddress: "203.0.113.7", family: request.family)
    }

    func scrape(_ infoHashes: [Data]) async throws -> ScrapeAnswer {
      state.withLock { $0.scrapes.append(infoHashes) }
      return ScrapeAnswer(counts: counts.filter { infoHashes.contains($0.key) })
    }
  }

  static func hash(_ index: Int) -> Data { Data((0..<20).map { UInt8(truncatingIfNeeded: index >> ($0 % 4 * 8)) ^ UInt8($0) }) }

  static func announce(_ announcer: TrackerAnnouncer, _ hash: Data, event: TrackerEvent = .started, found: @escaping @Sendable ([PeerAddress]) async -> Void = { _ in }) async {
    await announcer.announceDue(
      infoHash: hash, peerID: Data(repeating: 7, count: 20), port: 6881, uploaded: 0, downloaded: 0, left: 1, event: event, numWant: 50,
      key: 99, found: found)
  }

  // MARK: Spreading

  @Test func aThousandTransfersDontAskOneTrackerInTheSameSecond() async {
    let scheduler = TrackerScheduler()
    let start = ContinuousClock.now
    var times: [ContinuousClock.Instant] = []
    for _ in 0..<1000 { times.append(await scheduler.startTime(for: "udp://tracker.test:1337", urgent: false, at: start)) }
    times.sort()
    // In every second, at most the first burst and a second's worth.
    var first = 0
    for (index, time) in times.enumerated() {
      while time - times[first] >= .seconds(1) { first += 1 }
      #expect(index - first + 1 <= 41)
    }
    let span = times.last! - start
    #expect(span > .seconds(45) && span < .seconds(51))
    // Another tracker, and what the person asks for, don't wait behind them.
    #expect(await scheduler.startTime(for: "udp://other.test:6969", urgent: false, at: start) == start)
    #expect(await scheduler.startTime(for: "udp://tracker.test:1337", urgent: true, at: start) == start)
  }

  @Test func aThousandTransfersAnnounceOnceEachWithoutCrowdingIn() async {
    let tracker = FakeTracker()
    var pace = TrackerScheduler.Pace()
    pace.perTracker = 100_000
    pace.trackerBurst = 100_000
    pace.atOnce = 16
    let scheduler = TrackerScheduler(pace: pace) { _, _ in tracker }
    let announcers = (0..<1000).map { _ in TrackerAnnouncer(tiers: [["udp://tracker.test:1337/announce"]], scheduler: scheduler) }
    await withTaskGroup(of: Void.self) { group in
      for (index, announcer) in announcers.enumerated() { group.addTask { await Self.announce(announcer, Self.hash(index)) } }
    }
    let state = tracker.state.withLock { $0 }
    #expect(state.requests.count == 1000)
    #expect(state.mostAtOnce <= 16)
    #expect(state.requests.allSatisfy { $0.event == .started })
    #expect(Set(state.requests.map(\.infoHash)).count == 1000)
    #expect(await scheduler.questionsUnderWay == 0)
  }

  /// The router hands out its port while the tracker still answers the first announcement, which said the local one: it hears
  /// the right one as soon as it may, not half an hour later with its regular turn.
  @Test func newsWhileATrackerAnswersIsToldAsSoonAsItMayBe() async throws {
    let (gate, open) = AsyncStream<Void>.makeStream()
    let tracker = FakeTracker(gate: gate)
    let announcer = TrackerAnnouncer(tiers: [["udp://tracker.test:1337/announce"]], scheduler: TrackerScheduler { _, _ in tracker })
    let announcing = Task { await Self.announce(announcer, Self.hash(1)) }
    while tracker.state.withLock({ $0.requests.isEmpty }) { try await Task.sleep(for: .milliseconds(2)) }
    await announcer.reannounce(isNews: true)
    open.finish()
    await announcing.value
    // Its minimum interval is 900 seconds, its regular one 1800.
    let next = try #require(await announcer.allStatuses.first?.nextAnnounce).timeIntervalSinceNow
    #expect(next > 600 && next <= 900)
  }

  /// One that answered already hears news once its minimum interval is over. Asking for more peers isn't news.
  @Test func newsAfterAnAnswerKeepsToTheMinimumInterval() async throws {
    let tracker = FakeTracker()
    let announcer = TrackerAnnouncer(tiers: [["udp://tracker.test:1337/announce"]], scheduler: TrackerScheduler { _, _ in tracker })
    await Self.announce(announcer, Self.hash(1))
    let start = ContinuousClock.now
    await announcer.reannounce()
    #expect(await announcer.nextRound("udp://tracker.test:1337/announce").map { $0 - start > .seconds(1_500) } == true)
    await announcer.reannounce(isNews: true)
    #expect(await announcer.nextRound("udp://tracker.test:1337/announce").map { $0 - start <= .seconds(900) } == true)
    await Self.announce(announcer, Self.hash(1), event: .none)
    #expect(tracker.state.withLock { $0.requests.count } == 1)
  }

  // MARK: Tiers

  @Test func aTrackerInATierThatDoesntAnswerDelaysNothing() async {
    let silent = FakeTracker(isSilent: true), working = FakeTracker()
    let scheduler = TrackerScheduler { url, _ in url.host == "silent.test" ? silent : working }
    let announcer = TrackerAnnouncer(
      tiers: [["udp://silent.test:1/announce", "udp://working.test:2/announce"]], scheduler: scheduler, patience: .milliseconds(200))
    let (found, continuation) = AsyncStream<[PeerAddress]>.makeStream()
    let began = ContinuousClock.now
    let announcing = Task { await Self.announce(announcer, Self.hash(1)) { continuation.yield($0) } }
    let peers = await found.first { _ in true }
    #expect(peers == [PeerAddress(host: "93.184.216.34", port: 6881)])
    // The silent one would take two minutes. A busy computer needs a few seconds for the rest.
    #expect(ContinuousClock.now - began < .seconds(10))
    announcing.cancel()
    await announcing.value
    // BEP 12: the one that answered is now the first of its tier, and the tracker's wishes are kept.
    #expect(await announcer.trackerTiers == [["udp://working.test:2/announce", "udp://silent.test:1/announce"]])
    let shown = await announcer.allStatuses
    #expect(shown.first?.state == .working)
    #expect(shown.first?.warning == "Be nice")
    #expect(shown.first?.downloaded == 12)
    #expect(await scheduler.outsideAddressHints.map(\.address) == ["203.0.113.7"])
  }

  @Test func ipv4AndIPv6AreAnnouncedEachByItself() async {
    let tracker = FakeTracker(kinds: [.ipv4, .ipv6], failing: [.ipv6])
    let scheduler = TrackerScheduler { _, _ in tracker }
    let announcer = TrackerAnnouncer(tiers: [["udp://both.test:1337/announce"]], scheduler: scheduler)
    await Self.announce(announcer, Self.hash(2))
    let families = tracker.state.withLock { $0.requests.map(\.family) }
    #expect(Set(families) == [.ipv4, .ipv6])
    let status = await announcer.allStatuses[0]
    #expect(status.state == .working)
    #expect(status.families.first { $0.family == .ipv4 }?.state == .working)
    #expect(status.families.first { $0.family == .ipv6 }?.state == .failed)
    // The second announcement gives back the tracker's ID.
    await announcer.reannounce()
    try? await Task.sleep(for: .milliseconds(10))
    await Self.announce(announcer, Self.hash(2), event: .none)
    #expect(tracker.state.withLock { $0.requests.last?.trackerID } == "abc")
  }

  @Test func theTrackersMinimumIntervalHoldsAlsoWhenAskedAgain() async {
    let tracker = FakeTracker()
    let announcer = TrackerAnnouncer(tiers: [["udp://wish.test:1/announce"]], scheduler: TrackerScheduler { _, _ in tracker })
    await Self.announce(announcer, Self.hash(3))
    await announcer.reannounce()
    await Self.announce(announcer, Self.hash(3), event: .none)
    #expect(tracker.state.withLock { $0.requests.count } == 1)
  }

  // MARK: Keys

  @Test func keysAreTheSameForATorrentAndDifferBetweenTorrents() {
    let scheduler = TrackerScheduler(), other = TrackerScheduler()
    let secret = Data(repeating: 9, count: 32)
    scheduler.useInstallationSecret(secret)
    other.useInstallationSecret(secret)
    #expect(scheduler.key(for: Self.hash(1), hidesClient: false) == scheduler.key(for: Self.hash(1), hidesClient: false))
    #expect(scheduler.key(for: Self.hash(1), hidesClient: false) == other.key(for: Self.hash(1), hidesClient: false))
    #expect(scheduler.key(for: Self.hash(1), hidesClient: false) != scheduler.key(for: Self.hash(2), hidesClient: false))
    #expect(scheduler.key(for: Self.hash(1), hidesClient: false) != scheduler.key(for: Self.hash(1), hidesClient: true))
    #expect((0..<5000).allSatisfy { scheduler.key(for: Self.hash($0), hidesClient: $0 % 2 == 0) != 0 })
    let keys = Set((0..<5000).map { scheduler.key(for: Self.hash($0), hidesClient: false) })
    #expect(keys.count > 4990)
  }

  // MARK: Scrapes

  @Test func scrapesAskAboutSeveralTorrentsAtOnce() async {
    let counts = Dictionary(uniqueKeysWithValues: (0..<5).map { (Self.hash($0), TrackerCounts(seeders: $0, leechers: 1, downloaded: 2)) })
    let tracker = FakeTracker(counts: counts)
    let scheduler = TrackerScheduler { _, _ in tracker }
    let subjects = (0..<5).map { ScrapeSubject(id: TorrentID(rawValue: "\($0)"), infoHash: Self.hash($0), trackers: ["udp://scrape.test:1/announce"]) }
    let round = await scheduler.scrape(subjects, network: nil)
    // Two in each question, as this tracker allows.
    #expect(tracker.state.withLock { $0.scrapes.map(\.count) } == [2, 2, 1])
    #expect(round.counts[TorrentID(rawValue: "3")]?["udp://scrape.test:1/announce"]??.seeders == 3)
    #expect(round.asked.count == 5)
    // Not again before its time.
    #expect(await scheduler.scrape(subjects, network: nil).asked.isEmpty)
  }

  @Test func httpScrapeAnswersAreChecked() throws {
    let a = Self.hash(1), b = Self.hash(2), c = Self.hash(3)
    func files(_ entries: [(Data, String)], flags: String = "") -> Data {
      var body = Data("d5:filesd".utf8)
      for (hash, entry) in entries.sorted(by: { $0.0.lexicographicallyPrecedes($1.0) }) { body += Data("20:".utf8) + hash + Data(entry.utf8) }
      return body + Data("e\(flags)e".utf8)
    }
    let answer = try HTTPTrackerClient.scrapeAnswer(
      files([(a, "d8:completei5e10:downloadedi50e10:incompletei7ee"), (b, "d8:completei-3e10:incompletei99999999999ee"), (c, "d8:completei1ee")],
        flags: "5:flagsd20:min_request_intervali7ee"), asked: [a, b])
    let first = try #require(answer.counts[a])
    #expect(first.seeders == 5 && first.leechers == 7 && first.downloaded == 50)
    // Numbers that make no sense aren't taken, and what wasn't asked about is left out.
    #expect(answer.counts[b] == nil)
    #expect(answer.counts[c] == nil)
    #expect(answer.minInterval == 300)
    #expect(throws: TrackerError.self) { try HTTPTrackerClient.scrapeAnswer(Data("li1ee".utf8), asked: [a]) }
    #expect(throws: TrackerError.self) { try HTTPTrackerClient.scrapeAnswer(Data("d5:filesi1ee".utf8), asked: [a]) }
    #expect(throws: TrackerError.self) { try HTTPTrackerClient.scrapeAnswer(Data("not bencode".utf8), asked: [a]) }
    do {
      _ = try HTTPTrackerClient.scrapeAnswer(Data("d14:failure reason10:no\u{7}\u{1B}scrapee".utf8), asked: [a])
      Issue.record("A failure was taken as an answer")
    } catch TrackerError.failure(let reason) {
      #expect(reason == "noscrape")
    }
  }

  @Test func udpScrapeAnswersAreChecked() throws {
    let a = Self.hash(1), b = Self.hash(2)
    var reply = Data()
    for value: UInt32 in [2, 77, 4, 30, 6] { reply.appendBE(value) }
    // The second torrent's numbers are cut off.
    reply.append(Data([0, 0, 0, 1, 0]))
    let answer = try UDPTrackerClient.scrapeAnswer(reply, asked: [a, b])
    #expect(answer.counts[a]?.seeders == 4)
    #expect(answer.counts[a]?.downloaded == 30)
    #expect(answer.counts[a]?.leechers == 6)
    #expect(answer.counts[b] == nil)
    #expect(throws: TrackerError.self) { try UDPTrackerClient.scrapeAnswer(Data([0, 0, 0, 1, 0, 0, 0, 0]), asked: [a]) }
    #expect(throws: TrackerError.self) { try UDPTrackerClient.scrapeAnswer(Data([0, 0, 2]), asked: [a]) }
  }

  @Test func udpAnnouncementsCarryTheirRequestString() throws {
    // BEP 41: what comes after the host and port, such as a private tracker's key, goes along in pieces of 255 bytes.
    let client = try #require(UDPTrackerClient(url: URL(string: "udp://tracker.test:1337/key/announce?passkey=a%20b")!))
    #expect(client.requestString == "/key/announce?passkey=a%20b")
    #expect(UDPTrackerClient.urlData(client.requestString) == Data([2, 27]) + Data("/key/announce?passkey=a%20b".utf8))
    let long = "/" + String(repeating: "x", count: 299)
    let options = UDPTrackerClient.urlData(long)
    #expect(options.count == 2 + 255 + 2 + 45)
    #expect(options[0] == 2 && options[1] == 255 && options[257] == 2 && options[258] == 45)
    #expect(options.dropFirst(2).prefix(255) + options.dropFirst(259) == Data(long.utf8))
    // Nothing for an address without a path, and nothing that wouldn't fit a datagram that gets through everywhere.
    #expect(UDPTrackerClient(url: URL(string: "udp://tracker.test:1337")!)?.requestString == "")
    #expect(UDPTrackerClient.urlData("").isEmpty)
    #expect(UDPTrackerClient.urlData("/" + String(repeating: "x", count: UDPTrackerClient.requestStringLimit)).isEmpty)
  }

  @Test func damagedAnswersNeverGetThrough() {
    var seed: UInt64 = 0x5EED
    func next() -> UInt8 {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return UInt8(truncatingIfNeeded: seed >> 33)
    }
    let base = Array("d8:intervali1800e5:peers6:abcdef6:peers618:0123456789abcdefgh11:external ip4:abcd10:tracker id3:xyz5:filesd20:".utf8)
    for _ in 0..<3000 {
      var bytes = base + (0..<Int(next() % 48)).map { _ in next() }
      for _ in 0..<Int(next() % 6) where !bytes.isEmpty { bytes[Int(next()) % bytes.count] = next() }
      let data = Data(bytes)
      if let answer = try? HTTPTrackerClient.announceAnswer(data) {
        #expect((60...86_400).contains(answer.interval))
        #expect(answer.peers.allSatisfy { $0.isValidPeer })
        #expect(answer.trackerID.map { $0.utf8.count <= 128 } ?? true)
      }
      if let answer = try? HTTPTrackerClient.scrapeAnswer(data, asked: [Self.hash(1)]) { #expect(answer.counts.count <= 1) }
      if let answer = try? UDPTrackerClient.scrapeAnswer(data, asked: [Self.hash(1), Self.hash(2)]) {
        #expect(answer.counts.values.allSatisfy { ($0.seeders ?? 0) <= 50_000_000 && ($0.leechers ?? 0) >= 0 })
      }
    }
  }

  @Test func announceAnswersKeepTheTrackersWishes() throws {
    let six = Data([0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [1])
    var body = Data("d8:completei2e10:downloadedi9e11:external ip16:".utf8) + six
    body += Data("10:incompletei3e8:intervali1200e12:min intervali600e10:tracker id4:t-1715:warning message5:slow!e".utf8)
    let answer = try HTTPTrackerClient.announceAnswer(body)
    #expect(answer.interval == 1200)
    #expect(answer.minInterval == 600)
    #expect(answer.trackerID == "t-17")
    #expect(answer.downloaded == 9)
    #expect(answer.warning == "slow!")
    #expect(answer.externalAddress == "2001:db8::1")
    #expect(answer.family == .ipv6)
    // An ID that couldn't be sent back as it came isn't kept.
    #expect(try HTTPTrackerClient.announceAnswer(Data("d8:intervali60e10:tracker id3:a be".utf8)).trackerID == nil)
    #expect(try HTTPTrackerClient.announceAnswer(Data("d11:external ip3:abce".utf8)).externalAddress == nil)
  }

  @Test func scrapeAddressesFollowBEP48() {
    func scrape(_ address: String) -> String? { HTTPTrackerClient.scrapeURL(for: URL(string: address)!)?.absoluteString }
    #expect(scrape("http://example.com/announce") == "http://example.com/scrape")
    #expect(scrape("http://example.com/x/announce") == "http://example.com/x/scrape")
    #expect(scrape("http://example.com/announce.php") == "http://example.com/scrape.php")
    #expect(scrape("http://example.com/announce?x2%0644") == "http://example.com/scrape?x2%0644")
    #expect(scrape("http://example.com/announce?x=2/4") == "http://example.com/scrape?x=2/4")
    #expect(scrape("https://name:secret@example.com/key/announce") == "https://name:secret@example.com/key/scrape")
    #expect(scrape("http://example.com/a") == nil)
    #expect(scrape("http://example.com/x%064announce") == nil)
    #expect(scrape("http://example.com") == nil)
  }

  // MARK: Logins

  @Test func loginsNeverShow() async {
    let address = "https://name:p%40ss@tracker.example:8443/key/announce?x=1"
    #expect(TrackerURL.withoutLogin(address) == "https://tracker.example:8443/key/announce?x=1")
    #expect(TrackerURL.login(address)?.name == "name")
    #expect(TrackerURL.login(address)?.password == "p@ss")
    #expect(TrackerURL.hasLogin(address))
    #expect(!TrackerURL.hasLogin("udp://tracker.example:1337/announce"))
    #expect(TrackerURL.withoutLogin("udp://tracker.example:1337/a@b") == "udp://tracker.example:1337/a@b")
    #expect(TrackerURL.identity("HTTPS://Other:x@Tracker.Example:8443/key/announce?x=1") == TrackerURL.identity(address))
    let announcer = TrackerAnnouncer(tiers: [[address]])
    let shown = await announcer.allStatuses
    #expect(shown.map(\.url) == ["https://tracker.example:8443/key/announce?x=1"])
    #expect(shown.first?.hasLogin == true)
    // It can be removed and given another address by what's shown, and keeps its login then.
    #expect(await announcer.replace("https://tracker.example:8443/key/announce?x=1", with: "https://new.example/announce"))
    #expect(await announcer.trackerTiers == [["https://name:p%40ss@new.example/announce"]])
    #expect(await announcer.remove("https://new.example/announce"))
    #expect(await announcer.trackerTiers.isEmpty)
  }

  // MARK: Extra trackers

  @Test func listsFromTheWebOnlyGiveTrackersATorrentCouldHave() {
    let text = """
      # A list
      udp://tracker.one.test:1337/announce

      http://tracker.two.test/announce, https://user:pw@tracker.three.test/announce
      udp://127.0.0.1:6969/announce udp://192.168.1.1:1/announce ftp://nope.test/
      UDP://TRACKER.ONE.TEST:1337/announce
      """
    #expect(ExtraTrackerList.trackers(in: Data(text.utf8)) == ["udp://tracker.one.test:1337/announce", "http://tracker.two.test/announce"])
    let many = (0..<500).map { "udp://t\($0).test:1/announce" }.joined(separator: "\n")
    #expect(ExtraTrackerList.trackers(in: Data(many.utf8)).count == TrackerSettings.limit)
    #expect(ExtraTrackerList.trackers(in: Data([0xFF, 0xFE, 0x00, 0x0A])).isEmpty)
    #expect(TrackerSettings.addresses(in: "udp://a.test:1/announce,udp://b.test:2/announce\n not-a-tracker") == ["udp://a.test:1/announce", "udp://b.test:2/announce"])
  }

  // MARK: Stopped transfers

  /// A UDP tracker on this Mac that only answers connections and scrapes: seven seeds, forty finished, three leechers.
  private final class SocketBox: Sendable {
    let socket = Mutex<UDPSocket?>(nil)
  }

  private final class ScrapingTracker: Sendable {
    let port: UInt16
    let socket: UDPSocket

    init() throws {
      let box = SocketBox()
      let port = UInt16.random(in: 20000...39999)
      self.port = port
      socket = try UDPSocket(port: port, queue: DispatchQueue(label: "scrape tracker")) { data, from in
        guard data.count >= 16, let socket = box.socket.withLock({ $0 }) else { return }
        var reply = Data()
        switch data.uint32BE(at: 8) {
        case 0:
          reply.appendBE(UInt32(0))
          reply.append(data.dropFirst(12).prefix(4))
          reply.appendBE(UInt64(42))
        case 2:
          reply.appendBE(UInt32(2))
          reply.append(data.dropFirst(12).prefix(4))
          for _ in 0..<(data.count - 16) / 20 { for value: UInt32 in [7, 40, 3] { reply.appendBE(value) } }
        default: return
        }
        socket.send(reply, to: from)
      }
      box.socket.withLock { $0 = self.socket }
    }
  }

  @Test func numbersAppearForStoppedTransfers() async throws {
    let tracker = try ScrapingTracker()
    defer { tracker.socket.close() }
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlTrackers-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var configuration = SessionConfiguration(downloadDirectory: root)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "library.sqlite"))
    defer { Task { await session.shutdown() } }
    await session.start()
    var options = AddTorrentOptions()
    options.startPaused = true
    let id = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "ab", count: 20))&dn=Stopped", options: options)
    let address = "udp://127.0.0.1:\(tracker.port)/announce"
    await session.addTracker(id, url: address)
    await session.scrapeRound(includesStopped: true)
    let details = try #require(await session.details(for: id))
    #expect(details.snapshot.activity == .paused)
    #expect(details.snapshot.swarmSeeds == 7)
    #expect(details.snapshot.swarmLeechers == 3)
    #expect(details.trackers.first?.downloaded == 40)
    #expect(details.trackers.first?.countedAt != nil)
    await session.shutdown()
  }
}
