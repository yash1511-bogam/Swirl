import Foundation

/// Categories and the rules that sort transfers into them, as the engine gets them from the app's settings
/// (`SessionConfiguration.categories`). Saved as JSON with a version, so that later versions and backups can read it.
public struct CategorySettings: Sendable, Codable, Hashable {
  /// The version this one writes. Older ones are read as well; what a newer one adds is left out.
  public static let currentVersion = 1

  public var version = CategorySettings.currentVersion
  /// In the order people see them.
  public var categories: [TransferCategory] = []
  /// Tried from the first to the last. The first that fits chooses the category.
  public var rules: [CategoryRule] = []
  /// The category for what no rule chooses, or nil for none.
  public var fallback: String?
  /// Files that every transfer leaves out when it's added, unless its category says otherwise.
  public var skip = FileSkipRules()

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    categories = try c.decodeIfPresent([Lenient<TransferCategory>].self, forKey: .categories)?.compactMap(\.value) ?? []
    rules = try c.decodeIfPresent([Lenient<CategoryRule>].self, forKey: .rules)?.compactMap(\.value) ?? []
    fallback = try c.decodeIfPresent(String.self, forKey: .fallback)
    skip = (try? c.decodeIfPresent(FileSkipRules.self, forKey: .skip)) ?? FileSkipRules()
  }

  public func category(_ id: String?) -> TransferCategory? {
    guard let id else { return nil }
    return categories.first { $0.id == id }
  }

  /// The category with this name, ignoring capital letters, for whoever only knows its name.
  public func category(named name: String) -> TransferCategory? {
    let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return categories.first { $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
  }

  /// The skip rules that apply to a transfer in this category.
  public func skipRules(for category: String?) -> FileSkipRules { self.category(category)?.skip ?? skip }

  /// How many categories and rules there may be, so that a damaged or hostile settings file can't take all the memory.
  public static let maximumCategories = 200
  public static let maximumRules = 500

  /// Leaves out what's too much, rules for categories that are gone, and a fallback that's gone.
  public var tidied: CategorySettings {
    var result = self
    var seen = Set<String>()
    result.categories = categories.filter { seen.insert($0.id).inserted }.prefix(Self.maximumCategories).map { $0 }
    let ids = Set(result.categories.map(\.id))
    result.rules = rules.filter { ids.contains($0.category) }.prefix(Self.maximumRules).map { $0 }
    if let fallback, !ids.contains(fallback) { result.fallback = nil }
    return result
  }
}

/// A part of a list that can't be read is left out instead of taking the rest with it.
struct Lenient<Value: Decodable>: Decodable {
  var value: Value?
  init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// Everything that belongs together for one kind of transfer: where it goes, how fast, how long it's shared, and what
/// happens once it's finished. Labels stay for sorting freely; a transfer is in one category at most.
public struct TransferCategory: Sendable, Codable, Hashable, Identifiable {
  public var id: String
  public var name: String
  public var colour: CategoryColour = .plain
  /// Where finished files go. Nil keeps the usual place.
  public var place: CategoryPlace?
  /// A folder on this device for files that aren't finished yet. They move to `place`, or stay in the usual folder's
  /// place, once they are. Ignored for transfers that go to the cloud.
  public var unfinishedFolder: String?
  /// Bytes per second for each transfer in it; nil is no limit of its own.
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  /// Nil uses the general seeding goals.
  public var seeding: SeedingGoals?
  /// What happens once a transfer reached its seeding goal.
  public var whenGoalReached: GoalAction = .stop
  /// Nil is normal.
  public var priority: TransferPriority?
  /// True adds its transfers paused; otherwise the general setting decides.
  public var startsPaused: Bool?
  public var sequential: Bool?
  /// Read by the queue: see `CategoryQueueRules`.
  public var queue = CategoryQueueRules()
  /// Nil uses the general ones.
  public var skip: FileSkipRules?
  /// A pattern for the name once it's finished, such as "{name} ({year})". Nil keeps the name.
  public var naming: String?
  public var afterwards = AfterwardsActions()

