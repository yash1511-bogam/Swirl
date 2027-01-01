import Foundation
import Synchronization

/// What a scrape round asks one transfer's trackers about.
struct ScrapeSubject: Sendable {
  var id: TorrentID
  var infoHash: Data
  var trackers: [String]
}

/// What a scrape round found: by transfer, the trackers that were asked, and the numbers of those that answered. A tracker
/// that answered without numbers for a torrent doesn't know it, which is nil.
struct ScrapeRound: Sendable {
  var asked: [TorrentID: Set<String>] = [:]
  var counts: [TorrentID: [String: TrackerCounts?]] = [:]
}

/// An outside address a tracker saw (BEP 24). Only a hint: one tracker could say anything, so it counts only next to others.
struct AddressHint: Sendable, Hashable {
  var address: String
  var tracker: String
  var date: Date
}

/// Hands out start times so that after a first `burst`, at most `rate` start each second.
struct TokenBucket: Sendable {
  let rate: Double
  let burst: Double
  private var tokens: Double
  private var updated: ContinuousClock.Instant

  init(rate: Double, burst: Double, now: ContinuousClock.Instant) {
    self.rate = max(rate, 0.001)
    self.burst = max(burst, 1)
    tokens = self.burst
    updated = now
  }

  /// When the next one may start, which takes its place.
  mutating func reserve(at now: ContinuousClock.Instant) -> ContinuousClock.Instant {
    if now > updated {
      let elapsed = now - updated
      let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
      tokens = min(burst, tokens + seconds * rate)
      updated = now
    }
    tokens -= 1
    guard tokens < 0 else { return now }
    return now + .seconds(-tokens / rate)
  }

  /// Whether it's been unused long enough to be full again, so forgetting it changes nothing.
  func isFull(at now: ContinuousClock.Instant) -> Bool { tokens + Double((now - updated).components.seconds) * rate >= burst }
}

