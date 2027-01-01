import Foundation
import OSLog

/// What the session's queue keeps from one round to the next.
struct SessionQueue: Sendable {
  /// What the device said about itself last, for the conditions.
  var device = DeviceState()
  /// What holds back every transfer now: a condition, if one does.
  var hold: WaitReason?
  /// What the plans mean now, when that changes next, and when that was last worked out.
  var effect = PlanEffect()
  var nextPlanChange: Date?
  var lastPlanCheck = Date.distantPast
  /// When the pause of every transfer ends, while a plan pauses them all.
  var pausedUntil: Date?
  /// Whether plans turned the alternative limits on, as the schedule before them did.
  var alternativeFromPlans = false
  var paces = PaceWatch()
  /// Since when each transfer that the queue runs runs, so that a seed keeps its place for a while.
  var runningSince: [TorrentID: ContinuousClock.Instant] = [:]
  /// What each transfer was told about waiting, so that it's only told again when that changes.
  var told: [TorrentID: WaitReason] = [:]
  var seen: [TorrentID: TransferSeen] = [:]
  /// Whether traffic goes over mobile data now.
  var isMobile = false
  var mobileData = DataCount()
  /// What was counted in the month before the one that began last, should the clock have jumped ahead and come back.
  var mobileDataBefore: DataCount?
  var savedMobileData: DataCount?
  /// The month of the data plan that's counted now, and the day of the month it was worked out for.
  var period: (interval: DateInterval, resetDay: Int)?
  var history = HistoryRecorder()
  var lastSave = ContinuousClock.now
  /// Looks at the queue again when a plan, the month of the data plan, or the time without use changes.
  var wake: (at: Date, task: Task<Void, Never>)?
}

/// What the queue saw of a transfer the last time: what it had moved, its swarm, and when its last upload was noted.
struct TransferSeen: Sendable {
  var downloaded: Int64
  var uploaded: Int64
  var isComplete: Bool
  var swarmSeeds: Int?
  var uploadNoted: Date?
}

/// The mobile data counted in a month of the data plan. Saved in the library under "queue.mobileData".
struct DataCount: Sendable, Codable, Hashable {
  var periodStart = Date.distantPast
  var bytes: Int64 = 0
}

/// The queue: which transfers run, in which order, at what speed and when.
///
/// It runs whenever something changes, and each second while anything is active. Downloads and seeds have places of their
/// own and share a number of places altogether; force start goes past it. Slow transfers can give their places up
/// (`SlowTransfers`), seeds can take theirs by need (`SeedingOrder`), time plans pause transfers or change their limits
/// (`TimePlan`), and conditions about the device hold back every transfer (`RunConditions`). Whatever waits says why. Before
/// a transfer to a destination runs, there has to be memory for it (TorrentSession+Memory.swift).
extension TorrentSession {
  /// How long a seed that started keeps its place while seeding by need, so that the order doesn't change all the time.
  static let seedingTurn: Duration = .seconds(600)
  /// What peers and trackers exchange besides pieces adds a few percent, which mobile data counts too.
  static let protocolShare: Int64 = 25

  // MARK: Starting and stopping

  /// Reads what was counted before, and works out what the plans mean. Called by `start`, before the limits apply.
  func startQueue() async {
    if let data = try? await database.value(for: "queue.mobileData"), let count = try? JSONDecoder().decode(DataCount.self, from: data) {
      queue.mobileData = count
      queue.savedMobileData = count
    }
    do { try await database.prepareHistory() } catch { logger.error("The history has no table: \(error.kindForLog, privacy: .public)") }
    applyPlans(force: true)
  }

  /// Saves what was counted. Called by `shutdown`, before the library closes.
  func stopQueue() async {
    queue.wake?.task.cancel()
    queue.wake = nil
    await saveQueue()
  }

  /// Follows changed settings at once rather than at the next check.
  func queueSettingsChanged(from old: SessionConfiguration, to new: SessionConfiguration) {
    if new.queue.slow != old.queue.slow, !new.queue.slow.isEnabled { queue.paces.reset() }
    if new.queue.plans != old.queue.plans || new.alternativeDownloadLimit != old.alternativeDownloadLimit
      || new.alternativeUploadLimit != old.alternativeUploadLimit
    {
      applyPlans(force: true)
    }
    if new.queue.conditions != old.queue.conditions { scheduleQueueWake() }
  }

