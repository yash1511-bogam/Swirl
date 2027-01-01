import Foundation

/// A rule that downloads the new items of feeds it fits. Rules are kept apart from feeds: one can read several feeds, or
/// all of them. They're tried in their order, and the first one whose conditions fit an item decides what happens with it.
///
/// Saved as JSON (`FeedRuleFile` for files people move), read leniently: what a later version adds is left out, and a rule
/// with a condition this version doesn't know is switched off rather than letting through too much.
public struct FeedRule: Sendable, Codable, Hashable, Identifiable {
  public var id: UUID
  public var name: String
  public var isEnabled: Bool
  /// The feeds it reads, by their IDs. Empty reads every feed.
  public var feeds: [UUID]
  /// All of them have to fit.
  public var conditions: [FeedCondition]
  /// Set when it follows a series, so that each episode comes once.
  public var series: SeriesOptions?
  public var action: FeedAction
  /// The feed whose word filter of an earlier version it was made from.
  public var origin: UUID?
  public var created: Date?

  public static let maximumConditions = 32
  public static let maximumRules = 500
  public static let maximumNameLength = 200

  public init(
    id: UUID = UUID(), name: String, isEnabled: Bool = true, feeds: [UUID] = [], conditions: [FeedCondition] = [], series: SeriesOptions? = nil,
    action: FeedAction = FeedAction(), origin: UUID? = nil, created: Date? = nil
  ) {
    self.id = id
    self.name = name
    self.isEnabled = isEnabled
    self.feeds = feeds
    self.conditions = conditions
    self.series = series
    self.action = action
    self.origin = origin
    self.created = created
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
    name = String((try c.decodeIfPresent(String.self, forKey: .name) ?? "").prefix(Self.maximumNameLength))
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    feeds = Array(((try? c.decodeIfPresent([FeedLenient<UUID>].self, forKey: .feeds)) ?? []).compactMap(\.value).prefix(1_000))
    let all = (try? c.decodeIfPresent([FeedLenient<FeedCondition>].self, forKey: .conditions)) ?? []
    conditions = Array(all.compactMap(\.value).prefix(Self.maximumConditions))
    // A condition that can't be judged here would let through what it's meant to keep out.
    if all.contains(where: { $0.value == nil }) { isEnabled = false }
    series = try? c.decodeIfPresent(SeriesOptions.self, forKey: .series)
    action = (try? c.decodeIfPresent(FeedAction.self, forKey: .action)) ?? FeedAction()
    origin = try? c.decodeIfPresent(UUID.self, forKey: .origin)
    created = try? c.decodeIfPresent(Date.self, forKey: .created)
  }

  private enum CodingKeys: String, CodingKey { case id, name, isEnabled, feeds, conditions, series, action, origin, created }

  public func reads(_ feed: UUID) -> Bool { feeds.isEmpty || feeds.contains(feed) }

  /// A name for a rule that has none, from what it follows or looks for.
  public var suggestedName: String {
    if let title = series?.title, !title.isEmpty { return String(title.prefix(80)) }
    for condition in conditions {
      switch condition {
      case .containsAll(let text), .containsAny(let text): if !text.isEmpty { return String(text.prefix(80)) }
      default: continue
      }
    }
    return String(localized: "New Rule")
  }

  /// What's wrong with it, such as a pattern that can't be used, in words for people.
  public var problems: [String] {
    conditions.compactMap { condition in
      switch condition {
      case .matches(let pattern), .doesNotMatch(let pattern):
        do {
          _ = try TitlePattern(pattern)
          return nil
        } catch {
          return error.localizedDescription
        }
      default: return nil
      }
    }
  }

  /// Without what a hostile file could use to slow every look at a feed.
  public var tidied: FeedRule {
    var rule = self
    rule.name = String(FeedText.line(name, limit: Self.maximumNameLength))
    rule.conditions = Array(conditions.prefix(Self.maximumConditions)).map(\.tidied)
    var seen = Set<UUID>()
    rule.feeds = Array(feeds.filter { seen.insert($0).inserted }.prefix(1_000))
    rule.action.labels = Array(action.labels.map { FeedText.line($0, limit: 100) }.filter { !$0.isEmpty }.prefix(20))
    if let series {
      var tidied = series
      tidied.title = FeedText.line(series.title, limit: 256)
      tidied.wait = min(max(series.wait, 0), 7 * 86_400)
      rule.series = tidied
    }
    return rule
  }
}

