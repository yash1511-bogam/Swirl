import Foundation

/// Why an item does or doesn't fit a rule, in words for people.
public struct FeedReason: Sendable, Hashable, Codable {
  public enum Kind: String, Sendable, Codable {
    case words, pattern, size, age, category, seeds, series, episode, quality, waiting, duplicate, otherRule, decision
  }

  public var kind: Kind
  public var fits: Bool
  public var text: String

  public init(kind: Kind, fits: Bool, text: String) {
    self.kind = kind
    self.fits = fits
    self.text = text
  }
}

/// What a rule would do with an item, and why.
public struct FeedVerdict: Sendable, Hashable, Codable {
  public enum Decision: String, Sendable, Codable {
    /// It would be downloaded now.
    case download
    /// It fits, and waits for a better quality.
    case wait
    /// It fits, but isn't taken: an episode the rule has, one before its start, a whole season.
    case skip
    case noMatch
    case downloaded
    /// A rule that comes earlier takes it.
    case otherRule
  }

  public var feed: UUID
  public var item: String
  public var decision: Decision
  public var reasons: [FeedReason] = []
  /// "S01E02", when it's an episode.
  public var episode: String?
  /// "1080p WEB-DL".
  public var quality: String?
  public var waitsUntil: Date?
  public var otherRule: UUID?
}

/// What a rule decided to download.
public struct FeedDownload: Sendable, Hashable {
  public var candidate: FeedCandidate
  public var rule: UUID
  /// The episodes it takes, in the ledger's words. Confirm or release them once it's clear whether it was added.
  public var keys: [String]
  /// "S01E02".
  public var episode: String?
  /// A PROPER or REPACK of an episode that was downloaded before.
  public var isCorrection: Bool

  public init(candidate: FeedCandidate, rule: UUID, keys: [String], episode: String?, isCorrection: Bool) {
    self.candidate = candidate
    self.rule = rule
    self.keys = keys
    self.episode = episode
    self.isCorrection = isCorrection
  }
}

/// Matches items with rules and decides what's downloaded. It's a value that waits for nothing, so the app runs it away
/// from its main thread, and no pattern can hold anything up: each has a budget of steps for the whole pass, every title
/// one of its own, and there's a deadline.
public struct FeedRuleEngine: Sendable {
  public private(set) var rules: [FeedRule]
  public var ledger: SeriesLedger
  public var now: Date
  /// Steps all titles together may take with one pattern in one pass.
  public var patternBudget = 40_000_000
  /// Steps one title may take with one pattern.
  public var titleBudget = TitlePattern.defaultBudget
  /// When patterns stop, whatever is left.
  public var deadline: ContinuousClock.Instant?
  /// What went wrong with rules while matching, by rule, in words for people.
  public private(set) var problems: [UUID: String] = [:]

  private var patterns: [String: Result<TitlePattern, TitlePattern.Problem>] = [:]
  private var budgets: [String: Int] = [:]
  private var releases: [String: ReleaseName] = [:]
  private var subjects: [String: PatternSubject] = [:]
  private var normalized: [String: String] = [:]

  /// Claims that were never confirmed by then were never added: the app gives an episode back as soon as it knows.
  static let claimLifetime: TimeInterval = 2 * 86_400

  public init(rules: [FeedRule], ledger: SeriesLedger, now: Date = Date()) {
    self.rules = Array(rules.prefix(FeedRule.maximumRules)).map(\.tidied)
    self.ledger = ledger
    self.now = now
  }

  // MARK: Deciding

