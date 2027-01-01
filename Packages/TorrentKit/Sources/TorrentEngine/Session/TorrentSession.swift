import Foundation
import Network
import OSLog
import Synchronization

public struct SessionUpdate: Sendable {
  public var torrents: [TorrentSnapshot]
  public var statistics: SessionStatistics
  /// What the session does with files besides moving data: see TransferWork.swift.
  public var work: SessionWork

  public init(torrents: [TorrentSnapshot], statistics: SessionStatistics, work: SessionWork = SessionWork()) {
    self.torrents = torrents
    self.statistics = statistics
    self.work = work
  }
}

public enum SessionError: Error, LocalizedError, Sendable {
  case duplicate(String)
  case notFound
  case invalidTorrent(String)

  public var errorDescription: String? {
    switch self {
    case .duplicate(let name): String(localized: "“\(name)” is already in your transfers.")
    case .notFound: String(localized: "The torrent no longer exists.")
    case .invalidTorrent(let why): why
    }
  }
}

/// The BitTorrent engine's entry point. The app talks only to this actor.
public actor TorrentSession {
  public nonisolated let events: AsyncStream<SessionEvent>
  let eventContinuation: AsyncStream<SessionEvent>.Continuation
  var updateContinuations: [UUID: AsyncStream<SessionUpdate>.Continuation] = [:]

  let configurationBox: Locked<SessionConfiguration>
  let portBox = Locked<UInt16>(0)
  let mseTable = Locked<[Data: Data]>([:])
  let doorway = Doorway()
  /// Whether people already know that the library can't be read or saved.
  let hasReportedLibrary = Locked(false)
  let places = Places()
  /// Batches, moves of files and what happens after finishing: see TorrentSession+Categories.swift.
  let categoryWork = CategoryWork()
  /// Moves, unpacking and batches while they go on, for keeping devices awake and for "When everything is done": see TransferWork.swift.
  let busyWork = BusyWork()
  /// The memory that everything on its way is counted in: pieces, uploads, and blocks for peers.
  public nonisolated let memoryBudget: MemoryBudget
  /// The cache for uploads, how fast checks may go, and the look for due regular checks: see TorrentSession+Checking.swift.
  let reading: DiskReading
  var memoryState = SessionMemory()
  let networkAvailable = Locked<Bool>(true)
  var controllers: [TorrentID: TorrentController] = [:]
  var order: [TorrentID] = []
  let database: ResumeDatabase
  let destinations = Locked<@Sendable (String) -> TorrentDestinationResult>({ _ in .unavailable(message: "") })
  let peerID = PeerIdentity.generate()
  let globalDownload = RateLimiter()
  let globalUpload = RateLimiter()
  /// What all transfers send to the cloud together, within its own limit.
  let cloudUpload: RateLimiter
  /// What was read from each account in the cloud this month, for seeding from there: TorrentSession+CloudSeeding.swift.
  nonisolated let cloudReads = CloudReadLedger()
  let connections: ConnectionBudget
  /// The listener, the shared UDP sockets, the DHT and Local Peer Discovery: see TorrentSession+Network.swift. They follow the
  /// route the apps configure from the start (TorrentSession+Route.swift), behind the blocklists and bans.
  let network: SessionNetwork
  var streamServer: StreamServer?
  var loopTask: Task<Void, Never>?
  /// The change of settings that's applied now, or was last, which the next one waits for.
  var configurationChange: Task<Void, Never>?
  var wakeContinuation: CheckedContinuation<Void, Never>?
  var needsQueueUpdate = true
  var lastPublished: SessionUpdate?
  /// How many calls to `remove` are under way.
  var removals = 0
  var statistics = SessionStatistics()
  var allTimeBase: (down: Int64, up: Int64) = (0, 0)
  var lastLPD = ContinuousClock.now - .seconds(600)
  /// Slow transfers, time plans, conditions, mobile data and the history: see TorrentSession+Queue.swift.
  var queue = SessionQueue()
  /// The upload speed that Swirl finds by itself: see TorrentSession+Seeding.swift.
  var uploadTuning = SessionUploadTuning()
  /// The connection check's signs from before, and the check from outside: see TorrentSession+Reachability.swift.
  let reachability = SessionReachability()
  var started = false
  let logger = Logger(subsystem: "Swirl", category: "Session")
  /// What every transfer's announcing shares, and the round of scrapes: see TorrentSession+Trackers.swift.
  let trackerScheduler = TrackerScheduler()

  public init(configuration: SessionConfiguration, databaseURL: URL) {
    configurationBox = Locked(configuration)
    cloudUpload = RateLimiter(rate: configuration.cloud.uploadLimit)
    connections = ConnectionBudget(limit: configuration.maxConnections)
    database = ResumeDatabase(url: databaseURL)
    // Its lists are kept next to the library: see TorrentSession+Blocklists.swift.
    let filter = AddressFilter(folder: Self.blocklistFolder(next: databaseURL), settings: configuration.blocklists)
    network = SessionNetwork(factory: NetworkFactory(policy: Self.policy(for: .shared, filter: filter)), addressFilter: filter)
    let budget = MemoryBudget(limit: configuration.memory.ceiling)
    memoryBudget = budget
    reading = DiskReading(memory: budget)
    (events, eventContinuation) = AsyncStream<SessionEvent>.makeStream(bufferingPolicy: .bufferingNewest(100))
  }

  /// Tells how to reach the places that torrents can go to instead of this Mac. Call it before `start`.
  public nonisolated func setDestinations(_ find: @escaping @Sendable (String) -> TorrentDestinationResult) {
    destinations.withLock { $0 = find }
  }

  /// Looks for the places that these torrents go to again. Those whose place is gone stop, and say why.
  public func destinationsChanged(for ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.destinationChanged() }
  }

  public var configuration: SessionConfiguration { configurationBox.withLock { $0 } }

  /// The TCP port accepting peer connections.
  public var listeningPort: UInt16 { portBox.withLock { $0 } }

  // MARK: Startup and shutdown

  public func start() async {
    guard !started else { return }
    started = true
    startMemory()
    // Before any transfer starts, so that only what a forced quit left behind goes.
    PieceSpill.removeLeftovers()
    if let data = try? await database.value(for: "stats"), let totals = try? JSONDecoder().decode([Int64].self, from: data),
      totals.count == 2
    {
      allTimeBase = (totals[0], totals[1])
    }
    // What was counted of mobile data, and what the time plans mean, before the limits apply.
    await startQueue()
    applyLimits()
    // The bans and the lists, before anything connects.
    await startBlocklists()
    // Listener, shared UDP sockets, DHT and Local Peer Discovery, and the watch on the device's network.
    await startNetwork()
    // What port forwarding remembered, and what it tells the session.
    await startPortMapping()
    // The key trackers know this installation by, before any transfer announces, and the round of scrapes.
    await startTrackers()
    // What was read from the cloud this month, before anything seeds from there.
    await startCloudSeeding()

    var library: [StoredTorrent] = [], unreadable: [(id: TorrentID, name: String)]?
    do {
      library = try await database.loadAll()
      unreadable = await database.unreadable
    } catch { reportLibrary(error) }
    for stored in library {
      do {
        try restore(stored)
        await controllers[stored.id]?.keepPlace()
      } catch {
        logger.error("Could not restore \(stored.id.rawValue, privacy: .private(mask: .hash)): \(error.kindForLog, privacy: .public)")
        ProblemLog.note(.library, error)
        unreadable?.append((id: stored.id, name: stored.resume.name))
      }
    }
    if let unreadable { await reportUnreadable(unreadable) }
    // Buffers that transfers kept for later stay, the others' go. Only once the library was read: they may be its.
    if unreadable != nil { PieceSpill.removeLeftovers(keeping: Set(library.compactMap { $0.resume.stream?.buffer?.folder })) }
    // Moves that were interrupted are finished before anything runs.
    await startCategories()
    // Checks that were under way go on from where they got to, and regular checks start when they're due.
    await startChecks()
    loopTask = Task { [weak self] in await self?.runLoop() }
  }

  public func shutdown() async {
    loopTask?.cancel()
    loopTask = nil
    // The router lets go of the port while everything else is saved.
    let unmapping = stopPortMapping()
    network.stopWatching()
    stopMemory()
    // No more scrapes or fetching of the extra trackers' list.
    await trackerScheduler.stop()
    wake()
    // Checks stop where they are, so that what's saved next says where to go on.
    await stopChecks()
    // Batches too, after the transfer they're at, and go on from there at the next start (TorrentSession+Moving.swift).
    await stopBatches()
    // A removal that's under way still has files to delete.
    for _ in 0..<500 where removals > 0 { try? await Task.sleep(for: .milliseconds(10)) }
    let announcements = await withTaskGroup(of: Task<Void, Never>?.self) { group in
      for id in order {
        guard let controller = controllers[id] else { continue }
        group.addTask {
          let stopping = await controller.stop(announce: true)
          await stopping?.save.value
          await controller.persistNow()
          return stopping?.announce
        }
      }
      var tasks: [Task<Void, Never>] = []
      for await task in group { if let task { tasks.append(task) } }
      return tasks
    }
    // The DHT saves the nodes it knows. The shared UDP sockets stay for the last announcements.
    await stopNetwork()
    await stopBlocklists()
    await saveTotals().value
    await cloudReads.flush()
    // What was counted of mobile data, and the history of the last minute.
    await stopQueue()
    await streamServer?.stop()
    // Everything is saved. Trackers get a moment to hear that transfers stopped, but no longer.
    await Self.wait(for: announcements, atMost: .milliseconds(300))
    // Port forwarding had all this time already: a router that doesn't answer doesn't hold up quitting for long.
    await Self.wait(for: [unmapping], atMost: .seconds(1))
    await closeSockets()
    await database.close()
    for (_, continuation) in updateContinuations { continuation.finish() }
    eventContinuation.finish()
    // Whoever waits for batches and what's next after finishing hears that nothing more comes.
    categoryWork.continuation.finish()
  }

  // MARK: Adding and removing

  @discardableResult
  public func add(torrentFile data: Data, options: AddTorrentOptions = AddTorrentOptions()) async throws -> TorrentID {
    let metainfo: Metainfo
    do {
      metainfo = try Metainfo(data: data)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    let id = metainfo.info.infoHashes.id
    if let existing = controllers[id] {
      // Its trackers go to the existing torrent, like other clients do it, but not to a private one (BEP 27). The file's info
      // dictionary is the transfer's, so it says, also while a link's metadata is still on its way.
      await existing.mergeTrackers(metainfo.trackerTiers.flatMap { $0 }, isPrivate: metainfo.info.isPrivate)
      await existing.addFoundWebSeeds(options.webSeeds)
      throw SessionError.duplicate(metainfo.info.name)
    }
    var resume = makeResume(name: metainfo.info.name, options: options)
    resume.webSeeds = Self.webSeeds(of: metainfo, adding: options.webSeeds)
    if !options.filePriorities.isEmpty {
      var priorities = Array(repeating: FilePriority.normal.rawValue, count: metainfo.info.files.count)
      for (index, priority) in options.filePriorities where priorities.indices.contains(index) {
        priorities[index] = priority.rawValue
      }
      resume.filePriorities = priorities
    }
    // Shuffled in each tier (BEP 12), with the extra trackers if it's public.
    resume.trackers = newTiers(metainfo.trackerTiers, addsExtras: !metainfo.info.isPrivate)
    if options.keepsToTheInternet {
      resume.internetOnlyTrackers = Self.identities(metainfo.trackerTiers.flatMap { $0 })
      if !metainfo.dhtNodes.isEmpty { resume.internetOnlyNodes = true }
    }
    if options.destination == nil { resume.needsPlace = true }
    sortIntoCategory(&resume, options: options, info: metainfo.info, trackers: metainfo.trackerTiers.flatMap { $0 })
    let controller = TorrentController(
      infoHashes: metainfo.info.infoHashes, metainfo: metainfo, rawInfo: nil, resume: resume, magnet: nil,
      environment: environment())
    register(controller, id: id, wire: metainfo.info.infoHashes)
    do { try await database.add(id: id, metainfo: data, rawInfo: nil, resume: resume) } catch {
      // It would be gone the next time the app opens.
      unregister(id)
      throw error
    }
    CrashPoints.reach(.transferAdded, at: resume.savePath)
    // Existing data (re-adding a finished download) is found by a quick check.
    await controller.findPlace(isTrusted: options.skipHashCheck)
    eventContinuation.yield(.added(id))
    requestQueueUpdate()
    return id
  }

  @discardableResult
  public func add(magnet: String, options: AddTorrentOptions = AddTorrentOptions()) async throws -> TorrentID {
    let link: MagnetLink
    do {
      link = try MagnetLink(magnet)
    } catch {
      throw SessionError.invalidTorrent(error.localizedDescription)
    }
    let id = link.infoHashes.id
    if let existing = controllers[id] {
      // A private torrent only uses its own trackers (BEP 27), so a link can't add others to it. Whether it's private only
      // its metadata says: until that's here, they wait (TorrentController+Trackers.swift).
      await existing.mergeTrackers(link.trackers, isPrivate: nil)
      // BEP 53: the files the link names are wanted too.
      if let files = link.selectedFiles { await existing.selectMore(files) }
      throw SessionError.duplicate(link.displayName ?? id.rawValue)
    }
    var resume = makeResume(name: link.displayName ?? id.rawValue, options: options)
    // Whether it's public only its metadata says, so extra trackers wait for that (TorrentController+Trackers.swift).
    resume.trackers = newTiers(link.trackers.map { [$0] }, addsExtras: false)
    if options.keepsToTheInternet { resume.internetOnlyTrackers = Self.identities(link.trackers) }
    resume.magnetURI = link.uri
    sortIntoCategory(&resume, options: options, info: nil, trackers: link.trackers)
    let controller = TorrentController(
      infoHashes: link.infoHashes, metainfo: nil, rawInfo: nil, resume: resume, magnet: link, environment: environment())
    register(controller, id: id, wire: link.infoHashes)
    do { try await database.add(id: id, metainfo: nil, rawInfo: nil, resume: resume) } catch {
      unregister(id)
      throw error
    }
    eventContinuation.yield(.added(id))
    requestQueueUpdate()
    return id
  }

  func makeResume(name: String, options: AddTorrentOptions) -> ResumeState {
    let config = configuration
    var resume = ResumeState(name: name, savePath: (options.saveDirectory ?? config.downloadDirectory).path)
    resume.destination = options.destination
    resume.copies = Self.copies(of: options)
    resume.userState = options.startPaused || !config.startTorrentsAutomatically ? .paused : .active
    resume.sequential = options.sequential
    resume.labels = options.labels
    resume.priority = options.priority == .normal ? nil : options.priority.rawValue
    resume.queuePosition = order.count
    resume.ratioLimit = config.defaultRatioLimit
    resume.seedTimeLimitMinutes = config.defaultSeedTimeLimitMinutes
    resume.partEnding = config.disk.tidied.partEnding
    // Files that may be at the place already are looked for there first.
    if options.usesFilesThere, options.destination != nil { resume.cloudSeed = CloudSeedState(looksFirst: true) }
    return resume
  }

  func restore(_ stored: StoredTorrent) throws {
    let metainfo = try stored.metainfo.map { try Metainfo(data: $0) }
    let info = try stored.rawInfo.map { try TorrentInfo.parse(rawInfo: $0) }
    let magnet = stored.resume.magnetURI.flatMap { try? MagnetLink($0) }
    guard let hashes = metainfo?.info.infoHashes ?? info?.infoHashes ?? magnet?.infoHashes else {
      throw SessionError.invalidTorrent(String(localized: "Missing metadata"))
    }
    let controller = TorrentController(
      infoHashes: hashes, metainfo: metainfo, rawInfo: info, resume: stored.resume, magnet: metainfo == nil ? magnet : nil,
      environment: environment())
    register(controller, id: stored.id, wire: hashes)
  }

  func register(_ controller: TorrentController, id: TorrentID, wire hashes: InfoHashes) {
    controllers[id] = controller
    if !order.contains(id) { order.append(id) }
    mseTable.withLock { table in
      for hash in [hashes.v1, hashes.v2Truncated].compactMap({ $0 }) {
        table[Hashing.sha1(Data("req2".utf8) + hash)] = hash
      }
    }
  }

  /// Undoes `register`.
  func unregister(_ id: TorrentID) {
    guard let hashes = controllers.removeValue(forKey: id)?.infoHashes else { return }
    order.removeAll { $0 == id }
    mseTable.withLock { table in
      for hash in [hashes.v1, hashes.v2Truncated].compactMap({ $0 }) { table[Hashing.sha1(Data("req2".utf8) + hash)] = nil }
    }
  }

  /// Tells people that the library can't be read or saved, but not again with every attempt.
  nonisolated func reportLibrary(_ error: any Error) {
    let isKnown = hasReportedLibrary.withLock { known in
      defer { known = true }
      return known
    }
    if !isKnown { eventContinuation.yield(.libraryFailed(message: error.localizedDescription)) }
  }

  func reportUnreadable(_ entries: [(id: TorrentID, name: String)]) async {
    let known = (try? await database.value(for: "unreadable")).flatMap { try? JSONDecoder().decode(Set<String>.self, from: $0) } ?? []
    let ids = Set(entries.map { $0.id.rawValue })
    if ids != known, let data = try? JSONEncoder().encode(ids.sorted()) { try? await database.setValue(data, for: "unreadable") }
    let new = entries.filter { !known.contains($0.id.rawValue) }
    guard !new.isEmpty else { return }
    var lines = new.prefix(5).map { String(localized: "“\($0.name)” couldn’t be read.") }
    if new.count > lines.count { lines.append("…") }
    eventContinuation.yield(.libraryFailed(message: lines.joined(separator: "\n")))
  }

  public func remove(_ ids: [TorrentID], deleteData: Bool) async {
    removals += 1
    defer { removals -= 1 }
    for id in ids {
      guard let controller = controllers.removeValue(forKey: id) else { continue }
      order.removeAll { $0 == id }
      // Before anything that takes longer, so that it's gone even if the app quits now.
      do { try await database.delete(id: id) } catch { reportLibrary(error) }
      CrashPoints.reach(.transferRemoved, at: configuration.downloadDirectory.path)
      let stopping = await controller.stop(announce: true)
      await stopping?.save.value
      await controller.endChecks()
      if deleteData { await controller.deleteData() }
      places.release(id)
      let hashes = controller.infoHashes
      mseTable.withLock { table in
        for hash in [hashes.v1, hashes.v2Truncated].compactMap({ $0 }) {
          table[Hashing.sha1(Data("req2".utf8) + hash)] = nil
        }
      }
      eventContinuation.yield(.removed(id))
    }
    requestQueueUpdate()
  }

  /// Deletes what a transfer sent to its destination, such as cloud storage. The transfer itself stays, so that this can
  /// be tried again if it fails.
  public func deleteSentFiles(of id: TorrentID) async throws { try await controllers[id]?.deleteSentFiles() }

  // MARK: Torrent control

  public func pause(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.paused) }
    requestQueueUpdate()
  }

  public func resume(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.active, force: false) }
    requestQueueUpdate()
  }

  public func stop(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.stopped) }
    requestQueueUpdate()
  }

  public func forceStart(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.setUserState(.active, force: true) }
    requestQueueUpdate()
  }

  public func pauseAll() async { await pause(order) }
  public func resumeAll() async { await resume(order) }

  public func recheck(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.checkEverything() }
    wake()
  }

  public func reannounce(_ ids: [TorrentID]) async {
    for id in ids { await controllers[id]?.reannounce() }
  }

  public func rename(_ id: TorrentID, to name: String) async throws {
    try await controllers[id]?.rename(to: name)
  }

  public func renameFile(_ id: TorrentID, index: Int, to name: String) async throws {
    try await controllers[id]?.renameFile(index, to: name)
  }

  public func setFilePriorities(_ id: TorrentID, _ priorities: [Int: FilePriority]) async {
    await controllers[id]?.setFilePriorities(priorities)
    requestQueueUpdate()
  }

  public func setSequential(_ ids: [TorrentID], _ sequential: Bool) async {
    for id in ids { await controllers[id]?.setSequential(sequential) }
  }

  public func setLimits(_ id: TorrentID, download: Int?, upload: Int?) async {
    await controllers[id]?.setLimits(download: download, upload: upload)
  }

  public func setSeedingGoals(_ id: TorrentID, ratio: Double?, minutes: Int?) async {
    await controllers[id]?.setSeedingGoals(ratio: ratio, minutes: minutes)
    requestQueueUpdate()
  }

  public func setPriority(_ ids: [TorrentID], _ priority: TransferPriority) async {
    for id in ids { await controllers[id]?.setPriority(priority) }
    requestQueueUpdate()
  }

  public func setLabels(_ id: TorrentID, _ labels: [String]) async {
    await controllers[id]?.setLabels(labels)
  }

  public func addTracker(_ id: TorrentID, url: String) async {
    await controllers[id]?.addTracker(url)
  }

  public func removeTracker(_ id: TorrentID, url: String) async {
    await controllers[id]?.removeTracker(url)
  }

  public func addPeer(_ id: TorrentID, address: PeerAddress) async {
    await controllers[id]?.addPeer(address)
  }

  /// Moves torrents within the queue (lower positions start first).
  public func moveInQueue(_ ids: [TorrentID], to position: Int) {
    let moving = order.filter { ids.contains($0) }
    order.removeAll { ids.contains($0) }
    let target = min(max(position, 0), order.count)
    order.insert(contentsOf: moving, at: target)
    requestQueueUpdate()
  }

  public func details(for id: TorrentID) async -> TorrentDetails? {
    await controllers[id]?.details()
  }

  public func magnetURI(for id: TorrentID) async -> String? {
    await controllers[id]?.snapshot().magnetURI
  }

  public func fileURL(for id: TorrentID, file index: Int) async -> URL? {
    await controllers[id]?.fileURL(index)
  }

  // MARK: Configuration

  /// Applies other settings while transfers go on, one change after the other in the order they came.
  public func updateConfiguration(_ new: SessionConfiguration) async {
    // A change that waits, such as for the network, would otherwise apply its settings after those of a later one.
    let previous = configurationChange
    let change = Task {
      await previous?.value
      await self.applyConfiguration(new)
    }
    configurationChange = change
    await change.value
  }

  private func applyConfiguration(_ new: SessionConfiguration) async {
    let old = configurationBox.withLock { config in
      let previous = config
      config = new
      return previous
    }
    connections.setLimit(new.maxConnections)
    applyLimits()
    await memorySettingsChanged(from: old.memory, to: new.memory)
    await diskSettingsChanged(from: old.disk, to: new.disk)
    cloudSettingsChanged(from: old.cloud, to: new.cloud)
    await cloudSeedingChanged(from: old.cloudSeeding, to: new.cloudSeeding)
    await checkSettingsChanged(from: old.checking, to: new.checking)
    // Other lists take their place at once, and what's on them closes.
    blocklistSettingsChanged(from: old.blocklists, to: new.blocklists)
    await transportSettingsChanged(from: old.transports, to: new.transports)
    // Other time plans, conditions or rules for slow transfers take effect at once.
    queueSettingsChanged(from: old, to: new)
    // A new address for the extra trackers' list is fetched at once.
    trackerSettingsChanged(from: old.trackers, to: new.trackers)
    // Another port, or the DHT or Local Peer Discovery turned on or off, takes effect at once.
    await reconfigureNetwork(from: old, to: new)
    requestQueueUpdate()
  }

  public func setAlternativeSpeeds(_ enabled: Bool) {
    configurationBox.withLock { $0.alternativeSpeedsEnabled = enabled }
    applyLimits()
    wake()
  }

  func applyLimits() {
    // The plans' own limits count too, where they're stricter.
    let limits = plannedLimits(configuration)
    globalDownload.setRate(limits.download)
    globalUpload.setRate(limits.upload)
  }

  func environment() -> TorrentEnvironment {
    let configurationBox = self.configurationBox
    let portBox = self.portBox
    let continuation = eventContinuation
    let database = self.database
    return TorrentEnvironment(
      peerID: peerID, globalDownload: globalDownload, globalUpload: globalUpload, connections: connections, network: network,
      // Others connect to the router's port over IPv4 while it forwards one, and to the local one over IPv6, where the
      // router only opens its firewall. Local Peer Discovery says the local one itself.
      announcedPort: { [network] transport, family in network.portMapper.announcedPort(transport, over: family, local: portBox.withLock { $0 }) },
      // Not while the route waits, such as for the VPN, either: trying then would only cost the transfers their peers.
      isNetworkAvailable: { [networkAvailable, network] in networkAvailable.withLock { $0 } && network.routeIsReady.withLock { $0 } },
      configuration: { configurationBox.withLock { $0 } },
      emit: { continuation.yield($0) },
      stateChanged: { [weak self] in
        guard let self else { return }
        Task { await self.requestQueueUpdate() }
      },
      persist: { [hasReportedLibrary, weak self] id, metainfo, rawInfo, resume in
        do {
          try await database.save(id: id, metainfo: metainfo, rawInfo: rawInfo, resume: resume)
          hasReportedLibrary.withLock { $0 = false }
        } catch {
          self?.reportLibrary(error)
          throw error
        }
      },
      destination: { [destinations] id in destinations.withLock { $0 }(id) }, places: places,
      memory: memoryBudget, reading: reading, trackerScheduler: trackerScheduler,
      sharedFiles: { [weak self] query in await self?.sharedFiles(for: query) ?? [] }, cloudUpload: cloudUpload, cloudReads: cloudReads)
  }

  // MARK: Updates

  /// A stream of snapshots, sent when something changes (about once a second while active).
  public func updates() -> AsyncStream<SessionUpdate> {
    let (stream, continuation) = AsyncStream<SessionUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    updateContinuations[id] = continuation
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeSubscriber(id) }
    }
    if let lastPublished { continuation.yield(lastPublished) }
    wake()
    return stream
  }

  func removeSubscriber(_ id: UUID) { updateContinuations[id] = nil }

  func requestQueueUpdate() {
    needsQueueUpdate = true
    wake()
  }

  func wake() {
    wakeContinuation?.resume()
    wakeContinuation = nil
  }

  func runLoop() async {
    while !Task.isCancelled {
      let anyActive = await refresh()
      if needsQueueUpdate { continue }  // changed while refreshing; apply it right away
      if anyActive {
        try? await Task.sleep(for: .seconds(1))
      } else {
        // Nothing is transferring: sleep until something changes (or a schedule check is due).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          wakeContinuation = continuation
          Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            await self?.wake()
          }
        }
      }
    }
  }

  /// Applies the queue, refreshes snapshots and publishes an update. Returns whether any
  /// torrent is active (so the loop knows whether to keep ticking).
  func refresh() async -> Bool {
    let now = ContinuousClock.now
    // Time plans that start or end now: see TorrentSession+Queue.swift.
    applyPlans()
    if needsQueueUpdate {
      needsQueueUpdate = false
      await manageQueue()
    }

    var snapshots: [TorrentSnapshot] = []
    snapshots.reserveCapacity(order.count)
    for id in order {
      if let controller = controllers[id] { snapshots.append(await controller.snapshot()) }
    }
    await categoryTick(&snapshots)
    // How fast they are, what they moved and over which network, for the queue, mobile data and the history.
    await followTransfers(snapshots)
    let anyActive = snapshots.contains { $0.activity.isActive }
    // Port forwarding opens the port while a transfer runs, and closes it a little after the last one stopped.
    await portMappingTick(running: anyActive)
    // Whether the DHT only asks, the ID that fits the outside address, and its nodes saved now and then.
    await tendDHT()

    if configuration.lpdEnabled, let lpd = network.lpd, now - lastLPD > .seconds(300) {
      lastLPD = now
      var hashes: [Data] = []
      for id in order {
        guard let controller = controllers[id], await controller.isRunning, await !controller.isPrivate else { continue }
        hashes.append(controller.infoHashes.wire)
      }
      if !hashes.isEmpty { lpd.announce(infoHashes: hashes, listenPort: portBox.withLock { $0 }) }
    }

    await allocateBandwidth()

    var stats = statistics
    stats.downloadRate = snapshots.reduce(0) { $0 + $1.downloadRate }
    stats.uploadRate = snapshots.reduce(0) { $0 + $1.uploadRate }
    let downloadedNow = snapshots.reduce(Int64(0)) { $0 + $1.downloadedTotal }
    let uploadedNow = snapshots.reduce(Int64(0)) { $0 + $1.uploadedTotal }
    if statistics.sessionDownloaded == 0, statistics.sessionUploaded == 0, lastPublished == nil {
      sessionBase = (downloadedNow, uploadedNow)
    }
    stats.sessionDownloaded = max(downloadedNow - sessionBase.down, 0)
    stats.sessionUploaded = max(uploadedNow - sessionBase.up, 0)
    stats.allTimeDownloaded = allTimeBase.down + stats.sessionDownloaded
    stats.allTimeUploaded = allTimeBase.up + stats.sessionUploaded
    await fillDHTStatistics(&stats)
    stats.listenPort = portBox.withLock { $0 }
    stats.isListening = network.isListening
    stats.portMapping = network.portMapper.status
    stats.route = routeStatus()
    stats.blocklist = network.addressFilter.status
    // TCP's share beside uTP on a full line, and whether uTP can be used: TorrentSession+UTP.swift.
    await tendTransports(&stats)
    // Whether peers behind closed routers can be met halfway: TorrentSession+Holepunch.swift.
    stats.holepunch = holepunchStatus(stats.utp)
    stats.alternativeSpeedsActive = configuration.alternativeSpeedsEnabled
    stats.connectedPeers = connections.used
    // Time plans, what holds transfers back, and mobile data.
    fillQueueStatistics(&stats)
    // The upload speed that Swirl finds by itself, if that's on: TorrentSession+Seeding.swift.
    tendUploadSpeed(&stats, snapshots)
    // Whether others can reach this device, from everything above: TorrentSession+Reachability.swift.
    await tendReachability(&stats, snapshots)
    statistics = stats

    // Moves, unpacking and batches, also while nothing else changes: a long copy to another drive still counts (TransferWork.swift).
    let update = SessionUpdate(torrents: snapshots, statistics: stats, work: busyWork.report(at: now))
    if lastPublished?.torrents != update.torrents || lastPublished?.statistics != update.statistics || lastPublished?.work != update.work {
      lastPublished = update
      for (_, continuation) in updateContinuations { continuation.yield(update) }
    }
    if anyActive, now - lastTotalsSave > .seconds(60) {
      lastTotalsSave = now
      saveTotals()
    }
    return anyActive
  }

  var sessionBase: (down: Int64, up: Int64) = (0, 0)
  var lastTotalsSave = ContinuousClock.now

  @discardableResult
  func saveTotals() -> Task<Void, Never> {
    let totals = [statistics.allTimeDownloaded, statistics.allTimeUploaded]
    let database = self.database
    return Task {
      guard let data = try? JSONEncoder().encode(totals) else { return }
      try? await database.setValue(data, for: "stats")
    }
  }

  static func wait(for tasks: [Task<Void, Never>], atMost limit: Duration) async {
    guard !tasks.isEmpty else { return }
    let (finished, done) = AsyncStream<Void>.makeStream()
    let all = Task {
      for task in tasks { await task.value }
      done.finish()
    }
    let timer = Task {
      try? await Task.sleep(for: limit)
      done.finish()
    }
    for await _ in finished {}
    all.cancel()
    timer.cancel()
  }

  // MARK: Streaming

  /// A local HTTP URL that serves a file while it downloads, prioritizing what's being played.
  public func streamURL(for id: TorrentID, file index: Int) async -> URL? {
    guard let controller = controllers[id], let file = await controller.fileInfo(index) else { return nil }
    if streamServer == nil {
      let server = StreamServer { [weak self] id in await self?.controllers[id] }
      await server.start()
      streamServer = server
    }
    let name = file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
    return await streamServer?.address("\(id.rawValue)/\(index)/\(name)")
  }

  /// How many bytes are ready to play ahead of `offset`, for buffering feedback.
  public func bufferedBytes(for id: TorrentID, file index: Int, from offset: Int64) async -> Int64 {
    await controllers[id]?.contiguousBytes(file: index, from: offset) ?? 0
  }

  public func prioritizeForPlayback(_ id: TorrentID, file index: Int, offset: Int64) async {
    await controllers[id]?.focusStreaming(file: index, offset: offset)
  }
}