/// Why a rule can't be saved.
public enum FeedRuleProblem: Error, Sendable, Hashable, LocalizedError {
  /// What's wrong with one of its patterns.
  case pattern(String)
  case tooMany

  public var errorDescription: String? {
    switch self {
    case .pattern(let problem): problem
    case .tooMany: String(localized: "Swirl can keep up to 500 feed rules.")
    }
  }
}

/// One thing a rule asks about an item. Words are compared without capital letters, accents, and the dots and underscores
/// that titles often have in place of spaces. Several words are separated by spaces or commas; "quotes" keep a phrase together.
public enum FeedCondition: Sendable, Hashable, Codable {
  /// All of these words are in the title. Word filters of earlier versions become this.
  case containsAll(String)
  /// At least one of them is.
  case containsAny(String)
  /// None of them is.
  case containsNone(String)
  /// The title matches this regular expression (`TitlePattern`).
  case matches(String)
  case doesNotMatch(String)
  /// Its size in bytes is within these limits. An item whose size the feed doesn't give doesn't fit.
  case size(atLeast: Int64?, atMost: Int64?)
  /// It was published at most this many seconds ago, or first seen then if the feed doesn't say.
  case age(atMost: TimeInterval)
  /// One of the categories the feed gives it contains one of these names, separated by commas.
  case category(String)
  /// The feed says it has at least this many seeds.
  case seeds(atLeast: Int)

  public static let maximumTextLength = 1_000

  var tidied: FeedCondition {
    func cut(_ text: String) -> String { String(text.prefix(Self.maximumTextLength)) }
    switch self {
    case .containsAll(let text): return .containsAll(cut(text))
    case .containsAny(let text): return .containsAny(cut(text))
    case .containsNone(let text): return .containsNone(cut(text))
    case .matches(let text): return .matches(cut(text))
    case .doesNotMatch(let text): return .doesNotMatch(cut(text))
    case .category(let text): return .category(cut(text))
    case .size(let least, let most): return .size(atLeast: least.map { max($0, 0) }, atMost: most.map { max($0, 0) })
    case .age(let most): return .age(atMost: min(max(most, 0), 10 * 365 * 86_400))
    case .seeds(let least): return .seeds(atLeast: min(max(least, 0), 1_000_000))
    }
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    func text() throws -> String { String(try c.decode(String.self, forKey: .text).prefix(Self.maximumTextLength)) }
    switch try c.decode(String.self, forKey: .type) {
    case "containsAll": self = .containsAll(try text())
    case "containsAny": self = .containsAny(try text())
    case "containsNone": self = .containsNone(try text())
    case "matches": self = .matches(try text())
    case "doesNotMatch": self = .doesNotMatch(try text())
    case "category": self = .category(try text())
    case "size": self = .size(atLeast: try c.decodeIfPresent(Int64.self, forKey: .atLeast), atMost: try c.decodeIfPresent(Int64.self, forKey: .atMost))
    case "age": self = .age(atMost: try c.decode(TimeInterval.self, forKey: .atMost))
    case "seeds": self = .seeds(atLeast: try c.decode(Int.self, forKey: .atLeast))
    case let other: throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown condition \(other)")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .containsAll(let text): try c.encode("containsAll", forKey: .type); try c.encode(text, forKey: .text)
    case .containsAny(let text): try c.encode("containsAny", forKey: .type); try c.encode(text, forKey: .text)
    case .containsNone(let text): try c.encode("containsNone", forKey: .type); try c.encode(text, forKey: .text)
    case .matches(let text): try c.encode("matches", forKey: .type); try c.encode(text, forKey: .text)
    case .doesNotMatch(let text): try c.encode("doesNotMatch", forKey: .type); try c.encode(text, forKey: .text)
    case .category(let text): try c.encode("category", forKey: .type); try c.encode(text, forKey: .text)
    case .size(let least, let most):
      try c.encode("size", forKey: .type)
      try c.encodeIfPresent(least, forKey: .atLeast)
      try c.encodeIfPresent(most, forKey: .atMost)
    case .age(let most):
      try c.encode("age", forKey: .type)
      // Whole seconds, which every reader takes as a number of either kind.
      try c.encode(Int64(min(max(most, 0), 1e15).rounded()), forKey: .atMost)
    case .seeds(let least):
      try c.encode("seeds", forKey: .type)
      try c.encode(least, forKey: .atLeast)
    }
  }