  /// What to download of these items, which are new, and of `again`, the ones a feed still lists that an earlier pass left
  /// undecided (`SeriesLedger.undecided`). Rules are tried in their order; the first whose conditions fit decides. Series
  /// rules note in the ledger what they take, and what waits for a better quality. With `only`, just that rule is tried.
  public mutating func decide(_ candidates: [FeedCandidate], again listed: [FeedCandidate] = [], only: UUID? = nil) -> [FeedDownload] {
    var downloads: [FeedDownload] = []
    var picked = Set<String>()
    let enabled = rules.filter { $0.isEnabled && (only == nil || $0.id == only) }
    guard !enabled.isEmpty else { return [] }
    ledger.undecided = ledger.undecided.filter { $0.value > now }
    // What another pass took or settled meanwhile isn't looked at again.
    var seen = Set(candidates.map(SeriesLedger.key))
    let again = listed.filter { seen.insert(SeriesLedger.key($0)).inserted && ledger.isUndecided($0) }
    for candidate in (candidates + again).sorted(by: { $0.date < $1.date }) {
      guard !candidate.isDownloaded else {
        ledger.undecided[SeriesLedger.key(candidate)] = nil
        continue
      }
      // A rule before the one that decides turned it down only for what its feed can still change.
      var mayFitLater = false
      var isTaken = false
      for rule in enabled where rule.reads(candidate.feed) {
        let fit = judge(rule, candidate)
        if fit == .later { mayFitLater = true }
        guard fit == .fits else { continue }
        guard let series = rule.series else {
          if picked.insert(Self.identity(candidate)).inserted {
            downloads.append(FeedDownload(candidate: candidate, rule: rule.id, keys: [], episode: nil, isCorrection: false))
          }
          isTaken = true
          break
        }
        let step = seriesStep(rule, series, candidate, explain: false)
        if case .otherSeries = step.outcome { continue }
        if case .download(let chosen, let keys, let episode, let isCorrection) = step.outcome {
          if picked.insert(Self.identity(chosen)).inserted {
            downloads.append(FeedDownload(candidate: chosen, rule: rule.id, keys: keys, episode: episode, isCorrection: isCorrection))
          }
          isTaken = Self.identity(chosen) == Self.identity(candidate)
        }
        break
      }
      noteUndecided(candidate, mayFitLater && !isTaken, isEveryRule: only == nil)
    }
    // What's taken is never looked at again, also when it was the best release another item waited for. A series rule that
    // waited with it for a better quality forgets it, so that it doesn't take it a second time when the wait ends.
    guard !downloads.isEmpty else { return downloads }
    let takenItems = Set(downloads.map { Self.identity($0.candidate) })
    for download in downloads { ledger.undecided[SeriesLedger.key(download.candidate)] = nil }
    for (rule, entries) in ledger.waiting {
      for (key, entry) in entries where takenItems.contains(Self.identity(entry.best)) { ledger.waiting[rule]?[key] = nil }
    }
    return downloads
  }

  /// Notes whether rules look at an item again. A pass with one rule doesn't settle what the others left open.
  private mutating func noteUndecided(_ candidate: FeedCandidate, _ isUndecided: Bool, isEveryRule: Bool) {
    let key = SeriesLedger.key(candidate)
    guard isUndecided else {
      if isEveryRule { ledger.undecided[key] = nil }
      return
    }
    // The time counts from when Swirl first saw it, not from the last look.
    let until = candidate.firstSeen.addingTimeInterval(SeriesLedger.undecidedLifetime)
    guard ledger.undecided[key] == nil, until > now else { return }
    if ledger.undecided.count >= SeriesLedger.maximumUndecided, let first = ledger.undecided.min(by: { $0.value < $1.value }) { ledger.undecided[first.key] = nil }
    ledger.undecided[key] = until
  }

  /// Episodes that waited long enough for a better quality, with the best release that came. Also gives back episodes
  /// whose transfer was never added.
  public mutating func expire() -> [FeedDownload] {
    for (rule, episodes) in ledger.taken {
      for (key, episode) in episodes where !episode.isConfirmed && now.timeIntervalSince(episode.date) > Self.claimLifetime { ledger.taken[rule]?[key] = nil }
    }
    var downloads: [FeedDownload] = []
    let enabled = Set(rules.filter(\.isEnabled).map(\.id.uuidString))
    for (rule, entries) in ledger.waiting {
      guard enabled.contains(rule), let id = UUID(uuidString: rule) else { continue }
      for (key, entry) in entries where entry.until <= now {
        ledger.waiting[rule]?[key] = nil
        // Another release may have taken it meanwhile.
        if entry.keys.contains(where: { ledger.taken[rule]?[$0] != nil }) { continue }
        claim(entry.keys, releaseName(entry.best.title), entry.best, rule: rule, isCorrection: false)
        ledger.undecided[SeriesLedger.key(entry.best)] = nil
        downloads.append(FeedDownload(candidate: entry.best, rule: id, keys: entry.keys, episode: entry.episode, isCorrection: false))
      }
    }
    return downloads
  }