  public init(id: String = UUID().uuidString, name: String) {
    self.id = id
    self.name = name
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
    colour = (try? c.decodeIfPresent(CategoryColour.self, forKey: .colour)) ?? .plain
    place = try? c.decodeIfPresent(CategoryPlace.self, forKey: .place)
    unfinishedFolder = try c.decodeIfPresent(String.self, forKey: .unfinishedFolder)
    downloadLimit = try c.decodeIfPresent(Int.self, forKey: .downloadLimit)
    uploadLimit = try c.decodeIfPresent(Int.self, forKey: .uploadLimit)
    seeding = try? c.decodeIfPresent(SeedingGoals.self, forKey: .seeding)
    whenGoalReached = (try? c.decodeIfPresent(GoalAction.self, forKey: .whenGoalReached)) ?? .stop
    priority = (try? c.decodeIfPresent(Int.self, forKey: .priority)).flatMap { TransferPriority(rawValue: $0) }
    startsPaused = try c.decodeIfPresent(Bool.self, forKey: .startsPaused)
    sequential = try c.decodeIfPresent(Bool.self, forKey: .sequential)
    queue = (try? c.decodeIfPresent(CategoryQueueRules.self, forKey: .queue)) ?? CategoryQueueRules()
    skip = try? c.decodeIfPresent(FileSkipRules.self, forKey: .skip)
    naming = try c.decodeIfPresent(String.self, forKey: .naming)
    afterwards = (try? c.decodeIfPresent(AfterwardsActions.self, forKey: .afterwards)) ?? AfterwardsActions()
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(colour, forKey: .colour)
    try c.encodeIfPresent(place, forKey: .place)
    try c.encodeIfPresent(unfinishedFolder, forKey: .unfinishedFolder)
    try c.encodeIfPresent(downloadLimit, forKey: .downloadLimit)
    try c.encodeIfPresent(uploadLimit, forKey: .uploadLimit)
    try c.encodeIfPresent(seeding, forKey: .seeding)
    try c.encode(whenGoalReached, forKey: .whenGoalReached)
    try c.encodeIfPresent(priority?.rawValue, forKey: .priority)
    try c.encodeIfPresent(startsPaused, forKey: .startsPaused)
    try c.encodeIfPresent(sequential, forKey: .sequential)
    try c.encode(queue, forKey: .queue)
    try c.encodeIfPresent(skip, forKey: .skip)
    try c.encodeIfPresent(naming, forKey: .naming)
    try c.encode(afterwards, forKey: .afterwards)
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, colour, place, unfinishedFolder, downloadLimit, uploadLimit, seeding, whenGoalReached, priority, startsPaused, sequential
    case queue, skip, naming, afterwards
  }

  /// The folder its transfers download into, if it has one of its own.
  public var downloadFolder: String? {
    if case .cloud? = place { return nil }
    return unfinishedFolder ?? place?.folder
  }
}

/// A folder on the device, or a folder in a cloud connection in the app's own words ("account/path").
public enum CategoryPlace: Sendable, Hashable, Codable {
  case folder(String)
  case cloud(String)

  public var folder: String? { if case .folder(let path) = self { path } else { nil } }
  public var cloud: String? { if case .cloud(let text) = self { text } else { nil } }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let path = try c.decodeIfPresent(String.self, forKey: .folder) {
      self = .folder(path)
    } else {
      self = .cloud(try c.decode(String.self, forKey: .cloud))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .folder(let path): try c.encode(path, forKey: .folder)
    case .cloud(let text): try c.encode(text, forKey: .cloud)
    }
  }

  private enum CodingKeys: String, CodingKey { case folder, cloud }
}

public enum CategoryColour: String, Sendable, Codable, CaseIterable {
  case plain, red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown, grey
}

/// When seeding stops. A goal that's there with neither number means sharing for as long as the transfer runs.
public struct SeedingGoals: Sendable, Codable, Hashable {
  public var ratio: Double?
  public var minutes: Int?

  public init(ratio: Double? = nil, minutes: Int? = nil) {
    self.ratio = ratio
    self.minutes = minutes
  }
}