  private enum CodingKeys: String, CodingKey { case type, text, atLeast, atMost }
}

/// How a rule follows a series.
public struct SeriesOptions: Sendable, Codable, Hashable {
  /// The series' name. Empty follows whichever series the conditions let through, each by the name its titles give.
  public var title = ""
  /// The first episode it takes. Nil takes them all.
  public var start: SeriesStart?
  /// The quality it prefers. Nil takes the first release of each episode.
  public var quality: QualityPreference?
  /// How long it waits for the preferred quality after the first release of an episode, in seconds. Then it takes the best
  /// that came.
  public var wait: TimeInterval = 0
  /// Takes a PROPER or REPACK of an episode it has, in the same resolution.
  public var takesCorrections = true
  /// Takes a whole season, when no episode of it was taken yet.
  public var takesSeasonPacks = false

  public init(title: String = "", start: SeriesStart? = nil, quality: QualityPreference? = nil, wait: TimeInterval = 0, takesCorrections: Bool = true, takesSeasonPacks: Bool = false) {
    self.title = title
    self.start = start
    self.quality = quality
    self.wait = wait
    self.takesCorrections = takesCorrections
    self.takesSeasonPacks = takesSeasonPacks
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
    start = try? c.decodeIfPresent(SeriesStart.self, forKey: .start)
    quality = try? c.decodeIfPresent(QualityPreference.self, forKey: .quality)
    wait = (try? c.decodeIfPresent(TimeInterval.self, forKey: .wait)) ?? 0
    takesCorrections = (try? c.decodeIfPresent(Bool.self, forKey: .takesCorrections)) ?? true
    takesSeasonPacks = (try? c.decodeIfPresent(Bool.self, forKey: .takesSeasonPacks)) ?? false
  }

  private enum CodingKeys: String, CodingKey { case title, start, quality, wait, takesCorrections, takesSeasonPacks }
}

/// Where a series begins for a rule: {"season":3,"episode":1} or {"date":"2024-03-01"}.
public enum SeriesStart: Sendable, Hashable, Codable {
  case episode(season: Int, episode: Int)
  case date(year: Int, month: Int, day: Int)

  /// "S03E01", "3x01", "2024-03-01", or nil.
  public init?(_ text: String) {
    let release = ReleaseName(text)
    switch release.episode {
    case .episodes(let season, let first, _)?: self = .episode(season: season ?? 1, episode: first)
    case .seasons(let first, _)?: self = .episode(season: first, episode: 1)
    case .date(let year, let month, let day)?: self = .date(year: year, month: month, day: day)
    default: return nil
    }
  }

  public var title: String {
    switch self {
    case .episode(let season, let episode): EpisodeNumber.episodes(season: season, first: episode, last: episode).title
    case .date(let year, let month, let day): EpisodeNumber.date(year: year, month: month, day: day).title
    }
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let text = try c.decodeIfPresent(String.self, forKey: .date) {
      let parts = text.split(separator: "-").compactMap { Int($0) }
      guard parts.count == 3 else { throw DecodingError.dataCorruptedError(forKey: .date, in: c, debugDescription: "Not a date") }
      self = .date(year: parts[0], month: parts[1], day: parts[2])
    } else {
      self = .episode(season: max(0, try c.decode(Int.self, forKey: .season)), episode: max(0, try c.decode(Int.self, forKey: .episode)))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .episode(let season, let episode):
      try c.encode(season, forKey: .season)
      try c.encode(episode, forKey: .episode)
    case .date(let year, let month, let day): try c.encode(EpisodeNumber.date(year: year, month: month, day: day).summary, forKey: .date)
    }
  }

  private enum CodingKeys: String, CodingKey { case season, episode, date }
}

/// The quality a series rule waits for.
public struct QualityPreference: Sendable, Codable, Hashable {
  /// 2160, 1080, 720…
  public var resolution: Int?
  public var source: ReleaseSource?
  public var codec: ReleaseCodec?
  /// Never takes a copy filmed in a cinema or meant for critics, even after waiting.
  public var avoidsPoorCopies = true