  // MARK: Time plans

  /// Works out what the plans mean now, if that may have changed, and applies it. A plan with the alternative limits turns
  /// them on in the settings, as the schedule before plans did, so that the apps show it.
  func applyPlans(force: Bool = false) {
    let now = Date()
    // At the next change, and once a minute anyway, in case the clock or the time zone changed.
    let isDue = now >= (queue.nextPlanChange ?? .distantFuture) || now.timeIntervalSince(queue.lastPlanCheck) >= 60 || now < queue.lastPlanCheck
    guard force || isDue else { return }
    queue.lastPlanCheck = now
    let config = configuration
    let plans = config.queue.plans
    let calendar = TimePlans.calendar
    let effect = TimePlans.effect(
      of: plans, at: now, calendar: calendar, alternative: (download: config.alternativeDownloadLimit, upload: config.alternativeUploadLimit))
    queue.nextPlanChange = TimePlans.nextChange(of: plans, after: now, calendar: calendar)
    if effect.alternativeSpeeds != queue.alternativeFromPlans {
      queue.alternativeFromPlans = effect.alternativeSpeeds
      configurationBox.withLock { $0.alternativeSpeedsEnabled = effect.alternativeSpeeds }
      applyLimits()
    }
    if effect != queue.effect {
      queue.effect = effect
      applyLimits()
      requestQueueUpdate()
    }
    scheduleQueueWake()
  }

  /// The global limits with those of the plans: the strictest of each, where nil is none. Uploads also follow the speed
  /// that Swirl found by itself, which is never above the others (TorrentSession+Seeding.swift).
  func plannedLimits(_ config: SessionConfiguration) -> (download: Int?, upload: Int?) {
    (
      TimePlans.strictest(config.effectiveDownloadLimit, queue.effect.downloadLimit),
      TimePlans.strictest(TimePlans.strictest(config.effectiveUploadLimit, queue.effect.uploadLimit), tunedUploadLimit(config))
    )
  }

  /// What the time plans do from `start` to `end`, at most a month, for a preview.
  public func planTimeline(from start: Date, to end: Date) -> [PlanSpan] {
    TimePlans.timeline(of: configuration.queue.plans, from: start, to: min(max(end, start), start.addingTimeInterval(31 * 86_400)))
  }

  // MARK: Conditions

  /// What the device measured about itself: its network's name, power, heat and whether someone uses it. Each app calls
  /// this whenever any of it changes, and the queue decides.
  public func deviceChanged(_ state: DeviceState) {
    let state = state.tidied
    guard state != queue.device else { return }
    queue.device = state
    // Checks go slower on battery and when it's warm (Checking.swift).
    reading.pace.update(device: state)
    scheduleQueueWake()
    requestQueueUpdate()
  }

  /// Why every transfer has to wait now because of the device or its network, or nil.
  func conditionsHold(at now: Date) -> WaitReason? {
    configuration.queue.conditions.reason(device: queue.device, connection: connectionFacts(), mobileData: mobileDataUse(at: now), now: now)
  }

  /// The network in use, as the conditions ask about it: from the app where it knows better, such as the network below a
  /// VPN, and otherwise from what the engine sees.
  func connectionFacts() -> ConnectionFacts {
    let path = network.factory.monitor.current
    let device = queue.device
    let kind = device.connection ?? ConnectionKind(path.interfaces.first?.kind)
    return ConnectionFacts(
      isAvailable: path.isAvailable && kind != ConnectionKind.offline, kind: kind, isMobile: kind == .cellular || path.isExpensive,
      wifiName: device.wifiName, isRoaming: device.isRoaming)
  }

  // MARK: Mobile data

