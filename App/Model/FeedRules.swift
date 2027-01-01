import Foundation
import Observation
import OSLog
import TorrentEngine

/// One thing that was downloaded from a feed, by a rule or by the person.
struct FeedHistoryEntry: Codable, Identifiable, Hashable, Sendable {
  enum Outcome: String, Codable, Sendable {
    case added
    /// It was in the list already.
    case alreadyThere
    case failed
  }

  var id = UUID()
  var date: Date
  /// Nil when the person downloaded it.
  var rule: UUID?
  /// As the rule was called then.
  var ruleName: String
  var feed: UUID
  var feedTitle: String
  var title: String
  /// "S01E02", when it's an episode.
  var episode: String?
  var outcome: Outcome
  var message: String?
  /// The transfer it became.
  var torrent: String?
}

/// How a rule has been doing.
struct FeedRuleStats: Codable, Hashable, Sendable {
  var lastMatched: Date?
  var downloads: Int?
}

/// An episode that waits for a better quality, for showing.
struct FeedWaiting: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var rule: UUID
  var show: String
  var episode: String
  var until: Date
  /// The title of the best release that came so far.
  var best: String
}

/// What a rule would do with one item, for the preview.
struct FeedPreviewEntry: Codable, Identifiable, Hashable, Sendable {
  var id: String
  var feedID: UUID
  var itemID: String
  var title: String
  var feedTitle: String
  var published: Date?
  var decision: FeedVerdict.Decision
  var reasons: [FeedReason]
  var episode: String?
  var quality: String?
  var waitsUntil: Date?
  /// The rule that comes earlier and takes it.
  var otherRule: UUID?

  init(item: FeedItem, feedTitle: String, verdict: FeedVerdict) {
    id = "\(item.feedID.uuidString)/\(item.id)"
    feedID = item.feedID
    itemID = item.id
    title = item.title
    self.feedTitle = feedTitle
    published = item.published ?? item.firstSeen
    decision = verdict.decision
    reasons = verdict.reasons
    episode = verdict.episode
    quality = verdict.quality
    waitsUntil = verdict.waitsUntil
    otherRule = verdict.otherRule
  }
}

/// Rules for feeds, kept apart from them: what they choose (`FeedRuleEngine`, in the engine), the episodes of series they
/// took, what waits for a better quality, and a history of what was downloaded by which rule.
///
/// Matching runs away from the main thread, one pass at a time, so that two feeds that arrive together can't both take
/// one episode and no pattern can hold up the app. Saved in "Feed Rules.json" with a version, read leniently.
@Observable
@MainActor
final class FeedRuleStore {
  /// In their order: the first whose conditions fit an item decides.
  private(set) var rules: [FeedRule] = []
  /// The newest first.
  private(set) var history: [FeedHistoryEntry] = []
  private(set) var stats: [UUID: FeedRuleStats] = [:]
  /// What went wrong with a rule when it was last used, such as a pattern that was stopped.
  private(set) var problems: [UUID: String] = [:]
  /// Episodes that wait for a better quality, the one that's due first first.
  private(set) var waiting: [FeedWaiting] = []
  @ObservationIgnored private(set) var ledger = SeriesLedger()
  /// The paired server whose rules this copy shows, or nil for this device's own (ServerMirror.swift).
  @ObservationIgnored weak var server: ServerMirror?
  @ObservationIgnored private let storageURL: URL
  @ObservationIgnored private var queue: Task<Void, Never>?
  @ObservationIgnored private let logger = Logger(subsystem: "Swirl", category: "Feeds")

  static let historyLimit = 1_000

  private struct Archive: Codable {
    static let currentVersion = 1
    var version: Int
    var rules: [FeedRule]
    var ledger: SeriesLedger
    var history: [FeedHistoryEntry]
    var stats: [String: FeedRuleStats]

    init(rules: [FeedRule], ledger: SeriesLedger, history: [FeedHistoryEntry], stats: [String: FeedRuleStats]) {
      version = Self.currentVersion
      self.rules = rules
      self.ledger = ledger
      self.history = history
      self.stats = stats
    }

    /// One rule or entry that can't be read is left out, instead of taking the others with it.
    init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
      rules = (try? c.decodeIfPresent([SavedList.Lenient<FeedRule>].self, forKey: .rules))?.compactMap(\.value) ?? []
      ledger = (try? c.decodeIfPresent(SeriesLedger.self, forKey: .ledger)) ?? SeriesLedger()
      history = (try? c.decodeIfPresent([SavedList.Lenient<FeedHistoryEntry>].self, forKey: .history))?.compactMap(\.value) ?? []
      stats = (try? c.decodeIfPresent([String: FeedRuleStats].self, forKey: .stats)) ?? [:]
    }