  public init(resolution: Int? = nil, source: ReleaseSource? = nil, codec: ReleaseCodec? = nil, avoidsPoorCopies: Bool = true) {
    self.resolution = resolution
    self.source = source
    self.codec = codec
    self.avoidsPoorCopies = avoidsPoorCopies
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    resolution = try? c.decodeIfPresent(Int.self, forKey: .resolution)
    source = try? c.decodeIfPresent(ReleaseSource.self, forKey: .source)
    codec = try? c.decodeIfPresent(ReleaseCodec.self, forKey: .codec)
    avoidsPoorCopies = (try? c.decodeIfPresent(Bool.self, forKey: .avoidsPoorCopies)) ?? true
  }

  private enum CodingKeys: String, CodingKey { case resolution, source, codec, avoidsPoorCopies }

  public var isEmpty: Bool { resolution == nil && source == nil && codec == nil }

  /// Whether a release is just what's wanted.
  public func isMet(by release: ReleaseName) -> Bool {
    (resolution == nil || release.resolution == resolution) && (source == nil || release.source == source) && (codec == nil || release.codec == codec)
  }

  static let ladder = [360, 480, 540, 576, 720, 1080, 1440, 2160, 4320]

  /// Higher is closer to what's wanted. A resolution that's off weighs more than another source or codec, and of two that
  /// are as far away, the smaller one is closer, because it's less to download.
  public func score(_ release: ReleaseName) -> Int {
    var score = 1_000
    if let resolution {
      if let found = release.resolution {
        let wanted = Self.ladder.firstIndex(of: resolution) ?? Self.ladder.firstIndex { $0 >= resolution } ?? Self.ladder.count - 1
        let given = Self.ladder.firstIndex(of: found) ?? Self.ladder.firstIndex { $0 >= found } ?? Self.ladder.count - 1
        score -= abs(wanted - given) * 100 + (given > wanted ? 10 : 0)
      } else {
        score -= 250
      }
    }
    if let source, release.source != source { score -= release.source == nil ? 40 : 30 }
    if let codec, release.codec != codec { score -= release.codec == nil ? 25 : 20 }
    if release.source?.isPoor == true { score -= 500 }
    return score + min(release.version, 3)
  }
}

/// What happens with what a rule downloads.
public struct FeedAction: Sendable, Codable, Hashable {
  /// A category of `CategorySettings`, by its ID. Nil leaves it to the categories' own rules, which can ask which feed
  /// it came from.
  public var category: String?
  /// Where it goes. Nil is the category's place, or the usual one.
  public var place: FeedPlace?
  public var startsPaused = false
  /// Nil is the category's, or normal.
  public var priority: TransferPriority?
  /// Bytes per second for this transfer; nil is no limit of its own.
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  public var labels: [String] = []

  public init(
    category: String? = nil, place: FeedPlace? = nil, startsPaused: Bool = false, priority: TransferPriority? = nil, downloadLimit: Int? = nil,
    uploadLimit: Int? = nil, labels: [String] = []
  ) {
    self.category = category
    self.place = place
    self.startsPaused = startsPaused
    self.priority = priority
    self.downloadLimit = downloadLimit
    self.uploadLimit = uploadLimit
    self.labels = labels
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    category = try? c.decodeIfPresent(String.self, forKey: .category)
    place = try? c.decodeIfPresent(FeedPlace.self, forKey: .place)
    startsPaused = (try? c.decodeIfPresent(Bool.self, forKey: .startsPaused)) ?? false
    priority = (try? c.decodeIfPresent(Int.self, forKey: .priority)).flatMap { TransferPriority(rawValue: $0) }
    downloadLimit = (try? c.decodeIfPresent(Int.self, forKey: .downloadLimit)).flatMap { $0 > 0 ? $0 : nil }
    uploadLimit = (try? c.decodeIfPresent(Int.self, forKey: .uploadLimit)).flatMap { $0 > 0 ? $0 : nil }
    labels = (try? c.decodeIfPresent([String].self, forKey: .labels)) ?? []
  }

  private enum CodingKeys: String, CodingKey { case category, place, startsPaused, priority, downloadLimit, uploadLimit, labels }
}

