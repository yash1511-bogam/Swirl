import Foundation

/// What a transfer keeps about its trackers while it runs.
struct TransferTrackers: Sendable {
  /// Whether trackers know that every piece is here: from the start, or since they were told "completed". That goes once,
  /// and never for what was complete when the transfer started (BEP 3).
  var toldComplete = false
  /// Trackers of a link that was added again while its metadata was on its way. Only that says whether the torrent is
  /// private, and only a public one gets them (BEP 27).
  var held: [String] = []
}

/// How a transfer works with its trackers: announcing, which its TrackerAnnouncer does in turn with every other transfer
/// (TrackerScheduler), numbers for transfers that don't run, other addresses for a tracker, and the extra trackers of a
/// magnet link once it's known to be public. Logins in trackers' addresses never leave for anything but the tracker.
///
/// Trackers hear what's missing of the whole torrent, also of skipped files. A transfer that has every file it wants but
/// not all of them is a partial seed: it says "paused" with its regular announcements (BEP 21), never "completed", and the
/// DHT doesn't hear that it's a seed (TorrentController+DHT.swift).
extension TorrentController {
  func announceParameters(event: TrackerEvent) -> AnnounceRequest {
    let left: Int64 = info == nil ? 1 : missingBytes
    // A partial seed says so with every regular announcement, so that trackers don't count it as downloading (BEP 21).
    let event: TrackerEvent = event == .none && left > 0 && isFinished ? .paused : event
    // Each kind of address hears its own port: over IPv4 the router's while it forwards one, over IPv6 the local one.
    let ipv4Port = environment.announcedPort(.tcp, .ipv4), ipv6Port = environment.announcedPort(.tcp, .ipv6)
    return AnnounceRequest(
      infoHash: infoHashes.wire, peerID: ourPeerID, port: ipv4Port,
      uploaded: resume.uploadedTotal, downloaded: resume.downloadedTotal, left: left, event: event,
      numWant: peers.count < maxPeers / 2 ? 200 : 30, key: environment.trackerScheduler.key(for: infoHashes.wire, hidesClient: hidesClient),
      hidesClient: hidesClient, ipv6Port: ipv6Port == ipv4Port ? nil : ipv6Port)
  }

  /// Bytes of the torrent that aren't here (BEP 3's `left`), those of skipped files too: a tracker takes 0 for a seed. Pieces
  /// all have the same size but the last, so this needs no walk through them.
  var missingBytes: Int64 {
    guard let info, info.pieceCount > 0 else { return 0 }
    guard let have = picker?.have, have.count == info.pieceCount else { return info.spanLength }
    let last = info.pieceCount - 1
    var here = Int64(have.setCount) * Int64(info.pieceLength)
    if have[last] { here -= Int64(info.pieceLength - info.pieceSize(last)) }
    return min(max(info.spanLength - here, 0), info.spanLength)
  }

  /// Whether every piece of the torrent is here, also of files that were skipped: only then is this a seed to trackers and
  /// the DHT. A download that has only the files it wants is a partial seed.
  var hasEverything: Bool { isFinished && picker?.have.isComplete == true }

  /// "completed" for trackers once every piece is here, which they hear once. A download of only some of the files
  /// doesn't send it: it never completes the torrent.
  func announceIfComplete() {
    guard hasEverything, !trackerUse.toldComplete else { return }
    trackerUse.toldComplete = true
    announce(event: .completed)
  }

  /// - Parameter urgent: The person asked for it, so it doesn't wait behind what other transfers have for the same tracker.
  func announce(event: TrackerEvent, urgent: Bool = false) {
    guard isRunning || event == .stopped else { return }
    isAnnouncing = true
    let request = announceParameters(event: event)
    // What was complete when the transfer started wasn't downloaded now: trackers don't hear "completed" for it.
    if event == .started { trackerUse.toldComplete = request.left == 0 }
    let trackers = self.trackers
    let allTiers = environment.configuration().announceToAllTiers
    // A transfer that was just added is waited for, a finished download is news.
    let isUrgent = urgent || event == .completed || (event == .started && Date().timeIntervalSince(resume.addedDate) < 600)
    Task { [weak self] in
      await trackers.announceDue(
        infoHash: request.infoHash, peerID: request.peerID, port: request.port, ipv6Port: request.ipv6Port, uploaded: request.uploaded,
        downloaded: request.downloaded, left: request.left, event: request.event, numWant: request.numWant, hidesClient: request.hidesClient,
        key: request.key, allTiers: allTiers, urgent: isUrgent
      ) { [weak self] found in
        await self?.trackerAnswered(found, swarm: trackers.swarmCounts)
      }
      await self?.announceFinished(swarm: trackers.swarmCounts)
    }
  }

  func trackerAnswered(_ found: [PeerAddress], swarm: (seeders: Int?, leechers: Int?)) {
    self.swarm = swarm
    addCandidates(found, source: .tracker)
  }