  /// When something waiting for a better quality is due next.
  public var nextDeadline: Date? { ledger.waiting.values.flatMap(\.values).map(\.until).min() }

  /// The person downloaded this item: the series rules it fits count its episode as taken, so they don't take another
  /// release of it.
  public mutating func noteTaken(_ candidate: FeedCandidate) {
    for rule in rules where rule.isEnabled && rule.reads(candidate.feed) {
      guard let series = rule.series, evaluate(rule, candidate, explain: false).fits else { continue }
      let release = releaseName(candidate.title)
      guard let episode = release.episode, series.title.isEmpty || release.belongs(to: series.title) else { continue }
      let show = series.title.isEmpty ? release.showKey : ReleaseName.key(series.title)
      let keys = episode.keys.map { "\(show)|\($0)" }
      ledger.confirm(keys, rule: rule.id, title: candidate.title)
      if let first = keys.first { ledger.waiting[rule.id.uuidString]?[first] = nil }
    }
  }

  /// What a rule, saved or not, would do with each of these items, and why: before it's switched on. A rule that comes
  /// earlier and takes an item says so. Items of feeds the rule doesn't read are left out.
  public mutating func preview(_ rule: FeedRule, _ candidates: [FeedCandidate]) -> [FeedVerdict] {
    let tried = rule.tidied
    let index = rules.firstIndex { $0.id == tried.id }
    let earlier = (index.map { Array(rules[..<$0]) } ?? rules).filter { $0.isEnabled && $0.id != tried.id }
    var verdicts: [(position: Int, verdict: FeedVerdict)] = []
    for (position, candidate) in candidates.enumerated().sorted(by: { $0.element.date < $1.element.date }) where tried.reads(candidate.feed) {
      let release = releaseName(candidate.title)
      var verdict = FeedVerdict(feed: candidate.feed, item: candidate.item, decision: .noMatch)
      verdict.episode = release.episode?.title
      verdict.quality = release.qualitySummary.isEmpty ? nil : release.qualitySummary
      let checked = evaluate(tried, candidate, explain: true)
      verdict.reasons = checked.reasons
      if candidate.isDownloaded {
        verdict.decision = .downloaded
        verdict.reasons.append(FeedReason(kind: .decision, fits: true, text: String(localized: "It was downloaded already.")))
        if checked.fits, let series = tried.series { _ = seriesStep(tried, series, candidate, explain: false) }
      } else if let other = earlier.first(where: { $0.reads(candidate.feed) && takes($0, candidate) }) {
        verdict.decision = .otherRule
        verdict.otherRule = other.id
        verdict.reasons.append(FeedReason(kind: .otherRule, fits: false, text: String(localized: "The rule \(Self.quote(other.name)) comes first and takes it.")))
      } else if !checked.fits {
        verdict.decision = .noMatch
      } else if let series = tried.series {
        let step = seriesStep(tried, series, candidate, explain: true)
        verdict.reasons += step.reasons
        switch step.outcome {
        case .download(let chosen, _, _, _):
          verdict.decision = .download
          let text = chosen == candidate ? String(localized: "It would be downloaded.") : String(localized: "The best release of this episode would be downloaded instead.")
          verdict.reasons.append(FeedReason(kind: .decision, fits: true, text: text))
        case .wait(let until):
          verdict.decision = .wait
          verdict.waitsUntil = until
        case .skip: verdict.decision = .skip
        case .otherSeries: verdict.decision = .noMatch
        }
      } else {
        verdict.decision = .download
        verdict.reasons.append(FeedReason(kind: .decision, fits: true, text: String(localized: "It would be downloaded.")))
      }
      verdicts.append((position, verdict))
    }
    return verdicts.sorted { $0.position < $1.position }.map(\.verdict)
  }

  /// Whether a rule takes an item when it comes first: its conditions fit, and it's of its series.
  private mutating func takes(_ rule: FeedRule, _ candidate: FeedCandidate) -> Bool {
    guard evaluate(rule, candidate, explain: false).fits else { return false }
    guard let series = rule.series, !series.title.isEmpty else { return true }
    return releaseName(candidate.title).belongs(to: series.title)
  }

  private static func identity(_ candidate: FeedCandidate) -> String {
    candidate.infoHash ?? candidate.torrentURL ?? candidate.magnetURI ?? "\(candidate.feed)/\(candidate.item)"
  }