  /// The month of the data plan now.
  func currentPeriod(at now: Date) -> DateInterval {
    let day = configuration.queue.conditions.mobileData.resetDay
    if let period = queue.period, period.resetDay == day, now >= period.interval.start, now < period.interval.end { return period.interval }
    let interval = MobileDataRule.period(containing: now, resetDay: day, calendar: TimePlans.calendar)
    queue.period = (interval, day)
    return interval
  }

  /// The mobile data that Swirl used in this month of the data plan.
  func mobileDataUse(at now: Date) -> MobileDataUse {
    let period = currentPeriod(at: now)
    let used = queue.mobileData.periodStart >= period.start ? queue.mobileData.bytes : 0
    return MobileDataUse(used: used, limit: configuration.queue.conditions.mobileData.limit, since: period.start, resets: period.end)
  }

  /// Counts what went over mobile data, and starts counting again when a month of the data plan begins.
  /// - Returns: Whether that changes whether transfers may run.
  func noteMobileData(_ bytes: Int64, at now: Date) -> Bool {
    let limit = configuration.queue.conditions.mobileData.limit
    // As the queue last decided: with what was counted, also if a new month has begun since.
    let wasOver = limit.map { queue.mobileData.bytes >= $0 } ?? false
    let period = currentPeriod(at: now)
    if period.start != queue.mobileData.periodStart, let before = queue.mobileDataBefore, before.periodStart == period.start {
      // The clock came back into a month it had left: what was counted there counts again, with what came since.
      let (sum, overflow) = before.bytes.addingReportingOverflow(queue.mobileData.bytes)
      queue.mobileData = DataCount(periodStart: before.periodStart, bytes: overflow ? .max : sum)
      queue.mobileDataBefore = nil
    } else if period.start > queue.mobileData.periodStart {
      queue.mobileDataBefore = queue.mobileData
      queue.mobileData = DataCount(periodStart: period.start, bytes: 0)
    } else if period.start < queue.mobileData.periodStart {
      // The month was moved to start earlier, or the clock went back, and what was counted belongs to it. Should the clock
      // come forward again, it's still this month's.
      queue.mobileDataBefore = DataCount(periodStart: queue.mobileData.periodStart, bytes: 0)
      queue.mobileData.periodStart = period.start
    }
    if bytes > 0 {
      let (sum, overflow) = queue.mobileData.bytes.addingReportingOverflow(bytes)
      queue.mobileData.bytes = overflow ? .max : sum
    }
    let isOver = limit.map { queue.mobileData.bytes >= $0 } ?? false
    return wasOver != isOver
  }

  /// Counts traffic that isn't a torrent's, such as videos from websites and uploads to the cloud, toward this month's
  /// mobile data while the device uses it.
  public func noteOtherTraffic(_ bytes: Int64) {
    guard bytes > 0, queue.isMobile else { return }
    if noteMobileData(min(bytes, 1 << 40), at: Date()) { requestQueueUpdate() }
  }

  /// Starts counting this month's mobile data again from nothing.
  public func resetMobileDataCount() {
    let period = currentPeriod(at: Date())
    queue.mobileData = DataCount(periodStart: period.start, bytes: 0)
    requestQueueUpdate()
  }

  // MARK: Following transfers