  func announceFinished(swarm: (seeders: Int?, leechers: Int?)) {
    isAnnouncing = false
    self.swarm = swarm
  }

  /// Tells every tracker that heard the transfer started that it stopped. It can take as long as the slowest one.
  func stoppedAnnouncement() -> Task<Void, Never> {
    let request = announceParameters(event: .stopped)
    let trackers = self.trackers
    return Task {
      await trackers.announceDue(
        infoHash: request.infoHash, peerID: request.peerID, port: request.port, ipv6Port: request.ipv6Port, uploaded: request.uploaded,
        downloaded: request.downloaded, left: request.left, event: .stopped, numWant: 0, hidesClient: request.hidesClient, key: request.key)
    }
  }

  /// "Ask Trackers": every tier again now, as far as the trackers' minimum intervals allow.
  /// - Parameter isNews: What they were told changed, such as the port on the router.
  func reannounce(isNews: Bool = false) async {
    await trackers.reannounce(isNews: isNews)
    lastDHT = nil
    announce(event: .none, urgent: true)
  }

  func addTracker(_ url: String) async {
    guard await trackers.add(url) else { return }
    await saveTrackers()
  }

  /// The trackers of a torrent file or link that was added again, which go to this transfer as other clients do it. A
  /// private torrent only uses its own (BEP 27). Whether a link's torrent is private only its metadata says, so until it
  /// arrives they wait, and go only to a public one.
  /// - Parameter isPrivate: What the torrent file says, whose info dictionary is this transfer's. Nil for a link.
  func mergeTrackers(_ urls: [String], isPrivate fileSays: Bool?) async {
    guard !urls.isEmpty else { return }
    guard let isPrivate = fileSays ?? info?.isPrivate else {
      trackerUse.held = Array((trackerUse.held + urls).prefix(TrackerSettings.limit))
      return
    }
    guard !isPrivate else { return }
    var added = false
    for url in urls.prefix(TrackerSettings.limit) {
      if await trackers.add(url) { added = true }
    }
    if added { await saveTrackers() }
  }

  /// - Parameter url: As shown, without its login, or with it.
  func removeTracker(_ url: String) async {
    guard await trackers.remove(url) else { return }
    await saveTrackers()
  }

  /// Gives a tracker another address, matched with or without its login. Its login stays unless the new address has one.
  /// - Returns: Whether this transfer had it.
  func replaceTracker(_ old: String, with new: String) async -> Bool {
    guard await trackers.replace(old, with: new) else { return false }
    await saveTrackers()
    return true
  }

  private func saveTrackers() async {
    resume.trackers = await trackers.trackerTiers
    resume.internetOnlyTrackers = await trackers.internetOnlyList
    resumeDirty = true
    saveResume()
    environment.stateChanged()
  }

  /// The trackers that go into links people share and into exports: without their logins, each once.
  var sharedTrackers: [String] {
    var seen = Set<String>()
    return resume.trackers.joined().map(TrackerURL.withoutLogin).filter { seen.insert(TrackerURL.identity($0)).inserted }
  }

  // MARK: Numbers

  /// What a scrape round asks about this transfer: its trackers whose numbers are old, or nil. One that doesn't run only
  /// while the person allows it.
  func scrapeSubject(includesStopped: Bool) async -> ScrapeSubject? {
    guard isRunning || includesStopped, errorMessage == nil else { return nil }
    let due = await trackers.scrapeTargets()
    return due.isEmpty ? nil : ScrapeSubject(id: id, infoHash: infoHashes.wire, trackers: due)
  }

  /// What the trackers said about the swarm, which the list shows also while the transfer doesn't run.
  func scraped(_ answers: [String: TrackerCounts?], asked: Set<String>) async {
    await trackers.scraped(answers, asked: asked)
    let counts = await trackers.swarmCounts
    guard counts.seeders != swarm.seeders || counts.leechers != swarm.leechers else { return }
    swarm = counts
    if let seeds = counts.seeders { rememberSwarm(seeds: seeds) }
    environment.stateChanged()
  }

  // MARK: Extra trackers

  /// A magnet link doesn't say whether its torrent is private, so its extra trackers wait for the metadata, and only a
  /// public torrent gets them (BEP 27). So do the trackers of links that were added again meanwhile.
  func trackersMetadataArrived(_ info: TorrentInfo) {
    let held = trackerUse.held
    trackerUse.held = []
    guard !info.isPrivate else { return }
    let settings = environment.configuration().trackers
    let extras = environment.trackerScheduler.extraTrackers(settings)
    guard !extras.isEmpty || !held.isEmpty else { return }
    Task { [weak self] in await self?.addExtraTrackers(held + extras) }
  }

  private func addExtraTrackers(_ extras: [String]) async {
    guard info?.isPrivate == false else { return }
    var added = false
    for url in extras {
      if await trackers.add(url) { added = true }
    }
    if added { await saveTrackers() }
  }
}