  // MARK: Conditions

  /// Whether all of a rule's conditions fit. With `explain`, every condition is looked at and says why; without, it stops
  /// at the first that doesn't fit.
  mutating func evaluate(_ rule: FeedRule, _ candidate: FeedCandidate, explain: Bool) -> (fits: Bool, reasons: [FeedReason]) {
    var fits = true
    var reasons: [FeedReason] = []
    for condition in rule.conditions {
      let result = check(condition, candidate, rule: rule.id, explain: explain)
      if let reason = result.reason { reasons.append(reason) }
      if !result.fits {
        fits = false
        if !explain { break }
      }
    }
    return (fits, reasons)
  }

  /// How a rule's conditions fit an item: now, perhaps later, or never.
  enum Fit { case fits, later, never }

  /// Whether a rule's conditions fit an item, and when they don't, whether only what its feed can still change is in the
  /// way. Unlike `evaluate`, it goes on past such a condition, to see whether another keeps the item out for good.
  mutating func judge(_ rule: FeedRule, _ candidate: FeedCandidate) -> Fit {
    var fit = Fit.fits
    for condition in rule.conditions {
      if check(condition, candidate, rule: rule.id, explain: false).fits { continue }
      guard Self.mayChange(condition, for: candidate) else { return .never }
      fit = .later
    }
    return fit
  }

  /// Conditions an item can come to fit while its feed lists it: its seeds change with every look, and a size the feed
  /// didn't give may come later. Words, patterns, categories and age stay as they are, or only get further away.
  static func mayChange(_ condition: FeedCondition, for candidate: FeedCandidate) -> Bool {
    switch condition {
    case .seeds: true
    case .size: candidate.size == nil
    default: false
    }
  }

  private mutating func check(_ condition: FeedCondition, _ candidate: FeedCandidate, rule: UUID, explain: Bool) -> (fits: Bool, reason: FeedReason?) {
    func reason(_ kind: FeedReason.Kind, _ fits: Bool, _ text: @autoclosure () -> String) -> (Bool, FeedReason?) {
      (fits, explain ? FeedReason(kind: kind, fits: fits, text: text()) : nil)
    }
    switch condition {
    case .containsAll(let text):
      let title = words(of: candidate.title), wanted = FeedWords.parse(text)
      let missing = wanted.filter { !title.contains($0) }
      return missing.isEmpty
        ? reason(.words, true, String(localized: "It contains \(Self.list(wanted)).")) : reason(.words, false, String(localized: "It doesn’t contain \(Self.list(missing))."))
    case .containsAny(let text):
      let title = words(of: candidate.title), wanted = FeedWords.parse(text)
      let found = wanted.filter { title.contains($0) }
      if wanted.isEmpty { return (true, nil) }
      return found.isEmpty
        ? reason(.words, false, String(localized: "It contains none of \(Self.list(wanted)).")) : reason(.words, true, String(localized: "It contains \(Self.list(found))."))
    case .containsNone(let text):
      let title = words(of: candidate.title), unwanted = FeedWords.parse(text)
      let found = unwanted.filter { title.contains($0) }
      if unwanted.isEmpty { return (true, nil) }
      return found.isEmpty
        ? reason(.words, true, String(localized: "It contains none of \(Self.list(unwanted))."))
        : reason(.words, false, String(localized: "It contains \(Self.list(found)), which the rule leaves out."))
    case .matches(let source), .doesNotMatch(let source):
      var isNegated = false
      if case .doesNotMatch = condition { isNegated = true }
      let shown = Self.quote(String(source.prefix(60)))
      switch match(source, candidate.title) {
      case .failure(let problem):
        problems[rule] = problem.localizedDescription
        return reason(.pattern, false, problem.localizedDescription)
      case .success(.stopped):
        let message = String(localized: "The pattern \(shown) took too long, so it was stopped.")
        problems[rule] = message
        return reason(.pattern, false, message)
      case .success(let outcome):
        let isMatch = outcome == .match
        if isNegated {
          return isMatch
            ? reason(.pattern, false, String(localized: "It matches the pattern \(shown), which the rule leaves out."))
            : reason(.pattern, true, String(localized: "It doesn’t match the pattern \(shown)."))
        }
        return isMatch
          ? reason(.pattern, true, String(localized: "It matches the pattern \(shown).")) : reason(.pattern, false, String(localized: "It doesn’t match the pattern \(shown)."))
      }
    case .size(let least, let most):
      if least == nil, most == nil { return (true, nil) }
      guard let size = candidate.size else { return reason(.size, false, String(localized: "The feed doesn’t say how large it is.")) }
      if let least, size < least {
        return reason(.size, false, String(localized: "At \(Self.bytes(size)), it’s smaller than \(Self.bytes(least))."))
      }
      if let most, size > most {
        return reason(.size, false, String(localized: "At \(Self.bytes(size)), it’s larger than \(Self.bytes(most))."))
      }
      return reason(.size, true, String(localized: "Its size, \(Self.bytes(size)), is within the limits."))
    case .age(let most):
      let age = max(0, now.timeIntervalSince(candidate.date))
      return age <= most
        ? reason(.age, true, String(localized: "It was published \(Self.duration(age)) ago."))
        : reason(.age, false, String(localized: "It was published \(Self.duration(age)) ago, more than \(Self.duration(most))."))
    case .category(let text):
      let wanted = text.split(separator: ",").map { FeedWords.normalize(String($0)) }.filter { !$0.isEmpty }
      if wanted.isEmpty { return (true, nil) }
      guard !candidate.categories.isEmpty else { return reason(.category, false, String(localized: "The feed gives it no category.")) }
      if let found = candidate.categories.first(where: { given in wanted.contains { FeedWords.normalize(given).contains($0) } }) {
        return reason(.category, true, String(localized: "It’s in the category \(Self.quote(found))."))
      }
      return reason(.category, false, String(localized: "It’s in none of the categories \(Self.list(wanted))."))
    case .seeds(let least):
      guard let seeds = candidate.seeds else { return reason(.seeds, false, String(localized: "The feed doesn’t say how many seeds it has.")) }
      return seeds >= least
        ? reason(.seeds, true, String(localized: "Seeds: \(seeds).")) : reason(.seeds, false, String(localized: "Seeds: \(seeds), fewer than \(least)."))
    }
  }