/// A folder on the device, or one in a cloud connection: {"folder":"/path"} or {"cloud":{"account":"…","path":"…"}}, as the
/// bridge writes places.
public enum FeedPlace: Sendable, Hashable, Codable {
  case folder(String)
  case cloud(account: UUID, path: String)

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let path = try c.decodeIfPresent(String.self, forKey: .folder) {
      guard !path.isEmpty else { throw DecodingError.dataCorruptedError(forKey: .folder, in: c, debugDescription: "No folder") }
      self = .folder(path)
    } else {
      let cloud = try c.nestedContainer(keyedBy: CloudKeys.self, forKey: .cloud)
      self = .cloud(account: try cloud.decode(UUID.self, forKey: .account), path: try cloud.decodeIfPresent(String.self, forKey: .path) ?? "")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .folder(let path): try c.encode(path, forKey: .folder)
    case .cloud(let account, let path):
      var cloud = c.nestedContainer(keyedBy: CloudKeys.self, forKey: .cloud)
      try cloud.encode(account, forKey: .account)
      try cloud.encode(path, forKey: .path)
    }
  }

  private enum CodingKeys: String, CodingKey { case folder, cloud }
  private enum CloudKeys: String, CodingKey { case account, path }
}

/// A part of a list that can't be read is left out instead of taking the rest with it.
struct FeedLenient<Value: Decodable>: Decodable {
  var value: Value?
  init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

// MARK: Series

/// The episodes series rules took, the ones that wait for a better quality, and the items rules look at again. Kept with
/// the rules, so that an episode is never downloaded twice, also after the app was closed.
public struct SeriesLedger: Sendable, Codable, Hashable {
  public static let currentVersion = 1
  public var version = SeriesLedger.currentVersion
  /// For each rule (by its ID), the episodes it took, by "series key|S1E2".
  public var taken: [String: [String: TakenEpisode]] = [:]
  /// For each rule, what waits for a better quality, by the first key of the episode.
  public var waiting: [String: [String: WaitingEpisode]] = [:]
  /// Items that no rule took only because of what their feed can still change, such as too few seeds, by "feed/item", with
  /// when rules stop looking at them again. Until then each look at the feed judges them again while it lists them.
  public var undecided: [String: Date] = [:]

  /// For each rule, at most this many episodes are remembered; the oldest go first.
  public static let maximumEpisodes = 5_000
  public static let maximumWaiting = 500
  /// A hostile feed can't make the list grow without end: the one that's due first goes.
  public static let maximumUndecided = 2_000
  /// How long after Swirl first saw an item rules may still take it for what changed: seeds come in the first days.
  public static let undecidedLifetime: TimeInterval = 7 * 86_400

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    taken = (try? c.decodeIfPresent([String: [String: TakenEpisode]].self, forKey: .taken)) ?? [:]
    waiting = (try? c.decodeIfPresent([String: [String: WaitingEpisode]].self, forKey: .waiting)) ?? [:]
    undecided = (try? c.decodeIfPresent([String: Date].self, forKey: .undecided)) ?? [:]
  }

  private enum CodingKeys: String, CodingKey { case version, taken, waiting, undecided }

  /// Whether rules look at this item again with the next look at its feed.
  public func isUndecided(_ candidate: FeedCandidate) -> Bool { undecided[Self.key(candidate)] != nil }

  static func key(_ candidate: FeedCandidate) -> String { "\(candidate.feed.uuidString)/\(candidate.item)" }

  /// Forgets what rules that are gone took.
  public mutating func keep(only rules: Set<UUID>) {
    let kept = Set(rules.map(\.uuidString))
    taken = taken.filter { kept.contains($0.key) }
    waiting = waiting.filter { kept.contains($0.key) }
  }

  /// The transfer is there: the episode counts as taken for good, also if its claim was given up meanwhile.
  public mutating func confirm(_ keys: [String], rule: UUID, title: String) {
    let release = ReleaseName(title)
    for key in keys {
      var episode =
        taken[rule.uuidString]?[key]
        ?? TakenEpisode(date: Date(), title: String(title.prefix(512)), resolution: release.resolution, version: release.version, isConfirmed: true)
      episode.isConfirmed = true
      taken[rule.uuidString, default: [:]][key] = episode
    }
  }

  /// It couldn't be added after all, so another release may take the episode.
  public mutating func release(_ keys: [String], rule: UUID) {
    for key in keys where taken[rule.uuidString]?[key]?.isConfirmed == false { taken[rule.uuidString]?[key] = nil }
  }
}