  /// Notes what transfers did since the last refresh: how fast they are, what they moved and over which network, and what
  /// seeding by need goes by. Called by `refresh`, about once a second while anything is active.
  func followTransfers(_ snapshots: [TorrentSnapshot]) async {
    let now = Date(), clock = ContinuousClock.now
    let rules = configuration.queue
    let connection = connectionFacts()
    queue.isMobile = connection.isAvailable && connection.isMobile
    var changed = false
    var moved: Int64 = 0
    let day = TransferHistory.day(of: now, calendar: TimePlans.calendar)
    for snapshot in snapshots {
      let earlier = queue.seen[snapshot.id]
      var seen =
        earlier
        ?? TransferSeen(downloaded: snapshot.downloadedTotal, uploaded: snapshot.uploadedTotal, isComplete: snapshot.isComplete, swarmSeeds: nil)
      let down = max(snapshot.downloadedTotal - seen.downloaded, 0), up = max(snapshot.uploadedTotal - seen.uploaded, 0)
      let hasFinished = earlier != nil && !seen.isComplete && snapshot.isComplete
      seen.downloaded = snapshot.downloadedTotal
      seen.uploaded = snapshot.uploadedTotal
      seen.isComplete = snapshot.isComplete
      if down > 0 || up > 0 || hasFinished {
        moved += down + up
        queue.history.add(
          day: day, category: snapshot.category, tracker: snapshot.trackerHosts.first, downloaded: down, uploaded: up, finished: hasFinished ? 1 : 0)
      }
      if let controller = controllers[snapshot.id] {
        // What seeding by need goes by, noted with the transfer at most once a minute.
        if up > 0, seen.uploadNoted.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
          seen.uploadNoted = now
          await controller.rememberUpload(at: now)
        }
        if let seeds = snapshot.swarmSeeds, seeds != seen.swarmSeeds {
          seen.swarmSeeds = seeds
          await controller.rememberSwarm(seeds: seeds)
        }
      }
      if rules.slow.isEnabled, let pace = Self.pace(of: snapshot, rules.slow),
        queue.paces.note(snapshot.id, rate: pace.rate, threshold: pace.threshold, patience: .seconds(rules.slow.patience), at: clock)
      {
        changed = true
      }
      queue.seen[snapshot.id] = seen
    }
    if queue.seen.count > snapshots.count {
      let present = Set(snapshots.map(\.id))
      queue.seen = queue.seen.filter { present.contains($0.key) }
      queue.told = queue.told.filter { present.contains($0.key) }
      queue.runningSince = queue.runningSince.filter { present.contains($0.key) }
      queue.paces.keep(only: present, at: clock)
    }
    if noteMobileData(queue.isMobile ? moved + moved / Self.protocolShare : 0, at: now) { changed = true }
    if changed { requestQueueUpdate() }
    if clock - queue.lastSave >= .seconds(60) {
      queue.lastSave = clock
      await saveQueue()
    }
  }

  /// How fast a running transfer goes, by what it's doing, and below what it counts as slow.
  static func pace(of snapshot: TorrentSnapshot, _ slow: SlowTransfers) -> (rate: Double, threshold: Int)? {
    switch snapshot.activity {
    case .downloading, .fetchingMetadata: (snapshot.downloadRate, slow.downloadThreshold)
    case .seeding: (snapshot.uploadRate, slow.uploadThreshold)
    case .checking, .paused, .stopped, .queuedForDownload, .queuedForSeeding, .error: nil
    }
  }

  // MARK: The queue

  /// Decides which transfers run, honouring force start, the places of downloads, seeds and categories, seeding goals,
  /// slow transfers, time plans and conditions. Whatever waits is told why.
  func manageQueue() async {
    let config = configuration
    let rules = config.queue
    let now = Date(), clock = ContinuousClock.now
    var facts: [QueueFacts] = []
    facts.reserveCapacity(order.count)
    for (position, id) in order.enumerated() {
      guard let controller = controllers[id] else { continue }
      await controller.setQueuePosition(position)
      facts.append(await controller.queueFacts(position: position))
    }
    queue.hold = conditionsHold(at: now)
    var pauseEnds: [String: Date] = [:]
    queue.pausedUntil = nil
    if queue.effect.pausesAll, let end = TimePlans.endOfPause(of: rules.plans, category: nil, after: now) {
      pauseEnds[""] = end
      queue.pausedUntil = end
    }
    for category in queue.effect.pausedCategories {
      if let end = TimePlans.endOfPause(of: rules.plans, category: category, after: now) { pauseEnds[category] = end }
    }
    let categories = Dictionary(config.categories.categories.map { ($0.id, $0.queue) }, uniquingKeysWith: { first, _ in first })
      .filter { $0.value.maxActiveDownloads != nil || $0.value.maxActiveSeeds != nil }
    let limits = QueuePlanner.Limits(
      downloads: config.maxActiveDownloads, seeds: config.maxActiveSeeds, total: config.maxActiveTorrents, categories: categories)
    var planner = QueuePlanner(limits: limits, rules: rules, effect: queue.effect, hold: queue.hold, slow: queue.paces.slow, pauseEnds: pauseEnds)
    let running = Set(facts.filter(\.isRunning).map(\.id))
    let pinned = Set(queue.runningSince.filter { running.contains($0.key) && clock - $0.value < Self.seedingTurn }.keys)
    let ranked = QueuePlanner.ranked(facts, order: rules.seedingOrder, pinned: pinned, resting: queue.paces.resting(at: clock))
    for fact in ranked {
      guard let controller = controllers[fact.id] else { continue }
      var decision = planner.decide(fact)
      // A transfer to a destination waits until there's memory for it, and says why.
      if decision.runs, !(await memoryAllowsStart(controller)) { decision = .waitForMemory }
      // One that wouldn't fit on its drive waits for room the same way (TorrentSession+Disk.swift).
      if decision.runs, !(await spaceAllowsStart(controller)) { decision = .waitForMemory }
      planner.commit(fact, decision)
      await apply(decision, to: controller, fact, at: clock)
    }
    scheduleQueueWake()
  }

  private func apply(_ decision: QueueDecision, to controller: TorrentController, _ fact: QueueFacts, at clock: ContinuousClock.Instant) async {
    switch decision {
    case .run, .runSlowly:
      await controller.start()
      if queue.runningSince[fact.id] == nil, await controller.isRunning { queue.runningSince[fact.id] = clock }
      await tell(controller, fact.id, nil)
    case .wait(let reason):
      await controller.stop()
      // One that hardly moved and had to make room lets the others go first for a while.
      var rest: Duration?
      if case .queue = reason { rest = .seconds(configuration.queue.slow.patience * 10) }
      stoppedByQueue(fact.id, rest: rest, at: clock)
      await tell(controller, fact.id, reason)
    case .waitForMemory, .rest:
      await controller.stop()
      stoppedByQueue(fact.id, rest: nil, at: clock)
      await tell(controller, fact.id, nil)
    case .reachedGoal:
      await reachedSeedingGoal(controller)
      stoppedByQueue(fact.id, rest: nil, at: clock)
      await tell(controller, fact.id, nil)
    }
  }

  /// A seed reached its goal: it stops, and stays in the list. A category can remove it instead
  /// (TorrentSession+Categories.swift).
  func reachedSeedingGoal(_ controller: TorrentController) async {
    await controller.setUserState(.stopped)
    await controller.stop()
  }

  private func stoppedByQueue(_ id: TorrentID, rest: Duration?, at clock: ContinuousClock.Instant) {
    queue.runningSince[id] = nil
    queue.paces.stopped(id, rest: rest, at: clock)
  }

  private func tell(_ controller: TorrentController, _ id: TorrentID, _ reason: WaitReason?) async {
    guard queue.told[id] != reason else { return }
    queue.told[id] = reason
    await controller.setWait(reason)
  }

  // MARK: Bandwidth

  /// Shares the global limits, and the limits that plans give categories, between running transfers by priority
  /// (work-conserving).
  func allocateBandwidth() async {
    let limits = plannedLimits(configuration)
    var running: [(controller: TorrentController, facts: BandwidthFacts)] = []
    for id in order {
      guard let controller = controllers[id] else { continue }
      let facts = await controller.bandwidthFacts()
      if facts.isRunning { running.append((controller, facts)) }
    }
    let caps = queue.effect.caps
    func shares(limit: Int?, isDownload: Bool) -> [Int?] {
      var limited: [BandwidthAllocator.Cap] = []
      if let limit { limited.append(BandwidthAllocator.Cap(limit: Double(limit), members: Array(running.indices))) }
      for cap in caps {
        guard let value = isDownload ? cap.download : cap.upload else { continue }
        let members = running.indices.filter { index in running[index].facts.category.map { cap.categories.contains($0) } == true }
        if !members.isEmpty { limited.append(BandwidthAllocator.Cap(limit: Double(value), members: members)) }
      }
      guard !limited.isEmpty else { return running.map { _ in nil } }
      let claims = running.map { entry -> BandwidthAllocator.Claim in
        let use = entry.facts.use
        let weight = entry.facts.priority.weight
        guard isDownload ? use.wantsDownload : use.wantsUpload else { return BandwidthAllocator.Claim(weight: weight, demand: 0) }
        let rate = isDownload ? use.download : use.upload
        let current = isDownload ? entry.facts.downloadShare : entry.facts.uploadShare
        // A transfer running at its share could use more; otherwise it needs a bit above its rate.
        let saturated = current.map { rate >= Double($0) * 0.85 } ?? true
        return BandwidthAllocator.Claim(weight: weight, demand: saturated ? .infinity : max(rate * 1.25, 32 * 1024))
      }
      return BandwidthAllocator.allocate(claims: claims, caps: limited).map { $0.isFinite ? max(Int($0), 8 * 1024) : nil }
    }
    let downloadShares = shares(limit: limits.download, isDownload: true)
    let uploadShares = shares(limit: limits.upload, isDownload: false)
    for (index, entry) in running.enumerated() {
      await entry.controller.setBandwidthShare(download: downloadShares[index], upload: uploadShares[index])
    }
  }

  // MARK: Statistics

  /// What the queue tells the apps with every update.
  func fillQueueStatistics(_ stats: inout SessionStatistics) {
    stats.isScheduleActive = queue.alternativeFromPlans
    stats.waiting = queue.hold ?? (queue.effect.pausesAll ? .timePlan(until: queue.pausedUntil) : nil)
    stats.activePlans = queue.effect.active
    stats.nextPlanChange = queue.nextPlanChange
    stats.mobileData = mobileDataUse(at: Date())
  }

  // MARK: Waking

  /// Looks at the queue again at the next moment that something depending on the time changes: a plan, the month of the
  /// data plan while there's a limit, or the time without use that transfers wait for.
  func scheduleQueueWake() {
    let now = Date()
    let conditions = configuration.queue.conditions
    var moments: [Date] = []
    if let next = queue.nextPlanChange { moments.append(next) }
    if conditions.mobileData.limit != nil { moments.append(currentPeriod(at: now).end) }
    if let idle = conditions.idleSeconds, queue.device.isInUse != true, let since = queue.device.idleSince {
      moments.append(since.addingTimeInterval(TimeInterval(idle)))
    }
    let next = moments.filter { $0 > now }.min()
    guard next != queue.wake?.at else { return }
    queue.wake?.task.cancel()
    queue.wake = nil
    guard let next else { return }
    let delay = next.timeIntervalSince(now) + 0.25
    let task = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      await self?.queueWoke()
    }
    queue.wake = (next, task)
  }

  private func queueWoke() {
    queue.wake = nil
    applyPlans(force: true)
    requestQueueUpdate()
  }

  // MARK: History

  /// Saves the mobile data that was counted, if that changed, and what moved since the last save.
  func saveQueue() async {
    if queue.mobileData != queue.savedMobileData, let data = try? JSONEncoder().encode(queue.mobileData) {
      let count = queue.mobileData
      if (try? await database.setValue(data, for: "queue.mobileData")) != nil { queue.savedMobileData = count }
    }
    await saveHistory()
  }

  private func saveHistory() async {
    let entries = queue.history.take()
    guard !entries.isEmpty else { return }
    do { try await database.addHistory(entries) } catch {
      // Tried again with the next save. It's kept in memory with a limit until then.
      queue.history.restore(entries)
      logger.error("Could not save the history: \(error.kindForLog, privacy: .public)")
    }
  }

  /// What moved, by day, category and tracker, from a day on ("2026-03-29") or all of it, oldest first. It's kept on this
  /// device only, for `TransferHistory.keptDays` days.
  public func history(since day: String? = nil) async -> [HistoryEntry] {
    await saveHistory()
    return (try? await database.history(since: day)) ?? []
  }

  /// All of the history as a file, with the categories' names as they're called now.
  public func exportHistory(as format: HistoryFormat) async throws -> Data {
    await saveHistory()
    let entries = try await database.history(since: nil)
    let names = Dictionary(configuration.categories.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    return try TransferHistory.export(entries, as: format, names: names)
  }

  /// Deletes all of the history.
  public func deleteHistory() async throws {
    queue.history.clear()
    try await database.deleteHistory()
  }
}