  /// Runs a pattern within what's left of its budget for this pass.
  private mutating func match(_ source: String, _ title: String) -> Result<TitlePattern.Outcome, TitlePattern.Problem> {
    let compiled: Result<TitlePattern, TitlePattern.Problem>
    if let known = patterns[source] {
      compiled = known
    } else {
      do throws(TitlePattern.Problem) {
        compiled = .success(try TitlePattern(source))
      } catch {
        compiled = .failure(error)
      }
      patterns[source] = compiled
    }
    switch compiled {
    case .failure(let problem): return .failure(problem)
    case .success(let pattern):
      let left = budgets[source] ?? patternBudget
      var budget = min(titleBudget, left)
      let given = budget
      let subject: PatternSubject
      if let known = subjects[title] {
        subject = known
      } else {
        subject = PatternSubject(title)
        if subjects.count < 4_096 { subjects[title] = subject }
      }
      let outcome = pattern.evaluate(subject, budget: &budget, deadline: deadline)
      budgets[source] = max(0, left - (given - budget))
      return .success(outcome)
    }
  }

  private mutating func words(of title: String) -> String {
    if let known = normalized[title] { return known }
    let result = FeedWords.normalize(title)
    if normalized.count < 4_096 { normalized[title] = result }
    return result
  }

  mutating func releaseName(_ title: String) -> ReleaseName {
    if let known = releases[title] { return known }
    let release = ReleaseName(title)
    if releases.count < 4_096 { releases[title] = release }
    return release
  }

  // MARK: Series

  enum SeriesOutcome {
    case download(FeedCandidate, keys: [String], episode: String, isCorrection: Bool)
    case wait(Date)
    case skip
    /// The rule follows another series, so the next rule may take it.
    case otherSeries
  }