public struct TakenEpisode: Sendable, Codable, Hashable {
  public var date: Date
  public var title: String
  public var resolution: Int?
  public var version: Int
  /// False until the transfer is in the list.
  public var isConfirmed: Bool

  public init(date: Date, title: String, resolution: Int?, version: Int, isConfirmed: Bool) {
    self.date = date
    self.title = title
    self.resolution = resolution
    self.version = version
    self.isConfirmed = isConfirmed
  }
}

public struct WaitingEpisode: Sendable, Codable, Hashable {
  public var since: Date
  public var until: Date
  /// "S01E02", for people.
  public var episode: String
  public var show: String
  /// The best release that came so far, with everything needed to download it later.
  public var best: FeedCandidate
  public var score: Int
  /// The ledger's keys the episode takes.
  public var keys: [String]
}

/// An item of a feed, as rules see it.
public struct FeedCandidate: Sendable, Codable, Hashable {
  public var feed: UUID
  /// The item's ID in its feed.
  public var item: String
  public var title: String
  public var size: Int64?
  public var seeds: Int?
  public var categories: [String] = []
  public var published: Date?
  public var firstSeen: Date
  public var infoHash: String?
  public var torrentURL: String?
  public var magnetURI: String?
  public var link: String?
  /// Downloaded already, by a rule or by hand.
  public var isDownloaded = false

  public init(
    feed: UUID, item: String, title: String, size: Int64? = nil, seeds: Int? = nil, categories: [String] = [], published: Date? = nil, firstSeen: Date,
    infoHash: String? = nil, torrentURL: String? = nil, magnetURI: String? = nil, link: String? = nil, isDownloaded: Bool = false
  ) {
    self.feed = feed
    self.item = item
    self.title = title
    self.size = size
    self.seeds = seeds
    self.categories = categories
    self.published = published
    self.firstSeen = firstSeen
    self.infoHash = infoHash
    self.torrentURL = torrentURL
    self.magnetURI = magnetURI
    self.link = link
    self.isDownloaded = isDownloaded
  }

  /// When it came out, as far as anyone can tell.
  public var date: Date { published.map { min($0, firstSeen) } ?? firstSeen }
}

// MARK: Files

/// Rules as a file that can be moved to another device: {"kind":"swirl.feed-rules","version":1,"rules":[{"rule":{…},"feeds":["https://…"]}]}.
/// Feeds are named by their addresses, because their IDs are different everywhere.
public struct FeedRuleFile: Sendable, Codable {
  public static let kind = "swirl.feed-rules"
  public static let currentVersion = 1

  public var kind = FeedRuleFile.kind
  public var version = FeedRuleFile.currentVersion
  public var rules: [Entry]

  public struct Entry: Sendable, Codable {
    public var rule: FeedRule
    /// The addresses of the feeds it reads. Empty reads every feed.
    public var feeds: [String]

    public init(rule: FeedRule, feeds: [String]) {
      self.rule = rule
      self.feeds = feeds
    }
  }

