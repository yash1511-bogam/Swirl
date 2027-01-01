import Foundation
import Testing
@testable import TorrentEngine

/// The queue's decisions: a week with time plans and conditions together, slow transfers that make room, seeds by need, and
/// what the conditions hold transfers back for. The decisions are made by the same planner the session uses, with fixed
/// times, so nothing here depends on the clock or on how fast the computer is.
@Suite("Queue", .timeLimit(.minutes(3)))
struct QueueTests {
  static func transfer(_ name: String, _ position: Int, finished: Bool = false, category: String? = nil) -> QueueFacts {
    QueueFacts(id: TorrentID(rawValue: name), position: position, isFinished: finished, category: category)
  }

  static func ids(_ decisions: [TorrentID: QueueDecision], _ wanted: (QueueDecision) -> Bool) -> Set<String> {
    Set(decisions.filter { wanted($0.value) }.map(\.key.rawValue))
  }

  // MARK: A week with every rule

  /// What the queue decides at one moment of the week, with what the device says then.
  static func decide(
    at moment: Date, _ facts: [QueueFacts], rules: QueueRules, device: DeviceState, connection: ConnectionFacts, used: Int64,
    limits: QueuePlanner.Limits
  ) -> [TorrentID: QueueDecision] {
    let calendar = TimePlanTests.berlin
    let effect = TimePlans.effect(of: rules.plans, at: moment, calendar: calendar)
    let period = MobileDataRule.period(containing: moment, resetDay: rules.conditions.mobileData.resetDay, calendar: calendar)
    let use = MobileDataUse(used: used, limit: rules.conditions.mobileData.limit, since: period.start, resets: period.end)
    let hold = rules.conditions.reason(device: device, connection: connection, mobileData: use, now: moment)
    var ends: [String: Date] = [:]
    if effect.pausesAll { ends[""] = TimePlans.endOfPause(of: rules.plans, category: nil, after: moment, calendar: calendar) }
    for category in effect.pausedCategories { ends[category] = TimePlans.endOfPause(of: rules.plans, category: category, after: moment, calendar: calendar) }
    var planner = QueuePlanner(limits: limits, rules: rules, effect: effect, hold: hold, pauseEnds: ends)
    return planner.round(facts)
  }

  @Test func aSimulatedWeekGivesExactlyThePlannedDecisions() {
    var rules = QueueRules()
    rules.plans = TimePlanTests.plans
    rules.conditions.mobileData = .limited(bytes: 1 << 30, resetDay: 1)
    rules.conditions.minimumBattery = 0.2
    rules.conditions.heat = .serious
    let facts = [
      Self.transfer("a", 0), Self.transfer("films", 1, category: "films"), Self.transfer("seed", 2, finished: true),
      QueueFacts(id: TorrentID(rawValue: "forced"), position: 3, isForced: true),
    ]
    let limits = QueuePlanner.Limits(downloads: 2, seeds: 1, total: 4)
    let wifi = ConnectionFacts(isAvailable: true, kind: .wifi, isMobile: false, wifiName: "Home", isRoaming: false)
    let mobile = ConnectionFacts(isAvailable: true, kind: .cellular, isMobile: true, wifiName: nil, isRoaming: false)
    let calm = DeviceState(isCharging: true, batteryLevel: 0.9, heat: .nominal)
    let utc = TimePlanTests.utc
    func at(_ moment: String, device: DeviceState = calm, connection: ConnectionFacts = wifi, used: Int64 = 0) -> [TorrentID: QueueDecision] {
      Self.decide(at: utc(moment), facts, rules: rules, device: device, connection: connection, used: used, limits: limits)
    }
    let everyone: Set<String> = ["a", "films", "seed", "forced"]

    // Monday at 10:00, with the alternative limits: everything runs, the forced one beyond the two places for downloads.
    #expect(Self.ids(at("2026-03-23T09:00:00Z"), { $0 == .run }) == everyone)
    // Tuesday at 12:10 on mobile data, whose gigabyte for March is used up: everything waits until the 1st of April,
    // also what was started at once.
    let april = utc("2026-03-31T22:00:00Z")
    #expect(Self.ids(at("2026-03-24T11:10:00Z", connection: mobile, used: 1 << 30), { $0 == .wait(.dataLimit(resets: april)) }) == everyone)
    // Just under the limit, it all goes on.
    #expect(Self.ids(at("2026-03-24T11:10:00Z", connection: mobile, used: (1 << 30) - 1), { $0 == .run }) == everyone)
    // Wednesday at 14:30 on a battery at 10 percent, and Thursday at 13:05 when it's hot.
    let low = DeviceState(isCharging: false, batteryLevel: 0.1, heat: .nominal)
    #expect(Self.ids(at("2026-03-25T13:30:00Z", device: low), { $0 == .wait(.lowBattery) }) == everyone)
    let hot = DeviceState(isCharging: true, batteryLevel: 0.9, heat: .serious)
    #expect(Self.ids(at("2026-03-26T12:05:00Z", device: hot), { $0 == .wait(.heat) }) == everyone)
    // Saturday at 10:30: films wait until 12:00, the others run.
    let saturday = at("2026-03-28T09:30:00Z")
    #expect(saturday[TorrentID(rawValue: "films")] == .wait(.timePlan(until: utc("2026-03-28T11:00:00Z"))))
    #expect(Self.ids(saturday, { $0 == .run }) == ["a", "seed", "forced"])
    // Sunday at 3:15 summer time, half an hour after the clocks went forward: everyone waits until 3:30, but the one that
    // was started at once.
    let sunday = at("2026-03-29T01:15:00Z")
    #expect(Self.ids(sunday, { $0 == .wait(.timePlan(until: utc("2026-03-29T01:30:00Z"))) }) == ["a", "films", "seed"])
    #expect(sunday[TorrentID(rawValue: "forced")] == .run)
    // At 3:30 it's over.
    #expect(Self.ids(at("2026-03-29T01:30:00Z"), { $0 == .run }) == everyone)
  }

