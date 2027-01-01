import Foundation

/// What the session does with trackers for all its transfers: the key trackers know this installation by, a round every
/// minute that asks for the numbers of transfers whose numbers are old (scrape), the extra trackers of new public transfers
/// and their list from an address, and another address for one tracker in many transfers at once.
extension TorrentSession {
  /// Where the secret for trackers' keys and the fetched list of extra trackers are kept in the library.
  static let trackerSecretKey = "trackerKeySecret", extraTrackersKey = "extraTrackers"

  /// At the start, before any transfer announces: the secret that keeps keys the same from one run to the next, what was
  /// fetched for the extra trackers last time, and the round of scrapes.
  func startTrackers() async {
    if let saved = try? await database.value(for: Self.trackerSecretKey), saved.count >= 16 {
      trackerScheduler.useInstallationSecret(saved)
    } else {
      let secret = Data.random(count: 32)
      trackerScheduler.useInstallationSecret(secret)
      try? await database.setValue(secret, for: Self.trackerSecretKey)
    }
    if let data = try? await database.value(for: Self.extraTrackersKey), let list = try? JSONDecoder().decode(ExtraTrackerList.self, from: data) {
      trackerScheduler.setExtraList(list)
    }
    let round = Task { [weak self] in
      // Announcements go first.
      try? await Task.sleep(for: .seconds(20))
      while !Task.isCancelled {
        // Not kept while it sleeps, so that a session that's gone isn't held on to, and the round ends with it.
        do {
          guard let session = self else { return }
          await session.trackerRound()
        }
        try? await Task.sleep(for: .seconds(60))
      }
    }
    await trackerScheduler.run(round)
  }

  /// Every minute: the extra trackers' list once a day, and numbers for transfers whose trackers' numbers are older than half
  /// an hour, also for those that don't run if the person allows it. Not on mobile data or while the system saves data,
  /// and not while the route waits.
  func trackerRound() async {
    let settings = configuration.trackers
    let isSaving = connectionFacts().isMobile || network.factory.monitor.current.isConstrained
    guard !isSaving, networkAvailable.withLock({ $0 }), network.routeIsReady.withLock({ $0 }) else { return }
    if !settings.listAddress.isEmpty { _ = await updateExtraTrackers(settings, force: false) }
    await scrapeRound(includesStopped: settings.asksAboutStopped)
  }

  /// Numbers for every transfer whose trackers' numbers are old, several torrents in each question.
  func scrapeRound(includesStopped: Bool) async {
    var subjects: [ScrapeSubject] = []
    for id in order {
      guard let controller = controllers[id], let subject = await controller.scrapeSubject(includesStopped: includesStopped) else { continue }
      subjects.append(subject)
    }
    guard !subjects.isEmpty else { return }
    let found = await trackerScheduler.scrape(subjects, network: network)
    for (id, asked) in found.asked { await controllers[id]?.scraped(found.counts[id] ?? [:], asked: asked) }
  }

  /// Fetches the extra trackers' list when its address is new, once a day, or when asked to. A list that can't be fetched
  /// leaves the one from before, and is tried again after an hour.
  func updateExtraTrackers(_ settings: TrackerSettings, force: Bool) async -> ExtraTrackerList {
    let current = trackerScheduler.extraList
    let address = settings.listAddress
    guard !address.isEmpty else { return current }
    let isNew = current.address != address
    let isOld = current.updated.map { Date().timeIntervalSince($0) > 86_400 } ?? true
    let triedLately = current.tried.map { Date().timeIntervalSince($0) < 3600 } ?? false
    guard force || isNew || (isOld && !triedLately) else { return current }
    var list = await ExtraTrackerList.fetch(address, router: network.router.withLock { $0 })
    if list.problem != nil, !isNew {
      list.trackers = current.trackers
      list.updated = current.updated
    }
    trackerScheduler.setExtraList(list)
    if let data = try? JSONEncoder().encode(list) { try? await database.setValue(data, for: Self.extraTrackersKey) }
    return list
  }

  /// A new address for the list is fetched at once.
  func trackerSettingsChanged(from old: TrackerSettings, to new: TrackerSettings) {
    guard new.listAddress != old.listAddress, !new.listAddress.isEmpty else { return }
    Task { _ = await updateExtraTrackers(new, force: true) }
  }

  /// The tiers of a transfer that's being added: shuffled in each tier (BEP 12), and for a public torrent with the extra
  /// trackers after them, each in a tier of its own. A private torrent only ever has its own (BEP 27).
  func newTiers(_ tiers: [[String]], addsExtras: Bool) -> [[String]] {
    var result = tiers.map { $0.shuffled() }
    guard addsExtras else { return result }
    var known = Set(result.joined().map(TrackerURL.identity))
    for extra in trackerScheduler.extraTrackers(configuration.trackers) where known.insert(TrackerURL.identity(extra)).inserted {
      result.append([extra])
    }
    return result
  }

  /// The outside addresses trackers saw lately (BEP 24), as hints for the connection check. One alone proves nothing.
  func trackerAddressHints() async -> [AddressHint] { await trackerScheduler.outsideAddressHints }

  // MARK: For the apps

  /// The list of extra trackers from its address, and how fetching it went.
  public func extraTrackerList() -> ExtraTrackerList { trackerScheduler.extraList }

  /// Fetches the list of extra trackers again now, from this address or from the one in the settings.
  public func updateExtraTrackers(from address: String? = nil) async -> ExtraTrackerList {
    var settings = configuration.trackers
    if let address { settings.listAddress = address.trimmingCharacters(in: .whitespacesAndNewlines) }
    return await updateExtraTrackers(settings, force: true)
  }

  /// Gives one tracker another address in many transfers at once, matched without logins: every transfer that has it, or
  /// only these. Its login stays unless the new address has one of its own.
  /// - Returns: How many transfers had it.
  @discardableResult
  public func replaceTracker(_ old: String, with new: String, in ids: [TorrentID]? = nil) async -> Int {
    let address = new.trimmingCharacters(in: .whitespacesAndNewlines)
    guard TrackerURL.isSupported(address), !old.isEmpty else { return 0 }
    var changed = 0
    for id in ids ?? order {
      if await controllers[id]?.replaceTracker(old, with: address) == true { changed += 1 }
    }
    return changed
  }
}
