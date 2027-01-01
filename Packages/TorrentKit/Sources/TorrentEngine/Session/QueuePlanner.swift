import Foundation

/// What the queue knows about one transfer when it decides, gathered from its controller in one go.
struct QueueFacts: Sendable, Hashable {
  var id: TorrentID
  var position: Int
  var priority: TransferPriority = .normal
  /// The person wants it to run.
  var isActive = true
  var isForced = false
  var isFinished = false
  var hasError = false
  var isRunning = false
  var ratio: Double = 0
  var ratioLimit: Double?
  var seedingMinutes = 0
  var seedTimeLimit: Int?
  /// In the swarm, from the last tracker that said.
  var swarmSeeds: Int?
  var lastUploaded: Date?
  var category: String?

  /// A seed that reached its seeding goal stops.
  var hasReachedGoal: Bool {
    guard isFinished, isActive, !isForced else { return false }
    if let ratioLimit, ratio >= ratioLimit { return true }
    if let seedTimeLimit, seedingMinutes >= seedTimeLimit { return true }
    return false
  }

  /// How far it is towards its seeding goal, from 0, or nil without one. With two goals, the nearer one counts, since
  /// that's where it stops.
  var goalProgress: Double? {
    var progress: [Double] = []
    if let ratioLimit, ratioLimit > 0 { progress.append(ratio / ratioLimit) }
    if let seedTimeLimit, seedTimeLimit > 0 { progress.append(Double(seedingMinutes) / Double(seedTimeLimit)) }
    return progress.max()
  }
}

/// What the queue does with one transfer in a round.
enum QueueDecision: Sendable, Hashable {
  /// It runs, and takes one of the places of its kind.
  case run
  /// It runs, but it hardly moves, so it takes no place.
  case runSlowly
  /// It waits, and says why.
  case wait(WaitReason)
  /// It waits until there's memory for it, which its own notice says.
  case waitForMemory
  /// The person paused or stopped it, or it failed.
  case rest
  /// It reached its seeding goal: it stops.
  case reachedGoal

  var runs: Bool { self == .run || self == .runSlowly }
}

/// One round of the queue: which transfers run, in which order they get their places, and why the others wait.
///
/// It decides one transfer after the other, in the order of `ranked`, and is told what became of each with `commit`, so
/// that the session can ask about memory in between. `round` does all of it at once, for tests and previews.
struct QueuePlanner {
  struct Limits: Sendable, Hashable {
    var downloads: Int
    var seeds: Int
    var total: Int
    /// The places of categories that have their own, by their IDs.
    var categories: [String: CategoryQueueRules] = [:]
  }

  let limits: Limits
  let rules: QueueRules
  let effect: PlanEffect
  /// What holds back every transfer, from the conditions.
  let hold: WaitReason?
  /// Running transfers that hardly move.
  let slow: Set<TorrentID>
  /// When the plans' pauses end, for every transfer under "" and for paused categories under their IDs.
  let pauseEnds: [String: Date]

  private(set) var downloads = 0
  private(set) var seeds = 0
  private(set) var total = 0
  private var slowDownloads = 0
  private var slowSeeds = 0
  private var categoryDownloads: [String: Int] = [:]
  private var categorySeeds: [String: Int] = [:]

  init(limits: Limits, rules: QueueRules, effect: PlanEffect = PlanEffect(), hold: WaitReason? = nil, slow: Set<TorrentID> = [], pauseEnds: [String: Date] = [:]) {
    self.limits = limits
    self.rules = rules
    self.effect = effect
    self.hold = hold
    self.slow = rules.slow.isEnabled ? slow : []
    self.pauseEnds = pauseEnds
  }

  /// What becomes of this transfer, given what was decided before it in this round.
  func decide(_ facts: QueueFacts) -> QueueDecision {
    if facts.hasReachedGoal { return .reachedGoal }
    guard facts.isActive, !facts.hasError else { return .rest }
    if let hold { return .wait(hold) }
    if !facts.isForced, effect.pauses(category: facts.category) {
      let end = effect.pausesAll ? pauseEnds[""] : facts.category.flatMap { pauseEnds[$0] }
      return .wait(.timePlan(until: end))
    }
    // Force start goes past the queue, but takes its place there.
    if facts.isForced { return .run }
    if slow.contains(facts.id) {
      // As many as there are places may run like this besides, so that they can't all go at once.
      if facts.isFinished {
        return slowSeeds < limits.seeds && slowSeeds + slowDownloads < limits.total ? .runSlowly : .wait(.queue(.seed, limit: limits.seeds))
      }
      return slowDownloads < limits.downloads && slowSeeds + slowDownloads < limits.total
        ? .runSlowly : .wait(.queue(.download, limit: limits.downloads))
    }
    if facts.isFinished {
      if seeds >= limits.seeds { return .wait(.queue(.seed, limit: limits.seeds)) }
    } else if downloads >= limits.downloads {
      return .wait(.queue(.download, limit: limits.downloads))
    }
    if total >= limits.total { return .wait(.queue(.any, limit: limits.total)) }
    if let category = facts.category, let rule = limits.categories[category] {
      if facts.isFinished, let most = rule.maxActiveSeeds, categorySeeds[category, default: 0] >= most { return .wait(.queue(.category, limit: most)) }
      if !facts.isFinished, let most = rule.maxActiveDownloads, categoryDownloads[category, default: 0] >= most {
        return .wait(.queue(.category, limit: most))
      }
    }
    return .run
  }