/// What happens once a transfer reached its seeding goal.
public enum GoalAction: String, Sendable, Codable, CaseIterable {
  /// It stops, and stays in the list.
  case stop
  /// It's removed from the list, and its files stay.
  case remove
  /// It's removed, and its files go to the Trash where there is one, and are deleted otherwise.
  case removeWithFiles
}

/// How the queue treats a category's transfers. The queue reads them with `TorrentController.categoryQueueRules`
/// or `TorrentSession.queueRules(for:)`; nil members mean the general queue settings.
public struct CategoryQueueRules: Sendable, Codable, Hashable {
  /// The most of its transfers that download at the same time.
  public var maxActiveDownloads: Int?
  /// The most of its transfers that seed at the same time.
  public var maxActiveSeeds: Int?

  public init(maxActiveDownloads: Int? = nil, maxActiveSeeds: Int? = nil) {
    self.maxActiveDownloads = maxActiveDownloads
    self.maxActiveSeeds = maxActiveSeeds
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    maxActiveDownloads = try c.decodeIfPresent(Int.self, forKey: .maxActiveDownloads)
    maxActiveSeeds = try c.decodeIfPresent(Int.self, forKey: .maxActiveSeeds)
  }

  private enum CodingKeys: String, CodingKey { case maxActiveDownloads, maxActiveSeeds }
}

/// What happens once a transfer is finished, in this order: its name, its place, unpacking, a copy in the cloud, and
/// telling the person and other apps. Swirl never runs a program that a torrent brings along.
public struct AfterwardsActions: Sendable, Codable, Hashable {
  /// Unpacks the archives among its files, or nil to leave them.
  public var unpack: UnpackPlace?
  /// Copies the finished files to a folder in the cloud ("account/path").
  public var copyToCloud: String?
  /// Tells the person what was done, once all of it is.
  public var notifies = false
  /// The name of a Shortcut that runs on Apple's devices, and that's sent along with the broadcast on Android, which
  /// Tasker and other apps can receive.
  public var automation: String?

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    unpack = try? c.decodeIfPresent(UnpackPlace.self, forKey: .unpack)
    copyToCloud = try c.decodeIfPresent(String.self, forKey: .copyToCloud)
    notifies = try c.decodeIfPresent(Bool.self, forKey: .notifies) ?? false
    automation = try c.decodeIfPresent(String.self, forKey: .automation)
  }

  private enum CodingKeys: String, CodingKey { case unpack, copyToCloud, notifies, automation }

  public var isEmpty: Bool { unpack == nil && copyToCloud == nil && !notifies && (automation ?? "").isEmpty }
}

/// Where unpacked files go: a folder named like the archive, beside it or in a folder of its own.
public enum UnpackPlace: Sendable, Hashable, Codable {
  case besideArchive
  case folder(String)

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let path = try c.decodeIfPresent(String.self, forKey: .folder) { self = .folder(path) } else { self = .besideArchive }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .besideArchive: try c.encode(true, forKey: .beside)
    case .folder(let path): try c.encode(path, forKey: .folder)
    }
  }

  private enum CodingKeys: String, CodingKey { case beside, folder }
}

/// Which category a transfer that's being added goes into.
public enum CategoryChoice: Sendable, Hashable {
  /// The rules choose, and otherwise the fallback category.
  case automatic
  /// None, whatever the rules say.
  case noCategory
  /// This one, by its ID.
  case category(String)
}

/// Who added a transfer, which rules can ask about.
public enum TransferSource: Sendable, Hashable, Codable {
  case person
  /// A feed's rule, by the feed's ID.
  case feed(String)
  /// A watched folder, by its ID.
  case watchedFolder(String)

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let id = try c.decodeIfPresent(String.self, forKey: .feed) {
      self = .feed(id)
    } else if let id = try c.decodeIfPresent(String.self, forKey: .watchedFolder) {
      self = .watchedFolder(id)
    } else {
      self = .person
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .person: try c.encode(true, forKey: .person)
    case .feed(let id): try c.encode(id, forKey: .feed)
    case .watchedFolder(let id): try c.encode(id, forKey: .watchedFolder)
    }
  }

  private enum CodingKeys: String, CodingKey { case person, feed, watchedFolder }
}