  // MARK: Places in the queue

  @Test func placesGoInTheOrderOfTheQueue() {
    var planner = QueuePlanner(limits: .init(downloads: 2, seeds: 1, total: 3), rules: QueueRules())
    let facts = [
      Self.transfer("d0", 0), Self.transfer("d1", 1), Self.transfer("d2", 2), Self.transfer("s3", 3, finished: true), Self.transfer("s4", 4, finished: true),
      QueueFacts(id: TorrentID(rawValue: "paused"), position: 5, isActive: false), QueueFacts(id: TorrentID(rawValue: "failed"), position: 6, hasError: true),
      QueueFacts(id: TorrentID(rawValue: "done"), position: 7, isFinished: true, ratio: 2, ratioLimit: 1.5),
    ]
    let decisions = planner.round(facts)
    #expect(Self.ids(decisions, { $0 == .run }) == ["d0", "d1", "s3"])
    #expect(decisions[TorrentID(rawValue: "d2")] == .wait(.queue(.download, limit: 2)))
    #expect(decisions[TorrentID(rawValue: "s4")] == .wait(.queue(.seed, limit: 1)))
    #expect(Self.ids(decisions, { $0 == .rest }) == ["paused", "failed"])
    #expect(decisions[TorrentID(rawValue: "done")] == .reachedGoal)
  }

  @Test func categoriesHaveTheirOwnPlaces() {
    var planner = QueuePlanner(
      limits: .init(downloads: 5, seeds: 5, total: 10, categories: ["films": CategoryQueueRules(maxActiveDownloads: 1)]), rules: QueueRules())
    let decisions = planner.round([Self.transfer("f0", 0, category: "films"), Self.transfer("f1", 1, category: "films"), Self.transfer("x", 2)])
    #expect(Self.ids(decisions, { $0 == .run }) == ["f0", "x"])
    #expect(decisions[TorrentID(rawValue: "f1")] == .wait(.queue(.category, limit: 1)))
  }

  // MARK: Slow transfers