  mutating func seriesStep(_ rule: FeedRule, _ series: SeriesOptions, _ candidate: FeedCandidate, explain: Bool) -> (outcome: SeriesOutcome, reasons: [FeedReason]) {
    var reasons: [FeedReason] = []
    func note(_ kind: FeedReason.Kind, _ fits: Bool, _ text: @autoclosure () -> String) {
      if explain { reasons.append(FeedReason(kind: kind, fits: fits, text: text())) }
    }
    let release = releaseName(candidate.title)
    if !series.title.isEmpty, !release.belongs(to: series.title) {
      note(.series, false, String(localized: "It belongs to another series, \(Self.quote(release.show))."))
      return (.otherSeries, reasons)
    }
    guard let episode = release.episode else {
      note(.episode, false, String(localized: "No episode was found in its title."))
      return (.skip, reasons)
    }
    let quality = release.qualitySummary
    note(.episode, true, quality.isEmpty ? String(localized: "It’s \(episode.title).") : String(localized: "It’s \(episode.title), in \(quality)."))
    if episode.isWholeSeason, !series.takesSeasonPacks {
      note(.series, false, String(localized: "It’s a whole season, which the rule doesn’t take."))
      return (.skip, reasons)
    }
    if let start = series.start, episode.isBefore(start) {
      note(.series, false, String(localized: "It comes before \(start.title), where the rule begins."))
      return (.skip, reasons)
    }
    if series.quality?.avoidsPoorCopies ?? true, release.source?.isPoor == true {
      note(.quality, false, String(localized: "It was filmed in a cinema or is meant for critics, which the rule leaves out."))
      return (.skip, reasons)
    }
    let show = series.title.isEmpty ? release.showKey : ReleaseName.key(series.title)
    let keys = episode.keys.map { "\(show)|\($0)" }
    let ruleKey = rule.id.uuidString
    let overlapping = taken(keys, episode: episode, show: show, rule: ruleKey)
    if !overlapping.isEmpty {
      let isCorrection =
        series.takesCorrections && release.version > 0
        && overlapping.allSatisfy { release.version > $0.version && ($0.resolution == nil || release.resolution == nil || $0.resolution == release.resolution) }
      guard isCorrection else {
        note(.duplicate, false, String(localized: "The rule took \(episode.title) already."))
        return (.skip, reasons)
      }
      claim(keys, release, candidate, rule: ruleKey, isCorrection: true)
      note(.series, true, String(localized: "It corrects \(episode.title), which the rule took before."))
      return (.download(candidate, keys: keys, episode: episode.title, isCorrection: true), reasons)
    }
    guard let preference = series.quality, !preference.isEmpty else {
      claim(keys, release, candidate, rule: ruleKey, isCorrection: false)
      return (.download(candidate, keys: keys, episode: episode.title, isCorrection: false), reasons)
    }
    let score = preference.score(release)
    let waitKey = keys[0]
    let wanted = Self.title(of: preference)
    if preference.isMet(by: release) || series.wait <= 0 {
      ledger.waiting[ruleKey]?[waitKey] = nil
      claim(keys, release, candidate, rule: ruleKey, isCorrection: false)
      note(.quality, preference.isMet(by: release), preference.isMet(by: release) ? String(localized: "It’s in the preferred quality, \(wanted).") : String(localized: "It isn’t in the preferred quality, \(wanted), and the rule doesn’t wait for it."))
      return (.download(candidate, keys: keys, episode: episode.title, isCorrection: false), reasons)
    }
    if var entry = ledger.waiting[ruleKey]?[waitKey] {
      if score > entry.score {
        entry.best = candidate
        entry.score = score
      }
      if now >= entry.until {
        ledger.waiting[ruleKey]?[waitKey] = nil
        claim(entry.keys, releaseName(entry.best.title), entry.best, rule: ruleKey, isCorrection: false)
        note(.waiting, true, String(localized: "Nothing in \(wanted) came while it waited, so it takes the best that did."))
        return (.download(entry.best, keys: entry.keys, episode: entry.episode, isCorrection: false), reasons)
      }
      ledger.waiting[ruleKey, default: [:]][waitKey] = entry
      let left = Self.duration(entry.until.timeIntervalSince(now))
      note(.waiting, true, String(localized: "It waits \(left) more for \(wanted)."))
      return (.wait(entry.until), reasons)
    }
    let entry = WaitingEpisode(since: now, until: now.addingTimeInterval(series.wait), episode: episode.title, show: release.show, best: candidate, score: score, keys: keys)
    var waiting = ledger.waiting[ruleKey] ?? [:]
    // A hostile feed can't make the list grow without end: the one that's due first goes.
    if waiting.count >= SeriesLedger.maximumWaiting, let first = waiting.min(by: { $0.value.until < $1.value.until }) { waiting[first.key] = nil }
    waiting[waitKey] = entry
    ledger.waiting[ruleKey] = waiting
    note(.waiting, true, String(localized: "It waits up to \(Self.duration(series.wait)) for \(wanted)."))
    return (.wait(entry.until), reasons)
  }

