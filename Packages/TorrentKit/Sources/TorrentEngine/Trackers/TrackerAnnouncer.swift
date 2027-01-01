import Foundation

/// Announces one torrent to its trackers, following BEP 12's tiers.
///
/// Every tier is announced to at the same time, or with `allTiers` off, one after the other until one works. Within a tier
/// the trackers are tried in their order, which is shuffled when the announcer reads them, and one that answers moves to the
/// front. A tracker that doesn't answer delays nothing: after `patience` the next one is asked as well, and the first answer
/// counts. Trackers are announced to over IPv4 and over IPv6 each by itself (BEP 7), and a tier is done once both kinds of
/// address have an answer. An HTTP tracker with one kind only, or through a proxy, goes the way the system chooses, which
/// counts for both. Each announcement says the port of the kind of address it goes over (`AnnounceRequest.port(over:)`):
/// the router's for IPv4 can be another than the local one for IPv6.
///
/// Each tracker keeps its own wishes: its interval and minimum interval, its warning and its ID for this client. One that
/// failed waits longer each time, and one that didn't answer other transfers either isn't asked again yet (TrackerScheduler).
actor TrackerAnnouncer {
  /// One tracker over one kind of address, or once the way the system chooses.
  struct Endpoint: Sendable {
    var family: AddressFamily?
    var status: TrackerStatus.Family
    /// When it's announced to next. Nil: as soon as its tier is.
    var due: ContinuousClock.Instant?
    var minInterval: Duration = .zero
    var lastAnswer: ContinuousClock.Instant?
    var failures = 0
    /// It heard that the transfer started, so it's told when it stops.
    var isAnnounced = false
    var isBusy = false
    /// Something it was just being told isn't right any more, such as the port: it's told again as soon as it may be.
    var wantsAgain = false

    init(family: AddressFamily?) {
      self.family = family
      status = TrackerStatus.Family(family: family)
    }

    /// The kinds of address an announcement here counts for.
    var covers: Set<AddressFamily> { family.map { [$0] } ?? [.ipv4, .ipv6] }

    /// Whether the tracker's minimum interval since its last answer is over.
    func mayAnnounce(at now: ContinuousClock.Instant) -> Bool { lastAnswer.map { now - $0 >= minInterval } ?? true }
  }

  struct Tracker: Sendable {
    var url: String
    var endpoints: [Endpoint] = []
    var trackerID: String?
    var warning: String?
    var downloaded: Int?
    /// From a scrape, or nil while there's none.
    var counts: TrackerCounts?
    /// When its numbers are asked for again. Nil: at the next round.
    var scrapeDue: ContinuousClock.Instant?

    init(url: String) { self.url = url }
  }

  private var tiers: [[String]]
  private var trackers: [String: Tracker] = [:]
  /// The session's sockets, which UDP trackers share. Nil for an announcer of its own, such as in a test.
  private let network: SessionNetwork?
  private let scheduler: TrackerScheduler
  /// How long a tracker gets before the next one in its tier is asked as well.
  private let patience: Duration
  /// For announcers that aren't given a key, such as in a test.
  private let ownKey = UInt32.random(in: 1 ... .max)
  /// The next round asks every tier, as far as the trackers' minimum intervals allow.
  private var forcesNext = false
  /// Trackers that only go to the internet, by identity: see TrackerHTTP+Internet.swift.
  var internetOnly: Set<String> = []

  /// How long a transfer's numbers from a scrape are good for.
  static let scrapeInterval: Duration = .seconds(1800)

  init(
    tiers: [[String]], network: SessionNetwork? = nil, scheduler: TrackerScheduler = .standalone, patience: Duration = .seconds(5),
    internetOnly: Set<String> = []
  ) {
    var seen = Set<String>(), kept: [[String]] = []
    for tier in tiers {
      // BEP 12: in a random order, so that the transfers of everyone with this torrent don't all ask the first one.
      let urls = tier.filter { TrackerURL.isSupported($0) && seen.insert(TrackerURL.identity($0)).inserted }.shuffled()
      if !urls.isEmpty { kept.append(urls) }
    }
    self.tiers = kept
    self.network = network
    self.scheduler = scheduler
    self.patience = patience
    self.internetOnly = internetOnly.intersection(seen)
    for url in kept.joined() { trackers[url] = Tracker(url: url) }
  }

  var trackerTiers: [[String]] { tiers }

  // MARK: Status

  var allStatuses: [TrackerStatus] {
    tiers.enumerated().flatMap { index, tier in tier.compactMap { url in trackers[url].map { status($0, tier: index) } } }
  }

  private func status(_ tracker: Tracker, tier: Int) -> TrackerStatus {
    var status = TrackerStatus(url: TrackerURL.withoutLogin(tracker.url), tier: tier)
    status.hasLogin = TrackerURL.hasLogin(tracker.url)
    let families = tracker.endpoints.map(\.status)
    status.families = families
    let rank: [TrackerStatus.State: Int] = [.working: 4, .updating: 3, .failed: 2, .notContacted: 1, .disabled: 0]
    let best = families.max { rank[$0.state, default: 0] < rank[$1.state, default: 0] }
    let working = families.filter { $0.state == .working }
    status.state = best?.state ?? .notContacted
    status.seeders = working.compactMap(\.seeders).max()
    status.leechers = working.compactMap(\.leechers).max()
    status.peersReceived = families.reduce(0) { $0 + $1.peersReceived }
    status.lastAnnounce = families.compactMap(\.lastAnnounce).max()
    status.nextAnnounce = families.compactMap(\.nextAnnounce).min()
    status.responseTime = best?.responseTime
    status.message = status.state == .failed ? families.first { $0.state == .failed }?.message : nil
    status.warning = status.state == .working ? tracker.warning : nil
    status.downloaded = tracker.downloaded
    // The numbers of a scrape, where they're newer than those of an announcement.
    if let counts = tracker.counts, counts.date >= (status.lastAnnounce ?? .distantPast) || status.state != .working {
      status.seeders = counts.seeders ?? status.seeders
      status.leechers = counts.leechers ?? status.leechers
      status.downloaded = counts.downloaded ?? status.downloaded
      status.countedAt = counts.date
    }
    return status
  }

  /// The swarm as trackers count it, for the torrent list: the largest numbers of those that work, or else of scrapes.
  var swarmCounts: (seeders: Int?, leechers: Int?) {
    let shown = allStatuses
    let working = shown.filter { $0.state == .working }
    let counted = working.isEmpty ? shown.filter { $0.countedAt != nil } : working
    return (counted.compactMap(\.seeders).max(), counted.compactMap(\.leechers).max())
  }

  // MARK: Changes

  /// Adds a tracker at the end of a tier, or in a tier of its own. False if it's there already, also with another login.
  @discardableResult
  func add(_ url: String, tier requested: Int? = nil) -> Bool {
    let identity = TrackerURL.identity(url)
    guard TrackerURL.isSupported(url), !trackers.keys.contains(where: { TrackerURL.identity($0) == identity }) else { return false }
    let tier = min(max(requested ?? tiers.count, 0), tiers.count)
    if tier == tiers.count { tiers.append([url]) } else { tiers[tier].append(url) }
    trackers[url] = Tracker(url: url)
    // Whoever adds it now chose it, as it is (`keepToTheInternet` marks it again for a device from afar).
    internetOnly.remove(identity)
    return true
  }

  /// Removes a tracker by its address, with or without its login. False if it had none of that address.
  @discardableResult
  func remove(_ shown: String) -> Bool {
    let identity = TrackerURL.identity(shown)
    let gone = trackers.keys.filter { TrackerURL.identity($0) == identity }
    guard !gone.isEmpty else { return false }
    for url in gone { trackers[url] = nil }
    tiers = tiers.map { $0.filter { !gone.contains($0) } }.filter { !$0.isEmpty }
    internetOnly.remove(identity)
    return true
  }

  /// Gives a tracker another address in the same place of its tier, matched with or without its login. A login stays unless
  /// the new address has one of its own. False if it had none of that address.
  @discardableResult
  func replace(_ shown: String, with new: String) -> Bool {
    let identity = TrackerURL.identity(shown)
    guard TrackerURL.isSupported(new), let old = trackers.keys.first(where: { TrackerURL.identity($0) == identity }) else { return false }
    let address = TrackerURL.hasLogin(new) ? new : TrackerURL.with(login: TrackerURL.login(old), new)
    guard address != old else { return true }
    let target = TrackerURL.identity(address)
    // The new address may be there already, then it simply stays where it is.
    if trackers.keys.contains(where: { $0 != old && TrackerURL.identity($0) == target }) { return remove(old) }
    trackers[old] = nil
    trackers[address] = Tracker(url: address)
    tiers = tiers.map { $0.map { $0 == old ? address : $0 } }
    return true
  }

  /// The next round asks every tier, as far as their minimum intervals allow, also those that failed a moment ago.
  /// - Parameter isNews: What they were told changed, such as the port others reach this device on. One that's being asked
  ///   just now, or that may not be asked yet, then hears it as soon as it may, and not only with its next regular turn.
  func reannounce(isNews: Bool = false) {
    forcesNext = true
    for url in trackers.keys {
      updateEndpoints(url) { endpoint in
        if isNews, endpoint.isBusy {
          endpoint.wantsAgain = true
        } else if endpoint.status.state != .working {
          endpoint.due = nil
        } else if isNews, let answer = endpoint.lastAnswer {
          let allowed = answer + endpoint.minInterval
          endpoint.due = min(endpoint.due ?? allowed, allowed)
        }
      }
    }
  }

  /// Forgets failures, for example when the network comes back, and asks every tier again.
  func resetBackoff() {
    forcesNext = true
    for url in trackers.keys {
      updateEndpoints(url) {
        $0.failures = 0
        $0.due = nil
      }
    }
  }

  /// When a tracker is announced to next, for tests.
  func nextRound(_ url: String) -> ContinuousClock.Instant? { trackers[url]?.endpoints.compactMap(\.due).min() }

  private func updateEndpoints(_ url: String, _ change: (inout Endpoint) -> Void) {
    guard var tracker = trackers[url] else { return }
    for index in tracker.endpoints.indices { change(&tracker.endpoints[index]) }
    trackers[url] = tracker
  }

  // MARK: Announcing

  /// Announces to the tiers whose time has come, or to every one with an event. Hands over peers as soon as each tracker
  /// answers, so that one that takes half a minute to give up on doesn't hold back the others.
  /// - Parameter ipv6Port: The port for announcements over IPv6 where it isn't `port`, which is then IPv4's: the router may
  ///   forward another one than the local one over IPv4, never over IPv6.
  func announceDue(
    infoHash: Data, peerID: Data, port: UInt16, ipv6Port: UInt16? = nil, uploaded: Int64, downloaded: Int64, left: Int64,
    event: TrackerEvent, numWant: Int, hidesClient: Bool = false, key: UInt32 = 0, allTiers: Bool = true, urgent: Bool = false,
    found: @escaping @Sendable ([PeerAddress]) async -> Void = { _ in }
  ) async {
    let request = AnnounceRequest(
      infoHash: infoHash, peerID: peerID, port: port, uploaded: uploaded, downloaded: downloaded, left: left, event: event,
      numWant: event == .stopped ? 0 : numWant, key: key == 0 ? ownKey : key, hidesClient: hidesClient, ipv6Port: ipv6Port)
    if event == .stopped { return await announceStopped(request) }
    let forced = forcesNext || event.isNews
    forcesNext = false
    // An event, such as a finished download or a start after a stop, isn't held back by the trackers' minimum intervals.
    // A partial seed's "paused" is no news: it goes with every regular announcement (BEP 21).
    let urgentEvent = event.isNews
    let due = tiers.indices.filter { isDue(tiers[$0], forced: forced, event: urgentEvent) }
    guard !due.isEmpty else { return }
    if allTiers {
      await withTaskGroup(of: Void.self) { group in
        for index in due {
          group.addTask { _ = await self.announce(tier: index, request, forced: forced, event: urgentEvent, urgent: urgent, found: found) }
        }
      }
    } else {
      // BEP 12: the first tier that works is the one, and the next ones only count while it doesn't.
      for index in tiers.indices {
        if due.contains(index), await announce(tier: index, request, forced: forced, event: urgentEvent, urgent: urgent, found: found) { break }
        if index < tiers.count, tiers[index].contains(where: { hasWorking($0) }) { break }
      }
    }
  }

  private func hasWorking(_ url: String) -> Bool { trackers[url]?.endpoints.contains { $0.status.state == .working } ?? false }

  /// Whether a tier has something to do now: a tracker that was never asked, or a kind of address whose tracker's time has
  /// come, or that has none that works and one that may be asked.
  private func isDue(_ tier: [String], forced: Bool, event: Bool) -> Bool {
    if tier.contains(where: { trackers[$0]?.endpoints.isEmpty ?? false }) { return true }
    return !plan(tier, forced: forced, event: event, at: .now).candidates.isEmpty
  }

  /// Which endpoints of a tier to ask, in order: for each kind of address that needs an answer, the one that works first,
  /// then the others in the tier's order that may be asked now.
  /// - Parameters:
  ///   - forced: Every kind of address needs an answer, as far as the trackers' minimum intervals allow.
  ///   - event: Not even those hold it back.
  private func plan(
    _ tier: [String], forced: Bool, event: Bool, at now: ContinuousClock.Instant
  ) -> (pending: Set<AddressFamily>, candidates: [(url: String, family: AddressFamily?)]) {
    let endpoints = tier.flatMap { url in (trackers[url]?.endpoints ?? []).map { (url: url, endpoint: $0) } }
    var pending = Set<AddressFamily>(), first: [(url: String, family: AddressFamily?)] = []
    for family in AddressFamily.allCases where endpoints.contains(where: { $0.endpoint.covers.contains(family) }) {
      // Another round is asking for this kind of address already.
      if endpoints.contains(where: { $0.endpoint.covers.contains(family) && $0.endpoint.isBusy }) { continue }
      if let winner = endpoints.first(where: { $0.endpoint.covers.contains(family) && $0.endpoint.status.state == .working }) {
        let isTime = event || (forced ? winner.endpoint.mayAnnounce(at: now) : (winner.endpoint.due ?? now) <= now)
        guard isTime else { continue }
        pending.insert(family)
        if !first.contains(where: { $0.url == winner.url && $0.family == winner.endpoint.family }) { first.append((winner.url, winner.endpoint.family)) }
      } else {
        pending.insert(family)
      }
    }
    var candidates = first
    for item in endpoints where !item.endpoint.isBusy && !item.endpoint.covers.isDisjoint(with: pending) {
      guard !candidates.contains(where: { $0.url == item.url && $0.family == item.endpoint.family }) else { continue }
      guard (item.endpoint.due ?? now) <= now, event || item.endpoint.mayAnnounce(at: now) else { continue }
      candidates.append((item.url, item.endpoint.family))
    }
    return (pending, candidates)
  }

  /// One tier's round. True if it has an answer now.
  private func announce(
    tier index: Int, _ request: AnnounceRequest, forced: Bool, event: Bool, urgent: Bool, found: @escaping @Sendable ([PeerAddress]) async -> Void
  ) async -> Bool {
    guard tiers.indices.contains(index) else { return false }
    for url in tiers[index] { await refreshEndpoints(url) }
    guard tiers.indices.contains(index) else { return false }
    let planned = plan(tiers[index], forced: forced, event: event, at: .now)
    var pending = planned.pending
    let candidates = planned.candidates
    guard !candidates.isEmpty else { return tiers[index].contains { hasWorking($0) } }
    var answered = false
    enum Outcome: Sendable {
      case answer(covers: Set<AddressFamily>, worked: Bool)
      case patience(covers: Set<AddressFamily>)
    }
    await withTaskGroup(of: Outcome.self) { group in
      var started = Set<Int>(), running = 0
      // How many questions under way count for each kind of address.
      var asking: [AddressFamily: Int] = [:]
      /// Asks the next tracker in the tier's order for each of these kinds of address that still needs an answer. Unless
      /// a backup is wanted, not for a kind that's being asked for already.
      func launch(_ families: Set<AddressFamily>, backup: Bool) {
        for family in AddressFamily.allCases where families.contains(family) && pending.contains(family) {
          guard backup || asking[family, default: 0] == 0 else { continue }
          // A loop, because a closure here wouldn't belong to the actor, and `endpoint` does.
          var next: Int?
          for index in candidates.indices where !started.contains(index) {
            guard let point = endpoint(candidates[index].url, candidates[index].family), point.covers.contains(family), !point.isBusy else { continue }
            next = index
            break
          }
          guard let index = next else { continue }
          started.insert(index)
          let candidate = candidates[index]
          let covers = endpoint(candidate.url, candidate.family)?.covers ?? [family]
          markBusy(candidate.url, candidate.family)
          running += 1
          for covered in covers { asking[covered, default: 0] += 1 }
          group.addTask {
            let worked = await self.attempt(candidate.url, candidate.family, request, urgent: urgent, found: found)
            return .answer(covers: covers, worked: worked)
          }
          // The next one is asked too if this one takes too long.
          group.addTask { [patience] in
            try? await Task.sleep(for: patience)
            return .patience(covers: covers)
          }
        }
      }
      launch(pending, backup: false)
      while running > 0, let outcome = await group.next() {
        switch outcome {
        case .patience(let covers):
          launch(covers, backup: true)
        case .answer(let covers, let worked):
          running -= 1
          for covered in covers { asking[covered, default: 1] -= 1 }
          if worked {
            answered = true
            pending.subtract(covers)
          } else {
            launch(covers, backup: false)
          }
        }
      }
      // Once nothing waits for an answer, no more are asked, but those that were asked still say how it went.
      group.cancelAll()
    }
    return answered || (tiers.indices.contains(index) && tiers[index].contains { hasWorking($0) })
  }

  private func endpoint(_ url: String, _ family: AddressFamily?) -> Endpoint? { trackers[url]?.endpoints.first { $0.family == family } }

  private func markBusy(_ url: String, _ family: AddressFamily?) {
    change(url, family) {
      $0.isBusy = true
      $0.status.state = .updating
    }
  }

  private func change(_ url: String, _ family: AddressFamily?, _ update: (inout Endpoint) -> Void) {
    guard var tracker = trackers[url], let index = tracker.endpoints.firstIndex(where: { $0.family == family }) else { return }
    update(&tracker.endpoints[index])
    trackers[url] = tracker
  }

  /// The kinds of address a tracker is announced to over now. Those that went away are dropped, new ones added.
  private func refreshEndpoints(_ url: String) async {
    guard let tracker = trackers[url], !tracker.endpoints.contains(where: \.isBusy) else { return }
    guard let client = await scheduler.client(for: url, network: network) else {
      // An address no client can use, such as a UDP tracker's without a port, is only tried again after a day.
      guard trackers[url]?.endpoints.isEmpty == true else { return }
      trackers[url]?.endpoints = [Endpoint(family: nil)]
      failed(url, nil, .badAddress, event: .none, retry: .now + .seconds(86_400), counts: false)
      return
    }
    let families = await client.families()
    guard var current = trackers[url], !current.endpoints.contains(where: \.isBusy) else { return }
    let kept = current.endpoints.filter { families.contains($0.family) }
    current.endpoints = families.map { family in kept.first { $0.family == family } ?? Endpoint(family: family) }
    trackers[url] = current
  }

  /// Announces to one tracker over one kind of address, and notes how it went. True if it answered.
  private func attempt(
    _ url: String, _ family: AddressFamily?, _ base: AnnounceRequest, urgent: Bool, found: @Sendable ([PeerAddress]) async -> Void
  ) async -> Bool {
    let key = TrackerScheduler.trackerKey(url)
    if let rest = await scheduler.restingUntil(key, family: family) {
      failed(url, family, TrackerError.resting, event: base.event, retry: rest, counts: false)
      return false
    }
    guard let client = await scheduler.client(for: url, network: network), let current = endpoint(url, family) else {
      failed(url, family, TrackerError.unsupported, event: base.event, retry: nil, counts: true)
      return false
    }
    var request = base
    request.family = family
    request.trackerID = trackers[url]?.trackerID
    request.keepsToTheInternet = keepsToTheInternet(url)
    // A tracker that never heard of the transfer hears that it started, also later, and also when it has just finished.
    if !current.isAnnounced { request.event = .started }
    let message = request
    do {
      let (response, elapsed) = try await scheduler.paced(key, urgent: urgent) { () async throws -> (AnnounceResponse, Duration) in
        let started = ContinuousClock.now
        let response = try await client.announce(message)
        return (response, ContinuousClock.now - started)
      }
      await scheduler.note(key, family: family, answered: true)
      if let seen = response.externalAddress { await scheduler.noteOutsideAddress(seen, from: key) }
      answered(url, family, response, event: message.event, after: elapsed)
      let peers = handedOver(response.peers, from: url)
      if !peers.isEmpty { await found(peers) }
      return true
    } catch {
      let failure = error as? TrackerError ?? .network(error.localizedDescription)
      // A tracker that answers with an error is there, and other transfers may ask it.
      await scheduler.note(key, family: family, answered: !failure.isSilence)
      failed(url, family, failure, event: message.event, retry: nil, counts: true)
      return false
    }
  }

  private func answered(_ url: String, _ family: AddressFamily?, _ response: AnnounceResponse, event: TrackerEvent, after elapsed: Duration) {
    let now = ContinuousClock.now, date = Date()
    let minimum = Duration.seconds(response.minInterval ?? 0)
    change(url, family) { endpoint in
      let wait = endpoint.wantsAgain ? minimum : max(Duration.seconds(response.interval), minimum)
      endpoint.wantsAgain = false
      endpoint.isBusy = false
      endpoint.failures = 0
      endpoint.lastAnswer = now
      endpoint.minInterval = minimum
      endpoint.isAnnounced = event != .stopped
      endpoint.due = now + wait
      endpoint.status.state = .working
      endpoint.status.seeders = response.seeders
      endpoint.status.leechers = response.leechers
      endpoint.status.peersReceived = response.peers.count
      endpoint.status.lastAnnounce = date
      endpoint.status.nextAnnounce = date.addingTimeInterval(TimeInterval(wait.components.seconds))
      endpoint.status.responseTime = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
      endpoint.status.message = nil
      // Where the system chose the way, the tracker's answer may say which it was.
      if endpoint.family == nil { endpoint.status.family = response.family }
    }
    guard var tracker = trackers[url] else { return }
    tracker.trackerID = response.trackerID ?? tracker.trackerID
    tracker.warning = response.warning
    tracker.downloaded = response.downloaded ?? tracker.downloaded
    trackers[url] = tracker
    // BEP 12: the one that answered moves to the front of its tier.
    if let index = tiers.firstIndex(where: { $0.contains(url) }), let position = tiers[index].firstIndex(of: url), position > 0 {
      tiers[index].remove(at: position)
      tiers[index].insert(url, at: 0)
    }
  }

  /// - Parameters:
  ///   - retry: When to try again, if it's known, such as the end of a rest.
  ///   - counts: Whether it counts as one more failure, which lets it wait longer next time.
  private func failed(_ url: String, _ family: AddressFamily?, _ error: TrackerError, event: TrackerEvent, retry: ContinuousClock.Instant?, counts: Bool) {
    ProblemLog.note(.tracker, error)
    let now = ContinuousClock.now
    change(url, family) { endpoint in
      if counts { endpoint.failures += 1 }
      // Longer each time, up to an hour, and a little different for every transfer so that they don't come back together.
      let backoff = Duration.seconds(Double(min(60 << min(max(endpoint.failures, 1), 6), 3600)) * Double.random(in: 0.9...1.1))
      let next = max(retry ?? now + backoff, endpoint.lastAnswer.map { $0 + endpoint.minInterval } ?? now)
      endpoint.isBusy = false
      endpoint.wantsAgain = false
      endpoint.due = next
      if event == .stopped { endpoint.isAnnounced = false }
      endpoint.status.state = .failed
      endpoint.status.lastAnnounce = Date()
      endpoint.status.nextAnnounce = Date().addingTimeInterval(TimeInterval((next - now).components.seconds))
      endpoint.status.message = error.localizedDescription
    }
  }

  /// Tells every tracker that heard the transfer started that it stopped, all at once: when the app quits, they get only a moment.
  private func announceStopped(_ request: AnnounceRequest) async {
    var targets: [(url: String, family: AddressFamily?)] = []
    for (url, tracker) in trackers {
      for endpoint in tracker.endpoints where endpoint.isAnnounced { targets.append((url, endpoint.family)) }
      updateEndpoints(url) {
        $0.status.nextAnnounce = nil
        $0.due = nil
      }
    }
    for target in targets { change(target.url, target.family) { $0.isAnnounced = false } }
    guard !targets.isEmpty else { return }
    await withTaskGroup(of: Void.self) { group in
      for target in targets {
        let key = TrackerScheduler.trackerKey(target.url)
        guard await scheduler.restingUntil(key, family: target.family) == nil, let client = await scheduler.client(for: target.url, network: network)
        else { continue }
        var stopped = request
        stopped.family = target.family
        stopped.trackerID = trackers[target.url]?.trackerID
        stopped.keepsToTheInternet = keepsToTheInternet(target.url)
        let message = stopped
        group.addTask { _ = try? await client.announce(message) }
      }
    }
  }

  // MARK: Numbers

  /// The trackers whose numbers for this torrent are old enough to be asked for again. Not those that only go to the internet:
  /// a scrape asks for many transfers at once, and only an announcement checks where it goes for this one.
  func scrapeTargets(at now: ContinuousClock.Instant = .now) -> [String] {
    tiers.joined().filter { url in (trackers[url]?.scrapeDue ?? now) <= now && !keepsToTheInternet(url) }
  }

  /// What a scrape round found: numbers from those that answered, nil from those that don't know the torrent. Those that
  /// were asked wait half an hour either way.
  func scraped(_ answers: [String: TrackerCounts?], asked: Set<String>, at now: ContinuousClock.Instant = .now) {
    for url in asked where trackers[url] != nil {
      trackers[url]?.scrapeDue = now + Self.scrapeInterval
      if let answer = answers[url] { trackers[url]?.counts = answer }
    }
  }
}