  @Test func slowTransfersMakeRoomAndComeBackWhenTheySpeedUp() {
    var rules = QueueRules()
    rules.slow = SlowTransfers(isEnabled: true, downloadThreshold: 2048, uploadThreshold: 2048, patience: 60)
    let limits = QueuePlanner.Limits(downloads: 2, seeds: 2, total: 5)
    let facts = [Self.transfer("a", 0), Self.transfer("b", 1), Self.transfer("c", 2)]
    func round(_ slow: Set<TorrentID>) -> [TorrentID: QueueDecision] {
      var planner = QueuePlanner(limits: limits, rules: rules, slow: slow)
      return planner.round(facts)
    }
    #expect(Self.ids(round([]), { $0 == .run }) == ["a", "b"])

    var watch = PaceWatch()
    let a = TorrentID(rawValue: "a"), start = ContinuousClock.now
    // Below the threshold, but not for long enough.
    let brieflySlow = watch.note(a, rate: 100, threshold: 2048, patience: .seconds(60), at: start)
    #expect(!brieflySlow)
    let stillWaiting = watch.note(a, rate: 900, threshold: 2048, patience: .seconds(60), at: start + .seconds(59))
    #expect(!stillWaiting)
    #expect(watch.slow.isEmpty)
    // A minute that slow, and it no longer takes a place: c gets one.
    let turnedSlow = watch.note(a, rate: 0, threshold: 2048, patience: .seconds(60), at: start + .seconds(60))
    #expect(turnedSlow)
    let decisions = round(watch.slow)
    #expect(decisions[a] == .runSlowly)
    #expect(Self.ids(decisions, { $0 == .run }) == ["b", "c"])
    // Faster again, and it's back at once, before c, which was later in the queue.
    let turnedFast = watch.note(a, rate: 5000, threshold: 2048, patience: .seconds(60), at: start + .seconds(61))
    #expect(turnedFast)
    #expect(watch.slow.isEmpty)
    #expect(Self.ids(round(watch.slow), { $0 == .run }) == ["a", "b"])
    // A pause in between starts the patience again.
    let slowAgain = watch.note(a, rate: 0, threshold: 2048, patience: .seconds(60), at: start + .seconds(62))
    #expect(!slowAgain)
    let fasterBetween = watch.note(a, rate: 3000, threshold: 2048, patience: .seconds(60), at: start + .seconds(100))
    #expect(!fasterBetween)
    let slowAfterPause = watch.note(a, rate: 0, threshold: 2048, patience: .seconds(60), at: start + .seconds(150))
    #expect(!slowAfterPause)
    #expect(watch.slow.isEmpty)
  }

  @Test func onlySoManySlowTransfersRunBesides() {
    var rules = QueueRules()
    rules.slow.isEnabled = true
    let facts = (0..<6).map { Self.transfer("t\($0)", $0) }
    var planner = QueuePlanner(limits: .init(downloads: 2, seeds: 2, total: 10), rules: rules, slow: Set(facts.prefix(5).map(\.id)))
    let decisions = planner.round(facts)
    // Two places for downloads, and as many again for slow ones: t5 is fast and takes a place.
    #expect(Self.ids(decisions, { $0 == .runSlowly }) == ["t0", "t1"])
    #expect(Self.ids(decisions, { $0 == .run }) == ["t5"])
    #expect(Self.ids(decisions, { $0 == .wait(.queue(.download, limit: 2)) }) == ["t2", "t3", "t4"])
    // Turned off, slow ones take their places like any other.
    var off = QueuePlanner(limits: .init(downloads: 2, seeds: 2, total: 10), rules: QueueRules(), slow: Set(facts.map(\.id)))
    #expect(Self.ids(off.round(facts), { $0 == .run }) == ["t0", "t1"])
  }

  @Test func slowOnesThatMadeRoomLetOthersGoFirstForAWhile() {
    var watch = PaceWatch()
    let a = TorrentID(rawValue: "a"), start = ContinuousClock.now
    _ = watch.note(a, rate: 0, threshold: 10, patience: .seconds(1), at: start)
    _ = watch.note(a, rate: 0, threshold: 10, patience: .seconds(1), at: start + .seconds(1))
    watch.stopped(a, rest: .seconds(600), at: start + .seconds(2))
    #expect(watch.resting(at: start + .seconds(3)) == [a])
    #expect(watch.resting(at: start + .seconds(603)).isEmpty)
    let ranked = QueuePlanner.ranked([Self.transfer("a", 0), Self.transfer("b", 1)], order: .queue, resting: [a])
    #expect(ranked.map(\.id.rawValue) == ["b", "a"])
    // One that wasn't slow doesn't rest.
    watch.stopped(TorrentID(rawValue: "b"), rest: .seconds(600), at: start)
    #expect(watch.resting(at: start + .seconds(3)) == [a])
  }

  // MARK: Seeding by need