  /// What the rule took of these episodes: the same ones, a whole season that has them, or episodes of a season this is.
  private func taken(_ keys: [String], episode: EpisodeNumber, show: String, rule: String) -> [TakenEpisode] {
    guard let taken = ledger.taken[rule], !taken.isEmpty else { return [] }
    var found = keys.compactMap { taken[$0] }
    switch episode {
    case .seasons:
      let prefixes = episode.wholeSeasons.map { "\(show)|S\($0)E" }
      found += taken.filter { key, _ in prefixes.contains { key.hasPrefix($0) } }.map(\.value)
    case .episodes(let season, _, _):
      if let pack = taken["\(show)|S\(season ?? 1)"] { found.append(pack) }
    default: break
    }
    return found
  }

  private mutating func claim(_ keys: [String], _ release: ReleaseName, _ candidate: FeedCandidate, rule: String, isCorrection: Bool) {
    var taken = ledger.taken[rule] ?? [:]
    for key in keys {
      // A correction that isn't added after all mustn't make the episode count as missing.
      let wasConfirmed = isCorrection && taken[key]?.isConfirmed == true
      taken[key] = TakenEpisode(date: now, title: String(candidate.title.prefix(512)), resolution: release.resolution, version: release.version, isConfirmed: wasConfirmed)
    }
    if taken.count > SeriesLedger.maximumEpisodes {
      for key in taken.sorted(by: { $0.value.date < $1.value.date }).prefix(taken.count - SeriesLedger.maximumEpisodes).map(\.key) { taken[key] = nil }
    }
    ledger.taken[rule] = taken
  }

  // MARK: Words

  static func title(of preference: QualityPreference) -> String {
    var parts: [String] = []
    if let resolution = preference.resolution { parts.append("\(resolution)p") }
    if let source = preference.source { parts.append(source.title) }
    if let codec = preference.codec { parts.append(codec.title) }
    return parts.joined(separator: " ")
  }

  static func quote(_ text: String) -> String { String(localized: "“\(text)”") }

  static func list(_ words: [String]) -> String { words.prefix(12).map(quote).joined(separator: ", ") }

  static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

  /// "20 min", "5 h", "3 d", without plurals.
  static func duration(_ seconds: TimeInterval) -> String {
    let minutes = max(Int((seconds / 60).rounded()), 1)
    if minutes < 60 { return String(localized: "\(minutes) min") }
    let hours = Int((seconds / 3_600).rounded())
    if hours < 48 { return String(localized: "\(hours) h") }
    let days = Int((seconds / 86_400).rounded())
    return String(localized: "\(days) d")
  }
}

/// Words as rules compare them: without capital letters, accents, wide forms, and the dots and underscores that titles
/// have in place of spaces.
public enum FeedWords {
  public static func normalize(_ text: String) -> String {
    let folded = text.prefix(2_048).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    var result = ""
    var isSpace = false
    for character in folded {
      if character == "." || character == "_" || character.isWhitespace {
        isSpace = !result.isEmpty
        continue
      }
      if isSpace {
        result.append(" ")
        isSpace = false
      }
      result.append(character)
    }
    return result
  }

  /// The words of a condition: separated by spaces or commas, and "a phrase" in quotes as one.
  public static func parse(_ text: String) -> [String] {
    var words: [String] = []
    var current = ""
    var isQuoted = false
    func flush() {
      if !current.isEmpty { words.append(current) }
      current = ""
    }
    for character in text.prefix(FeedCondition.maximumTextLength) {
      if "\"“”„«»".contains(character) {
        flush()
        isQuoted.toggle()
      } else if !isQuoted, character == "," || character == ";" || character.isWhitespace {
        flush()
      } else {
        current.append(character)
      }
    }
    flush()
    return Array(words.map(normalize).filter { !$0.isEmpty }.prefix(100))
  }
}