  /// Counts what was decided for this transfer, which may differ from `decide`'s answer, such as when there's no memory for it.
  mutating func commit(_ facts: QueueFacts, _ decision: QueueDecision) {
    switch decision {
    case .run:
      if facts.isFinished { seeds += 1 } else { downloads += 1 }
      total += 1
      if let category = facts.category {
        if facts.isFinished { categorySeeds[category, default: 0] += 1 } else { categoryDownloads[category, default: 0] += 1 }
      }
    case .runSlowly:
      if facts.isFinished { slowSeeds += 1 } else { slowDownloads += 1 }
    case .wait, .waitForMemory, .rest, .reachedGoal: break
    }
  }

  /// Every transfer's decision in one round, when every one may have the memory it needs.
  mutating func round(_ facts: [QueueFacts], pinned: Set<TorrentID> = [], resting: Set<TorrentID> = []) -> [TorrentID: QueueDecision] {
    var result: [TorrentID: QueueDecision] = [:]
    for transfer in Self.ranked(facts, order: rules.seedingOrder, pinned: pinned, resting: resting) {
      let decision = decide(transfer)
      commit(transfer, decision)
      result[transfer.id] = decision
    }
    return result
  }

  /// The order in which transfers get their places: priority first, then their place in the queue. Seeds by need take the
  /// places in the queue that seeds have among themselves, so downloads and seeds keep their turns. Slow ones that had
  /// to make room let the others of their priority go first for a while.
  /// - Parameter pinned: Seeds that started a short while ago, which keep their places while seeding by need.
  static func ranked(_ facts: [QueueFacts], order: SeedingOrder, pinned: Set<TorrentID> = [], resting: Set<TorrentID> = []) -> [QueueFacts] {
    var place: [TorrentID: Int] = [:]
    for transfer in facts { place[transfer.id] = transfer.position }
    if order == .need {
      for priority in TransferPriority.allCases {
        let seeds = facts.filter { $0.isFinished && $0.priority == priority }
        guard seeds.count > 1 else { continue }
        let places = seeds.map(\.position).sorted()
        let byNeed = seeds.sorted { needs($0, before: $1, pinned: pinned) }
        for (position, seed) in zip(places, byNeed) { place[seed.id] = position }
      }
    }
    return facts.sorted { a, b in
      if a.priority != b.priority { return a.priority > b.priority }
      let isResting = (resting.contains(a.id), resting.contains(b.id))
      if isResting.0 != isResting.1 { return isResting.1 }
      return (place[a.id] ?? a.position, a.id.rawValue) < (place[b.id] ?? b.position, b.id.rawValue)
    }
  }

  /// Whether one seed needs its place more than another: one that just started keeps it; then whoever hasn't reached its
  /// goal yet, the furthest from it first; then the swarm with fewer seeds, where one that isn't known counts as none; then
  /// whoever went longer without uploading; then the queue.
  static func needs(_ a: QueueFacts, before b: QueueFacts, pinned: Set<TorrentID>) -> Bool {
    let isPinned = (pinned.contains(a.id), pinned.contains(b.id))
    if isPinned.0 != isPinned.1 { return isPinned.0 }
    switch (a.goalProgress, b.goalProgress) {
    case (let x?, let y?) where x != y: return x < y
    case (.some, nil): return true
    case (nil, .some): return false
    default: break
    }
    let seeds = (a.swarmSeeds ?? 0, b.swarmSeeds ?? 0)
    if seeds.0 != seeds.1 { return seeds.0 < seeds.1 }
    let uploaded = (a.lastUploaded ?? .distantPast, b.lastUploaded ?? .distantPast)
    if uploaded.0 != uploaded.1 { return uploaded.0 < uploaded.1 }
    return a.position < b.position
  }
}

/// Tells which running transfers hardly move: slower than the threshold for at least the patience. One that's faster again
/// counts again at once. A slow one that the queue had to stop lets the others go first for a while.
struct PaceWatch: Sendable {
  private struct Pace: Sendable {
    var quietSince: ContinuousClock.Instant?
    var isSlow = false
  }

  private var paces: [TorrentID: Pace] = [:]
  private var resting: [TorrentID: ContinuousClock.Instant] = [:]

  var slow: Set<TorrentID> { Set(paces.filter(\.value.isSlow).keys) }

  func resting(at now: ContinuousClock.Instant) -> Set<TorrentID> { Set(resting.filter { $0.value > now }.keys) }

  /// Notes how fast a running transfer went.
  /// - Returns: Whether that changed whether it's slow.
  mutating func note(_ id: TorrentID, rate: Double, threshold: Int, patience: Duration, at now: ContinuousClock.Instant) -> Bool {
    var pace = paces[id] ?? Pace()
    let wasSlow = pace.isSlow
    if rate >= Double(threshold) {
      pace.quietSince = nil
      pace.isSlow = false
    } else {
      let since = pace.quietSince ?? now
      pace.quietSince = since
      pace.isSlow = now - since >= patience
    }
    paces[id] = pace
    return pace.isSlow != wasSlow
  }

  /// It doesn't run anymore, and its patience starts again when it does.
  /// - Parameter rest: How long it lets the others go first, if it was slow and had to make room.
  mutating func stopped(_ id: TorrentID, rest: Duration?, at now: ContinuousClock.Instant) {
    let wasSlow = paces.removeValue(forKey: id)?.isSlow == true
    if wasSlow, let rest { resting[id] = now + rest }
  }

  /// Forgets transfers that are gone, and rests that are over.
  mutating func keep(only ids: Set<TorrentID>, at now: ContinuousClock.Instant) {
    paces = paces.filter { ids.contains($0.key) }
    resting = resting.filter { ids.contains($0.key) && $0.value > now }
  }

  mutating func reset() {
    paces = [:]
    resting = [:]
  }
}