  public init(rules: [Entry]) { self.rules = rules }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    kind = try c.decode(String.self, forKey: .kind)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    rules = Array(((try? c.decode([FeedLenient<Entry>].self, forKey: .rules)) ?? []).compactMap(\.value).prefix(FeedRule.maximumRules))
  }

  private enum CodingKeys: String, CodingKey { case kind, version, rules }

  public func data() -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return (try? encoder.encode(self)) ?? Data()
  }

  /// A rule read from a file, with what the app has to look up itself.
  public struct Imported: Sendable {
    public var rule: FeedRule
    public var feeds: [String]
    /// A category by its name, from other apps.
    public var categoryName: String?
    /// A folder on the computer the rules came from, which may not be there.
    public var folder: String?
  }

  public enum Problem: Error, Sendable, LocalizedError {
    case unreadable
    public var errorDescription: String? { String(localized: "This file doesn’t have any feed rules that Swirl can read.") }
  }

  /// Reads Swirl's own files, and the rules qBittorrent exports.
  public static func read(_ data: Data) throws(Problem) -> [Imported] {
    guard data.count <= 8 << 20 else { throw .unreadable }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    if let file = try? decoder.decode(FeedRuleFile.self, from: data), file.kind == kind {
      return file.rules.map { Imported(rule: $0.rule.tidied, feeds: Array($0.feeds.prefix(1_000))) }
    }
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !object.isEmpty else { throw .unreadable }
    let rules = object.prefix(FeedRule.maximumRules).compactMap { name, value in (value as? [String: Any]).map { qBittorrent(name: name, $0) } }
    guard !rules.isEmpty else { throw .unreadable }
    return rules.sorted { $0.rule.name.localizedStandardCompare($1.rule.name) == .orderedAscending }
  }

  /// One of qBittorrent's rules: words or a regular expression to have and not to have, an episode filter, the feeds,
  /// its category and folder.
  static func qBittorrent(name: String, _ values: [String: Any]) -> Imported {
    func text(_ key: String) -> String { FeedText.line(values[key] as? String ?? "", limit: FeedCondition.maximumTextLength) }
    let isPattern = values["useRegex"] as? Bool ?? false
    var conditions: [FeedCondition] = []
    let must = text("mustContain")
    if !must.isEmpty {
      if isPattern {
        conditions.append(.matches(must))
      } else {
        conditions += wildcards(must)
      }
    }
    let mustNot = text("mustNotContain")
    if !mustNot.isEmpty {
      if isPattern {
        conditions.append(.doesNotMatch(mustNot))
      } else {
        let words = mustNot.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if words.allSatisfy({ !$0.contains("*") && !$0.contains("?") }) {
          conditions.append(.containsNone(words.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: ", ")))
        } else {
          conditions.append(.doesNotMatch(words.map(wildcardPattern).joined(separator: "|")))
        }
      }
    }
    var series: SeriesOptions?
    let episodes = text("episodeFilter")
    let isSmart = values["smartFilter"] as? Bool ?? false
    if isSmart || !episodes.isEmpty {
      var options = SeriesOptions()
      // "1x05-" begins with the fifth episode of the first season. Other forms only choose some of them, which Swirl leaves to its conditions.
      if let first = episodes.split(separator: ";").first, first.hasSuffix("-"), let start = SeriesStart(String(first.dropLast())) { options.start = start }
      series = options
    }
    let parameters = values["torrentParams"] as? [String: Any] ?? [:]
    var action = FeedAction()
    action.startsPaused = (values["addPaused"] as? Bool) ?? (parameters["stopped"] as? Bool) ?? false
    if let tags = parameters["tags"] as? [String] { action.labels = Array(tags.prefix(20)) }
    let category = (values["assignedCategory"] as? String) ?? (parameters["category"] as? String)
    let folder = (values["savePath"] as? String) ?? (parameters["save_path"] as? String)
    let feeds = (values["affectedFeeds"] as? [String] ?? []).prefix(1_000).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    let rule = FeedRule(name: FeedText.line(name, limit: FeedRule.maximumNameLength), isEnabled: values["enabled"] as? Bool ?? true, conditions: conditions, series: series, action: action)
    return Imported(rule: rule.tidied, feeds: Array(feeds), categoryName: category.flatMap { $0.isEmpty ? nil : $0 }, folder: folder.flatMap { $0.isEmpty ? nil : $0 })
  }

  /// qBittorrent's words: spaces are "and", "|" is "or", `*` and `?` stand for any characters.
  static func wildcards(_ text: String) -> [FeedCondition] {
    let alternatives = text.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let hasWildcards = text.contains("*") || text.contains("?")
    if alternatives.count == 1, !hasWildcards { return [.containsAll(alternatives[0])] }
    if !hasWildcards, alternatives.allSatisfy({ !$0.contains(" ") }) { return [.containsAny(alternatives.joined(separator: ", "))] }
    // Every alternative's words in the order they're written: as close as one pattern comes.
    let pattern = alternatives.map { alternative in alternative.split(separator: " ").map { wildcardPattern(String($0)) }.joined(separator: ".*") }
    return [.matches(pattern.count == 1 ? pattern[0] : pattern.map { "(?:\($0))" }.joined(separator: "|"))]
  }

  static func wildcardPattern(_ word: String) -> String {
    var pattern = ""
    for scalar in word.unicodeScalars {
      switch scalar {
      case "*": pattern += ".*"
      case "?": pattern += "."
      case "\\", ".", "+", "(", ")", "[", "]", "{", "}", "^", "$", "|": pattern += "\\" + String(scalar)
      default: pattern.unicodeScalars.append(scalar)
      }
    }
    return pattern
  }
}