  @Test func seedsGoByNeed() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var seeds = [
      QueueFacts(id: TorrentID(rawValue: "crowded"), position: 10, isFinished: true, swarmSeeds: 50, lastUploaded: now - 3_600),
      QueueFacts(id: TorrentID(rawValue: "goal"), position: 11, isFinished: true, ratio: 0.5, ratioLimit: 2, swarmSeeds: 900),
      QueueFacts(id: TorrentID(rawValue: "rare"), position: 12, isFinished: true, swarmSeeds: 3, lastUploaded: now - 7_200),
      QueueFacts(id: TorrentID(rawValue: "rareidle"), position: 13, isFinished: true, swarmSeeds: 3, lastUploaded: now - 18_000),
    ]
    let download = Self.transfer("download", 0)
    let order = QueuePlanner.ranked([download] + seeds, order: .need)
    // The download keeps its turn; the seeds take the places that seeds have, by need.
    #expect(order.map(\.id.rawValue) == ["download", "goal", "rareidle", "rare", "crowded"])
    var rules = QueueRules()
    rules.seedingOrder = .need
    var planner = QueuePlanner(limits: .init(downloads: 1, seeds: 2, total: 5), rules: rules)
    #expect(Self.ids(planner.round([download] + seeds), { $0 == .run }) == ["download", "goal", "rareidle"])
    // In the order of the queue instead, as before.
    var queue = QueuePlanner(limits: .init(downloads: 1, seeds: 2, total: 5), rules: QueueRules())
    #expect(Self.ids(queue.round([download] + seeds), { $0 == .run }) == ["download", "crowded", "goal"])
    // One that started a moment ago keeps its place, and priority still comes first.
    var pinned = QueuePlanner(limits: .init(downloads: 1, seeds: 2, total: 5), rules: rules)
    #expect(Self.ids(pinned.round([download] + seeds, pinned: [TorrentID(rawValue: "crowded")]), { $0 == .run }) == ["download", "crowded", "goal"])
    seeds[2].priority = .high
    var prioritized = QueuePlanner(limits: .init(downloads: 1, seeds: 2, total: 5), rules: rules)
    #expect(Self.ids(prioritized.round([download] + seeds), { $0 == .run }) == ["download", "rare", "goal"])
    // Of two goals, the nearer one counts, since that's where seeding stops.
    let both = QueueFacts(id: TorrentID(rawValue: "both"), position: 0, isFinished: true, ratio: 1, ratioLimit: 4, seedingMinutes: 90, seedTimeLimit: 100)
    #expect(both.goalProgress == 0.9)
  }

  // MARK: Conditions

  @Test func conditionsSayWhatHoldsTransfersBack() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let use = MobileDataUse(used: 0, limit: nil, since: now - 86_400, resets: now + 86_400)
    let wifi = ConnectionFacts(isAvailable: true, kind: .wifi, isMobile: false, wifiName: "Home", isRoaming: false)
    func reason(_ change: (inout RunConditions) -> Void, device: DeviceState = DeviceState(), connection: ConnectionFacts = wifi, used: Int64 = 0) -> WaitReason? {
      var rules = RunConditions()
      change(&rules)
      var use = use
      use.used = used
      return rules.reason(device: device, connection: connection, mobileData: use, now: now)
    }
    // Nothing measured holds nothing back.
    #expect(reason({ _ in }) == nil)
    #expect(reason({ $0.heat = .serious }, device: DeviceState(heat: .serious)) == .heat)
    #expect(reason({ $0.heat = .critical }, device: DeviceState(heat: .serious)) == nil)
    #expect(reason({ _ in }, device: DeviceState(heat: .critical)) == .heat)
    #expect(reason({ $0.heat = .never }, device: DeviceState(heat: .critical)) == nil)
    #expect(reason({ $0.minimumBattery = 0.2 }, device: DeviceState(isCharging: false, batteryLevel: 0.15)) == .lowBattery)
    #expect(reason({ $0.minimumBattery = 0.2 }, device: DeviceState(isCharging: true, batteryLevel: 0.15)) == nil)
    #expect(reason({ $0.minimumBattery = 0.2 }, device: DeviceState(batteryLevel: 0.15)) == nil)
    #expect(reason({ $0.onlyWhileCharging = true }, device: DeviceState(isCharging: false)) == .notCharging)
    #expect(reason({ $0.onlyWhileCharging = true }) == nil)
    var roaming = wifi
    roaming.isRoaming = true
    #expect(reason({ _ in }, connection: roaming) == .roaming)
    #expect(reason({ $0.allowsRoaming = true }, connection: roaming) == nil)
    let mobile = ConnectionFacts(isAvailable: true, kind: .cellular, isMobile: true, wifiName: nil, isRoaming: false)
    #expect(reason({ $0.mobileData = .never }, connection: mobile) == .mobileData)
    #expect(reason({ $0.mobileData = .never }) == nil)
    #expect(reason({ $0.mobileData = .limited(bytes: 1000, resetDay: 1) }, connection: mobile, used: 999) == nil)
    #expect(reason({ $0.mobileData = .limited(bytes: 1000, resetDay: 1) }, connection: mobile, used: 1000) == .dataLimit(resets: now + 86_400))
    // A hotspot counts as mobile data, whatever kind of network it looks like.
    let hotspot = ConnectionFacts(isAvailable: true, kind: .wifi, isMobile: true, wifiName: "Phone", isRoaming: false)
    #expect(reason({ $0.mobileData = .never }, connection: hotspot) == .mobileData)
    // Without a network, there's nothing to decide about it.
    let offline = ConnectionFacts(isAvailable: false, kind: .offline, isMobile: true, wifiName: nil, isRoaming: true)
    #expect(reason({ $0.mobileData = .never }, connection: offline) == nil)
    // Wi-Fi by name, without minding capital letters.
    #expect(reason({ $0.onlyNetworks = ["home"] }) == nil)
    var cafe = wifi
    cafe.wifiName = "Café"
    #expect(reason({ $0.onlyNetworks = ["Home"] }, connection: cafe) == .otherNetwork)
    #expect(reason({ $0.avoidedNetworks = ["CAFÉ"] }, connection: cafe) == .avoidedNetwork)
    var unknown = wifi
    unknown.wifiName = nil
    #expect(reason({ $0.avoidedNetworks = ["Office"] }, connection: unknown) == .networkNameUnknown)
    #expect(reason({ $0.onlyNetworks = ["Home"] }, connection: mobile) == nil)
    // Only while nobody uses the device.
    #expect(reason({ $0.idleSeconds = 600 }, device: DeviceState(isInUse: true)) == .inUse)
    #expect(reason({ $0.idleSeconds = 600 }, device: DeviceState(idleSince: now - 300)) == .inUse)
    #expect(reason({ $0.idleSeconds = 600 }, device: DeviceState(idleSince: now - 660)) == nil)
    #expect(reason({ $0.idleSeconds = 600 }) == nil)
    // The device comes first.
    #expect(reason({ $0.mobileData = .never; $0.idleSeconds = 600 }, device: DeviceState(heat: .critical, isInUse: true), connection: mobile) == .heat)
  }

  @Test func namesOfNetworksAreCutLikeTheStandardDoes() {
    #expect(DeviceState.networkName("  Home\u{0}\u{7} ") == "Home")
    #expect(DeviceState.networkName(String(repeating: "é", count: 40)).utf8.count == 32)
    #expect(DeviceState(wifiName: "\u{1}\u{2}", batteryLevel: 7).tidied == DeviceState(batteryLevel: 1))
    var rules = RunConditions()
    rules.onlyNetworks = ["Home", "home", "", "  Office  "] + (0..<500).map { "Network \($0)" }
    rules.minimumBattery = .nan
    rules.idleSeconds = 5
    let tidied = rules.tidied
    #expect(tidied.onlyNetworks.prefix(2) == ["Home", "Office"] && tidied.onlyNetworks.count == RunConditions.maximumNetworks)
    #expect(tidied.minimumBattery == nil && tidied.idleSeconds == 60)
  }

  @Test func waitReasonsAreReadBackAsTheyWereWritten() throws {
    let all: [WaitReason] = [
      .queue(.download, limit: 3), .queue(.seed, limit: 1), .queue(.any, limit: 15), .queue(.category, limit: 2), .timePlan(until: Date(timeIntervalSince1970: 1_800_000_000)),
      .timePlan(until: nil), .heat, .lowBattery, .notCharging, .roaming, .mobileData, .dataLimit(resets: Date(timeIntervalSince1970: 1_800_000_000)),
      .otherNetwork, .avoidedNetwork, .networkNameUnknown, .inUse,
    ]
    for reason in all {
      #expect(try JSONDecoder().decode(WaitReason.self, from: JSONEncoder().encode(reason)) == reason)
      #expect(!reason.message.isEmpty && !reason.kind.isEmpty)
    }
    #expect(Set(all.map(\.kind)).count == 12)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(WaitReason.self, from: Data("{\"kind\": \"later\"}".utf8)) }
  }

  // MARK: Mobile data

  @Test func aMonthOfTheDataPlanStartsOnItsDay() {
    let calendar = TimePlanTests.berlin
    let utc = TimePlanTests.utc
    // The 31st in February is its last day.
    var period = MobileDataRule.period(containing: utc("2026-02-15T11:00:00Z"), resetDay: 31, calendar: calendar)
    #expect(period.start == utc("2026-01-30T23:00:00Z") && period.end == utc("2026-02-27T23:00:00Z"))
    period = MobileDataRule.period(containing: utc("2026-03-30T10:00:00Z"), resetDay: 31, calendar: calendar)
    #expect(period.start == utc("2026-02-27T23:00:00Z") && period.end == utc("2026-03-30T22:00:00Z"))
    // March, with the change to summer time, is an hour shorter.
    period = MobileDataRule.period(containing: utc("2026-03-29T10:00:00Z"), resetDay: 1, calendar: calendar)
    #expect(period.start == utc("2026-02-28T23:00:00Z") && period.end == utc("2026-03-31T22:00:00Z"))
    #expect(period.duration == 31 * 86_400 - 3_600)
    // Across the end of a year.
    period = MobileDataRule.period(containing: utc("2026-12-31T12:00:00Z"), resetDay: 15, calendar: calendar)
    #expect(period.start == utc("2026-12-14T23:00:00Z") && period.end == utc("2027-01-14T23:00:00Z"))
    period = MobileDataRule.period(containing: utc("2027-01-02T12:00:00Z"), resetDay: 15, calendar: calendar)
    #expect(period.start == utc("2026-12-14T23:00:00Z"))
  }

  @Test func mobileDataIsCountedUntilAMonthEnds() async {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlData-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var configuration = SessionConfiguration(downloadDirectory: root)
    configuration.queue.conditions.mobileData = .limited(bytes: 1_000, resetDay: 1)
    let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "library.sqlite"))
    let now = Date()
    let period = MobileDataRule.period(containing: now, resetDay: 1, calendar: TimePlans.calendar)
    #expect(await session.noteMobileData(600, at: now) == false)
    #expect(await session.mobileDataUse(at: now).used == 600)
    // Crossing the limit changes what may run, and so does the next month.
    #expect(await session.noteMobileData(400, at: now) == true)
    #expect(await session.mobileDataUse(at: now) == MobileDataUse(used: 1_000, limit: 1_000, since: period.start, resets: period.end))
    let next = period.end.addingTimeInterval(60)
    #expect(await session.noteMobileData(0, at: next) == true)
    #expect(await session.mobileDataUse(at: next).used == 0)
    await session.resetMobileDataCount()
    #expect(await session.mobileDataUse(at: Date()).used == 0)
  }

  // MARK: In a session

  /// Two links that find nobody, and one place for downloads: once the first hardly moves for two seconds, the second starts.
  @Test(.timeLimit(.minutes(1))) func aSlowTransferMakesRoomInASession() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlSlow-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var configuration = SessionConfiguration(downloadDirectory: root)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.maxActiveDownloads = 1
    configuration.queue.slow = SlowTransfers(isEnabled: true, downloadThreshold: 1024, uploadThreshold: 1024, patience: 2)
    let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "library.sqlite"))
    defer { Task { await session.shutdown() } }
    await session.start()
    let first = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "1", count: 40))&dn=First")
    let second = try await session.add(magnet: "magnet:?xt=urn:btih:\(String(repeating: "2", count: 40))&dn=Second")
    var sawWaiting = false
    for await update in await session.updates() {
      guard let a = update.torrents.first(where: { $0.id == first }), let b = update.torrents.first(where: { $0.id == second }) else { continue }
      if b.activity == .queuedForDownload, b.waitReason == .queue(.download, limit: 1) { sawWaiting = true }
      if a.activity == .fetchingMetadata, b.activity == .fetchingMetadata { break }
    }
    #expect(sawWaiting)
    await session.shutdown()
  }
}