/// What every transfer's announcing shares in one session:
/// - when announcements and scrapes may start, so that a thousand transfers don't ask one tracker in the same second;
/// - which trackers didn't answer other transfers just now, so that not every transfer waits for them in turn;
/// - one client for each tracker, which keeps UDP's connection IDs and looked up addresses for all;
/// - the key trackers know this installation's transfers by;
/// - scrapes of many torrents in one question;
/// - the outside addresses trackers saw (BEP 24), as hints for the connection check;
/// - the list of extra trackers fetched from an address: see ExtraTrackers.swift.
actor TrackerScheduler {
  /// For announcers without a session, such as in a test.
  static let standalone = TrackerScheduler()

  struct Pace: Sendable {
    /// Starts each second to one tracker, after a first burst.
    var perTracker: Double = 20
    var trackerBurst: Double = 20
    /// What the person asked for: a new transfer, "Ask Trackers", a finished download. A few each second at most, and not
    /// behind what other transfers have for the same tracker.
    var urgent: Double = 10
    var urgentBurst: Double = 10
    /// Questions to trackers under way at the same time, all together, so that thousands of them don't open as many sockets.
    var atOnce = 64
  }

  typealias MakeClient = @Sendable (URL, SessionNetwork?) -> (any TrackerClient)?

  private struct Health {
    var silences = 0
    var last: ContinuousClock.Instant
    var restUntil: ContinuousClock.Instant?
  }

  private struct HealthKey: Hashable {
    var tracker: String
    var family: AddressFamily?
  }

  private struct ClientKey: Hashable {
    var url: String
    var network: ObjectIdentifier?
  }

  /// What scraping one tracker has taught.
  private struct ScrapeState {
    /// Not asked again before this.
    var due: ContinuousClock.Instant
    /// It refused questions about several torrents at once, so it gets them one by one.
    var singleOnly = false
    var failures = 0
  }

  private let pace: Pace
  private let makeClient: MakeClient
  private var trackerBuckets: [String: TokenBucket] = [:]
  private var urgentBucket: TokenBucket
  /// Questions under way, and those that wait for one of them to end, the person's first.
  private var underWay = 0
  private var waiting: [(urgent: Bool, continuation: CheckedContinuation<Void, Never>)] = []
  private var health: [HealthKey: Health] = [:]
  private var clients: [ClientKey: (client: any TrackerClient, used: ContinuousClock.Instant)] = [:]
  private var scrapes: [String: ScrapeState] = [:]
  private var hints: [AddressHint] = []
  /// The session's round of scrapes and updates of the extra trackers, while it runs.
  private var loop: Task<Void, Never>?
  /// What was fetched for the extra trackers, and how that went. Read while a transfer is added, which can't wait.
  private let extraListBox = Mutex(ExtraTrackerList())

  /// Replaced at the session's start by the one it keeps, so that keys stay the same from one run to the next.
  private let installationSecret = Mutex(Data.random(count: 32))
  /// With less to recognize, keys of this run of the app only.
  private static let runSecret = Data.random(count: 32)

  /// How many questions about numbers one tracker gets in one round, at most. The rest wait for the next round.
  static let scrapeQuestionsPerRound = 10
  /// How many trackers are asked for numbers at the same time.
  static let scrapeTrackersAtOnce = 6

  init(pace: Pace = Pace(), makeClient: @escaping MakeClient = TrackerScheduler.standardClient) {
    self.pace = pace
    self.makeClient = makeClient
    urgentBucket = TokenBucket(rate: pace.urgent, burst: pace.urgentBurst, now: .now)
  }

  static func standardClient(_ url: URL, network: SessionNetwork?) -> (any TrackerClient)? {
    switch url.scheme?.lowercased() {
    case "http", "https": HTTPTrackerClient(url: url, network: network)
    case "udp": UDPTrackerClient(url: url, network: network)
    default: nil
    }
  }

  /// What one tracker's addresses have in common for pacing and health: its scheme, host and port, without a login or path.
  static func trackerKey(_ address: String) -> String {
    guard let url = URL(string: TrackerURL.withoutLogin(address)), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased()
    else { return TrackerURL.identity(address) }
    return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
  }

  // MARK: Clients

  func client(for address: String, network: SessionNetwork?) -> (any TrackerClient)? {
    let key = ClientKey(url: address, network: network.map { ObjectIdentifier($0) })
    let now = ContinuousClock.now
    if let entry = clients[key] {
      clients[key]?.used = now
      return entry.client
    }
    guard let url = URL(string: address), let made = makeClient(url, network) else { return nil }
    if clients.count >= 4000 {
      // The ones nobody used for the longest go first.
      for old in clients.sorted(by: { $0.value.used < $1.value.used }).prefix(1000) { clients[old.key] = nil }
    }
    clients[key] = (made, now)
    return made
  }

  // MARK: Pacing

  /// When something for this tracker may start: in turn with everything else for it. What the person asked for doesn't wait
  /// behind the rest.
  func startTime(for tracker: String, urgent: Bool, at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
    if urgent { return urgentBucket.reserve(at: now) }
    var bucket = trackerBuckets[tracker] ?? TokenBucket(rate: pace.perTracker, burst: pace.trackerBurst, now: now)
    let start = bucket.reserve(at: now)
    trackerBuckets[tracker] = bucket
    if trackerBuckets.count > 1000 { trackerBuckets = trackerBuckets.filter { !$0.value.isFull(at: now) } }
    return start
  }

  /// Asks a tracker something in its turn, and with no more than `Pace.atOnce` questions under way at the same time.
  nonisolated func paced<Answer: Sendable>(_ tracker: String, urgent: Bool, _ work: @Sendable () async throws -> Answer) async throws -> Answer {
    let start = await startTime(for: tracker, urgent: urgent)
    let wait = start - .now
    if wait > .zero { try? await Task.sleep(for: wait) }
    await enter(urgent: urgent)
    do {
      let answer = try await work()
      await leave()
      return answer
    } catch {
      await leave()
      throw error
    }
  }

  private func enter(urgent: Bool) async {
    guard underWay >= pace.atOnce else {
      underWay += 1
      return
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let place = urgent ? (waiting.firstIndex { !$0.urgent } ?? waiting.endIndex) : waiting.endIndex
      waiting.insert((urgent, continuation), at: place)
    }
  }

  /// The place goes to the next one waiting, if any.
  private func leave() {
    if waiting.isEmpty { underWay = max(underWay - 1, 0) } else { waiting.removeFirst().continuation.resume() }
  }

  /// How many questions are under way, for the tests.
  var questionsUnderWay: Int { underWay }

  // MARK: Health

  /// Until when a tracker rests because it didn't answer other transfers just now, or nil if it may be asked. When the rest is
  /// over, one transfer asks it first while the others wait a little longer.
  func restingUntil(_ tracker: String, family: AddressFamily?, at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
    let key = HealthKey(tracker: tracker, family: family)
    guard let rest = health[key]?.restUntil else { return nil }
    if rest > now { return rest }
    health[key]?.restUntil = now + .seconds(30)
    return nil
  }

  /// Whether a tracker answered at all: silence twice in a row from any transfers lets it rest, longer each time.
  func note(_ tracker: String, family: AddressFamily?, answered: Bool, at now: ContinuousClock.Instant = .now) {
    let key = HealthKey(tracker: tracker, family: family)
    guard !answered else {
      health[key] = nil
      return
    }
    var state = health[key] ?? Health(last: now)
    // Silence long ago doesn't count.
    if now - state.last > .seconds(600) { state.silences = 0 }
    state.silences += 1
    state.last = now
    if state.silences >= 2 { state.restUntil = now + .seconds(min(60 << min(state.silences - 2, 5), 1800)) }
    health[key] = state
    if health.count > 4000 { health = health.filter { now - $0.value.last < .seconds(3600) } }
  }

  // MARK: Keys

  /// What trackers know this installation's transfers by, together with the peer ID (BEP 7 asks for at least 32 bits): the
  /// same for a torrent every time, another one for every torrent, and never zero. With less to recognize, it's another one
  /// in every run of the app, like the peer ID.
  nonisolated func key(for infoHash: Data, hidesClient: Bool) -> UInt32 {
    let secret = hidesClient ? Self.runSecret : installationSecret.withLock { $0 }
    let digest = Array(Hashing.sha1(secret + infoHash))
    let value = UInt32(digest[0]) << 24 | UInt32(digest[1]) << 16 | UInt32(digest[2]) << 8 | UInt32(digest[3])
    // Zero is what clients without a key send.
    return value == 0 ? 0x5357_524C : value
  }

  /// The secret this installation's keys come from, kept by the session.
  nonisolated func useInstallationSecret(_ secret: Data) {
    guard secret.count >= 16 else { return }
    installationSecret.withLock { $0 = secret }
  }

  // MARK: Outside address

  /// Notes the address a tracker saw, if it's one that others could reach.
  func noteOutsideAddress(_ address: String, from tracker: String) {
    let seen = PeerAddress(host: address, port: 1)
    guard PeerAddress.numericHost(address) != nil, seen.isValidPeer, !seen.isLocalNetwork else { return }
    hints.removeAll { $0.tracker == tracker }
    hints.append(AddressHint(address: address, tracker: tracker, date: Date()))
    if hints.count > 32 { hints.removeFirst(hints.count - 32) }
  }

  /// What trackers saw lately, at most one from each, newest last.
  var outsideAddressHints: [AddressHint] { hints }

  // MARK: Scrapes

  /// Asks for the numbers of many torrents, several in each question to a tracker, a few trackers at a time and each in
  /// turn with its announcements. A tracker is asked again after its minimum time between scrapes, at least five minutes.
  func scrape(_ subjects: [ScrapeSubject], network: SessionNetwork?) async -> ScrapeRound {
    let now = ContinuousClock.now
    var byTracker: [String: [(id: TorrentID, hash: Data)]] = [:]
    for subject in subjects where subject.infoHash.count == 20 {
      for tracker in subject.trackers { byTracker[tracker, default: []].append((subject.id, subject.infoHash)) }
    }
    var work: [(tracker: String, client: any TrackerClient, batch: Int, items: [(id: TorrentID, hash: Data)])] = []
    for (tracker, items) in byTracker.sorted(by: { $0.key < $1.key }) {
      let state = scrapes[tracker] ?? ScrapeState(due: now)
      guard state.due <= now, let client = client(for: tracker, network: network), client.scrapeLimit > 0 else { continue }
      let batch = state.singleOnly ? 1 : client.scrapeLimit
      work.append((tracker, client, batch, Array(items.prefix(batch * Self.scrapeQuestionsPerRound))))
      // Nobody else asks it while this round does.
      scrapes[tracker] = ScrapeState(due: now + .seconds(300), singleOnly: state.singleOnly, failures: state.failures)
    }
    var round = ScrapeRound()
    await withTaskGroup(of: (String, [(id: TorrentID, hash: Data)], Result<[Data: TrackerCounts], TrackerError>, Int?).self) { group in
      var next = 0
      func add() {
        guard next < work.count else { return }
        let job = work[next]
        next += 1
        group.addTask {
          var found: [Data: TrackerCounts] = [:]
          var minInterval: Int?
          for start in stride(from: 0, to: job.items.count, by: job.batch) {
            let batch = job.items[start..<min(start + job.batch, job.items.count)].map(\.hash)
            do {
              let answer = try await self.paced(Self.trackerKey(job.tracker), urgent: false) { try await job.client.scrape(batch) }
              found.merge(answer.counts) { $1 }
              minInterval = answer.minInterval ?? minInterval
            } catch {
              // What was found before still counts.
              if found.isEmpty, start == 0 { return (job.tracker, [], .failure(error as? TrackerError ?? .network(error.localizedDescription)), nil) }
              return (job.tracker, Array(job.items[..<start]), .success(found), minInterval)
            }
          }
          return (job.tracker, job.items, .success(found), minInterval)
        }
      }
      for _ in 0..<Self.scrapeTrackersAtOnce { add() }
      while let (tracker, asked, result, minInterval) = await group.next() {
        scraped(tracker, result: result, minInterval: minInterval, into: &round, asked: asked)
        add()
      }
    }
    return round
  }

  private func scraped(
    _ tracker: String, result: Result<[Data: TrackerCounts], TrackerError>, minInterval: Int?, into round: inout ScrapeRound,
    asked: [(id: TorrentID, hash: Data)]
  ) {
    let now = ContinuousClock.now
    var state = scrapes[tracker] ?? ScrapeState(due: now)
    switch result {
    case .success(let counts):
      state.failures = 0
      state.due = now + .seconds(max(minInterval ?? 0, 300))
      for item in asked {
        round.asked[item.id, default: []].insert(tracker)
        round.counts[item.id, default: [:]][tracker] = .some(counts[item.hash])
      }
    case .failure(let error):
      state.failures += 1
      switch error {
      case .unsupported, .badAddress: state.due = now + .seconds(86_400)
      // A tracker that answers, but not to several torrents at once, gets them one by one. One that doesn't even answer
      // that rests for six hours.
      case .failure, .invalidResponse:
        if state.singleOnly { state.due = now + .seconds(21_600) } else {
          state.singleOnly = true
          state.due = now + .seconds(300)
        }
      case .timedOut, .network, .resting: state.due = now + .seconds(min(300 << min(state.failures - 1, 6), 21_600))
      }
    }
    scrapes[tracker] = state
    if scrapes.count > 4000 { scrapes = scrapes.filter { $0.value.due > now } }
  }

  // MARK: The session's loop

  /// Runs the session's round of scrapes and updates of the extra trackers, instead of one from before.
  func run(_ task: Task<Void, Never>) {
    loop?.cancel()
    loop = task
  }

  func stop() {
    loop?.cancel()
    loop = nil
  }

  nonisolated var extraList: ExtraTrackerList { extraListBox.withLock { $0 } }

  nonisolated func setExtraList(_ list: ExtraTrackerList) { extraListBox.withLock { $0 = list } }
}