    private enum CodingKeys: String, CodingKey { case version, rules, ledger, history, stats }
  }

  init(storageURL: URL) { self.storageURL = storageURL }

  /// What the paired server has, in the copy that shows it (ServerMirror.swift). This device's own store never gets it.
  func show(server rules: [FeedRule], history: [FeedHistoryEntry], waiting: [FeedWaiting], stats: [UUID: FeedRuleStats], problems: [UUID: String]) {
    self.rules = rules
    self.history = history
    self.waiting = waiting
    self.stats = stats
    self.problems = problems
  }

  func load() {
    guard let data = try? Data(contentsOf: storageURL) else { return }
    guard let archive = try? JSONDecoder().decode(Archive.self, from: data) else {
      SavedList.setAside(storageURL)
      return
    }
    rules = Array(archive.rules.prefix(FeedRule.maximumRules)).map(\.tidied)
    ledger = archive.ledger
    ledger.keep(only: Set(rules.map(\.id)))
    history = Array(archive.history.prefix(Self.historyLimit))
    stats = Dictionary(archive.stats.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { first, _ in first })
    refreshWaiting()
  }

  func rule(_ id: UUID?) -> FeedRule? { id.flatMap { id in rules.first { $0.id == id } } }

  /// Whether anything downloads by itself, which Android needs to know to look at feeds while the app is closed.
  var downloadsAutomatically: Bool { rules.contains(where: \.isEnabled) }

  /// When something that waits for a better quality is due.
  var nextDeadline: Date? { waiting.map(\.until).min() }

  // MARK: Changing rules

  /// Saves a new or changed rule. A pattern that can't be used is refused, with the reason.
  @discardableResult
  func save(_ rule: FeedRule) throws -> FeedRule {
    if let server { return try server.saveRule(rule, applyingNow: false) }
    var rule = rule.tidied
    if let problem = rule.problems.first { throw FeedRuleProblem.pattern(problem) }
    if rule.name.trimmingCharacters(in: .whitespaces).isEmpty { rule.name = rule.suggestedName }
    if let index = rules.firstIndex(where: { $0.id == rule.id }) {
      rule.created = rules[index].created ?? rule.created
      rules[index] = rule
    } else {
      guard rules.count < FeedRule.maximumRules else { throw FeedRuleProblem.tooMany }
      rule.created = rule.created ?? .now
      rules.append(rule)
    }
    problems[rule.id] = nil
    save()
    return rule
  }

  func remove(_ id: UUID) {
    if let server { return server.removeRule(id) }
    rules.removeAll { $0.id == id }
    stats[id] = nil
    problems[id] = nil
    let kept = Set(rules.map(\.id))
    changeLedger { $0.keep(only: kept) }
    save()
  }

  func setEnabled(_ id: UUID, _ isOn: Bool) {
    if let server { return server.setRuleEnabled(id, isOn) }
    guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
    rules[index].isEnabled = isOn
    save()
  }

  /// Moves a rule to another place in the order, which decides when two rules fit the same item.
  func move(_ id: UUID, to position: Int) {
    if let server { return server.moveRule(id, to: position) }
    guard let from = rules.firstIndex(where: { $0.id == id }) else { return }
    let rule = rules.remove(at: from)
    rules.insert(rule, at: min(max(position, 0), rules.count))
    save()
  }

  /// Forgets which episodes a series rule took, so that it takes them again.
  func resetEpisodes(_ id: UUID) {
    if let server { return server.resetEpisodes(id) }
    changeLedger {
      $0.taken[id.uuidString] = nil
      $0.waiting[id.uuidString] = nil
    }
  }

  /// Forgets what a rule downloaded, or everything with nil.
  func clearHistory(rule: UUID?) {
    if let server { return server.clearHistory(rule: rule) }
    if let rule { history.removeAll { $0.rule == rule } } else { history.removeAll() }
    save()
  }

  /// The rule for the words a feed's filter of an earlier version had, made, changed or removed. Returns its ID.
  func setFilter(_ words: String, for feed: Feed) -> UUID? {
    let existing = rules.first { $0.origin == feed.id } ?? rule(feed.filterRule)
    guard !words.isEmpty else {
      if let existing { remove(existing.id) }
      return nil
    }
    var made = existing ?? FeedRule(name: feed.title, feeds: [feed.id], origin: feed.id, created: .now)
    made.conditions = [.containsAll(words)]
    made.feeds = [feed.id]
    made.origin = feed.id
    made.isEnabled = true
    do {
      return try save(made).id
    } catch {
      logger.error("A feed's filter couldn't become a rule: \(error.kindForLog, privacy: .public) \(String(describing: error), privacy: .private)")
      return nil
    }
  }

  /// A feed is gone: the rule made from its filter goes too, and the others stop reading it.
  func feedRemoved(_ id: UUID) {
    for rule in rules where rule.origin == id { remove(rule.id) }
    for index in rules.indices where rules[index].feeds.contains(id) {
      rules[index].feeds.removeAll { $0 == id }
      // A rule that read only this feed would read every feed now.
      if rules[index].feeds.isEmpty {
        rules[index].feeds = [id]
        rules[index].isEnabled = false
      }
    }
    save()
  }

  // MARK: Matching

  /// What to download of new items, and of `again`, the ones a feed still lists that rules turned down only for what can
  /// still change, such as too few seeds. With `only`, just that rule is tried, for what it fits among the items there are.
  func decide(_ candidates: [FeedCandidate], again: [FeedCandidate] = [], only: UUID? = nil) async -> [FeedDownload] {
    let tried = rules.filter { only == nil || $0.id == only }
    let again = again.filter { ledger.isUndecided($0) }
    guard tried.contains(where: \.isEnabled), !candidates.isEmpty || !again.isEmpty else { return [] }
    return await serially { [self] in
      // The engine looks at the ledger again inside the pass, so that what another pass took meanwhile isn't taken twice.
      let engine = FeedRuleEngine(rules: rules, ledger: ledger, now: .now)
      let result = await Task.detached(priority: .utility) {
        var engine = engine
        engine.deadline = ContinuousClock.now.advanced(by: .seconds(20))
        let downloads = engine.decide(candidates, again: again, only: only)
        return (downloads, engine)
      }.value
      take(result.1)
      for download in result.0 { noteMatch(download.rule) }
      return result.0
    }
  }

  /// What waited long enough for a better quality, with the best release that came.
  func expire() async -> [FeedDownload] {
    let hasClaims = ledger.taken.values.contains { $0.values.contains { !$0.isConfirmed } }
    guard !ledger.waiting.isEmpty || hasClaims else { return [] }
    return await serially { [self] in
      var engine = FeedRuleEngine(rules: rules, ledger: ledger, now: .now)
      let downloads = engine.expire()
      take(engine)
      for download in downloads { noteMatch(download.rule) }
      return downloads
    }
  }

  /// What a rule, saved or not, would do with these items, and why. Nothing is changed by it.
  func preview(_ rule: FeedRule, _ candidates: [FeedCandidate]) async -> [FeedVerdict] {
    let engine = FeedRuleEngine(rules: rules, ledger: ledger, now: .now)
    return await Task.detached(priority: .userInitiated) {
      var engine = engine
      engine.deadline = ContinuousClock.now.advanced(by: .seconds(10))
      return engine.preview(rule, candidates)
    }.value
  }

  // MARK: What happened

  func added(_ download: FeedDownload, torrent: TorrentID?, isNew: Bool, feedTitle: String) {
    record(
      FeedHistoryEntry(
        date: .now, rule: download.rule, ruleName: rule(download.rule)?.name ?? "", feed: download.candidate.feed, feedTitle: feedTitle,
        title: download.candidate.title, episode: download.episode, outcome: isNew ? .added : .alreadyThere, torrent: torrent?.rawValue))
    var stat = stats[download.rule] ?? FeedRuleStats()
    stat.lastMatched = .now
    stat.downloads = (stat.downloads ?? 0) + 1
    stats[download.rule] = stat
    if !download.keys.isEmpty {
      let keys = download.keys, rule = download.rule, title = download.candidate.title
      changeLedger { $0.confirm(keys, rule: rule, title: title) }
    }
    save()
  }

  /// It couldn't be added after all: its episode can come with another release. Without a message, nothing is noted.
  func failed(_ download: FeedDownload, message: String?, feedTitle: String) {
    if let message {
      record(
        FeedHistoryEntry(
          date: .now, rule: download.rule, ruleName: rule(download.rule)?.name ?? "", feed: download.candidate.feed, feedTitle: feedTitle,
          title: download.candidate.title, episode: download.episode, outcome: .failed, message: message))
    }
    if !download.keys.isEmpty {
      let keys = download.keys, rule = download.rule
      changeLedger { $0.release(keys, rule: rule) }
    }
    save()
  }

  /// The person downloaded an item. Series rules that fit it count its episode as taken.
  func downloadedByHand(_ candidate: FeedCandidate, torrent: TorrentID?, feedTitle: String) {
    record(
      FeedHistoryEntry(
        date: .now, rule: nil, ruleName: "", feed: candidate.feed, feedTitle: feedTitle, title: candidate.title, episode: ReleaseName(candidate.title).episode?.title,
        outcome: .added, torrent: torrent?.rawValue))
    save()
    guard rules.contains(where: { $0.isEnabled && $0.series != nil && $0.reads(candidate.feed) }) else { return }
    Task {
      await serially { [self] in
        let engine = FeedRuleEngine(rules: rules, ledger: ledger, now: .now)
        let after = await Task.detached(priority: .utility) {
          var engine = engine
          engine.deadline = ContinuousClock.now.advanced(by: .seconds(10))
          engine.noteTaken(candidate)
          return engine
        }.value
        take(after)
      }
    }
  }

  private func record(_ entry: FeedHistoryEntry) {
    history.insert(entry, at: 0)
    if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
  }

  private func noteMatch(_ id: UUID) {
    var stat = stats[id] ?? FeedRuleStats()
    stat.lastMatched = .now
    stats[id] = stat
  }

  // MARK: The ledger

  /// One pass or change of the ledger at a time.
  private func serially<Value: Sendable>(_ work: @escaping @MainActor @Sendable () async -> Value) async -> Value {
    let previous = queue
    let task = Task { @MainActor in
      await previous?.value
      return await work()
    }
    queue = Task { _ = await task.value }
    return await task.value
  }

  private func changeLedger(_ change: @escaping @MainActor @Sendable (inout SeriesLedger) -> Void) {
    Task {
      await serially { [self] in
        change(&ledger)
        refreshWaiting()
        save()
      }
    }
  }

  /// What a pass found: the ledger, and what went wrong with rules.
  private func take(_ engine: FeedRuleEngine) {
    ledger = engine.ledger
    ledger.keep(only: Set(rules.map(\.id)))
    for (id, problem) in engine.problems { problems[id] = problem }
    refreshWaiting()
    save()
  }

  private func refreshWaiting() {
    waiting = ledger.waiting.flatMap { rule, entries in
      entries.compactMap { key, entry in
        UUID(uuidString: rule).map { FeedWaiting(id: "\(rule)|\(key)", rule: $0, show: entry.show, episode: entry.episode, until: entry.until, best: entry.best.title) }
      }
    }
    .sorted { $0.until < $1.until }
  }

  #if DEBUG
  /// Sample rules and history for interface review. Nothing is saved.
  func showSamples(linux: Feed, films: Feed) {
    let ubuntu = FeedRule(name: "Ubuntu LTS", feeds: [linux.id], conditions: [.containsAll("ubuntu lts")], origin: linux.id, created: .now)
    let fourK = FeedRule(
      name: "Open Movies in 4K", feeds: [films.id], conditions: [.containsAny("2160p, 4k"), .containsNone("cam"), .size(atLeast: nil, atMost: 20_000_000_000)],
      action: FeedAction(startsPaused: false, priority: .high, labels: ["Films"]), created: .now)
    rules = [ubuntu, fourK]
    history = [
      FeedHistoryEntry(
        date: .now.addingTimeInterval(-2 * 3_600), rule: ubuntu.id, ruleName: ubuntu.name, feed: linux.id, feedTitle: linux.title,
        title: "Ubuntu 26.04.1 LTS Desktop (arm64)", outcome: .added),
      FeedHistoryEntry(
        date: .now.addingTimeInterval(-20 * 3_600), rule: nil, ruleName: "", feed: linux.id, feedTitle: linux.title, title: "Fedora Workstation 44 Live",
        outcome: .added),
    ]
    stats = [ubuntu.id: FeedRuleStats(lastMatched: .now.addingTimeInterval(-2 * 3_600), downloads: 1)]
  }
  #endif

  private func save() {
    SavedList.save(
      Archive(rules: rules, ledger: ledger, history: history, stats: Dictionary(stats.map { ($0.key.uuidString, $0.value) }, uniquingKeysWith: { first, _ in first })),
      to: storageURL)
  }
}

extension FeedRule {
  /// A rule that would take items like this one: its series from this episode on, or its name, from its feed.
  static func taking(_ item: FeedItem) -> FeedRule {
    let release = ReleaseName(item.title)
    let name = release.show.isEmpty ? item.title : release.show
    var rule = FeedRule(name: String(name.prefix(80)), feeds: [item.feedID])
    if release.episode != nil, !release.show.isEmpty {
      rule.series = SeriesOptions(title: release.show, start: SeriesStart(item.title))
    } else {
      rule.conditions = [.containsAll(String(name.prefix(FeedCondition.maximumTextLength)))]
    }
    return rule
  }
}
