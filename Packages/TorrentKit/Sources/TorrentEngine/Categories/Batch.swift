import Foundation

/// A change for many transfers at once. What's nil stays as it is.
public struct TransferChange: Sendable, Codable, Hashable {
  public var category: CategoryAssignment?
  /// Replaces all labels.
  public var labels: [String]?
  public var addLabels: [String] = []
  public var removeLabels: [String] = []
  public var priority: TransferPriority?
  public var limits: TransferLimits?
  /// A goal with neither number is no goal.
  public var seeding: SeedingGoals?
  public var sequential: Bool?
  /// A folder on this device to move the files to. Transfers that went to the cloud stay where they are.
  public var folder: String?

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    category = try c.decodeIfPresent(CategoryAssignment.self, forKey: .category)
    labels = try c.decodeIfPresent([String].self, forKey: .labels)
    addLabels = try c.decodeIfPresent([String].self, forKey: .addLabels) ?? []
    removeLabels = try c.decodeIfPresent([String].self, forKey: .removeLabels) ?? []
    priority = try c.decodeIfPresent(Int.self, forKey: .priority).flatMap(TransferPriority.init(rawValue:))
    limits = try c.decodeIfPresent(TransferLimits.self, forKey: .limits)
    seeding = try c.decodeIfPresent(SeedingGoals.self, forKey: .seeding)
    sequential = try c.decodeIfPresent(Bool.self, forKey: .sequential)
    folder = try c.decodeIfPresent(String.self, forKey: .folder)
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encodeIfPresent(category, forKey: .category)
    try c.encodeIfPresent(labels, forKey: .labels)
    try c.encode(addLabels, forKey: .addLabels)
    try c.encode(removeLabels, forKey: .removeLabels)
    try c.encodeIfPresent(priority?.rawValue, forKey: .priority)
    try c.encodeIfPresent(limits, forKey: .limits)
    try c.encodeIfPresent(seeding, forKey: .seeding)
    try c.encodeIfPresent(sequential, forKey: .sequential)
    try c.encodeIfPresent(folder, forKey: .folder)
  }

  private enum CodingKeys: String, CodingKey { case category, labels, addLabels, removeLabels, priority, limits, seeding, sequential, folder }

  public var isEmpty: Bool {
    category == nil && labels == nil && addLabels.isEmpty && removeLabels.isEmpty && priority == nil && limits == nil && seeding == nil
      && sequential == nil && folder == nil
  }

  /// Whether files move, which takes long enough to want progress, and has to survive the app closing.
  public var movesFiles: Bool {
    if folder != nil { return true }
    if case .category(_, let applies)? = category { return applies }
    return false
  }
}

/// Puts transfers into a category, or takes them out of theirs.
public enum CategoryAssignment: Sendable, Codable, Hashable {
  case noCategory
  /// - Parameter appliesSettings: Its place, limits, seeding goals and priority apply as well, as if they had been added
  ///   to it. Otherwise only the category changes.
  case category(String, appliesSettings: Bool)

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    if let id = try c.decodeIfPresent(String.self, forKey: .id) {
      self = .category(id, appliesSettings: try c.decodeIfPresent(Bool.self, forKey: .appliesSettings) ?? false)
    } else {
      self = .noCategory
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    if case .category(let id, let applies) = self {
      try c.encode(id, forKey: .id)
      try c.encode(applies, forKey: .appliesSettings)
    }
  }

  private enum CodingKeys: String, CodingKey { case id, appliesSettings }
}

/// Bytes per second; nil is no limit.
public struct TransferLimits: Sendable, Codable, Hashable {
  public var download: Int?
  public var upload: Int?

  public init(download: Int? = nil, upload: Int? = nil) {
    self.download = download
    self.upload = upload
  }
}

/// What a transfer was like before a change, so that it can be undone.
struct TransferValues: Codable, Sendable, Hashable {
  var category: String?
  var labels: [String]
  var priority: Int
  var downloadLimit: Int?
  var uploadLimit: Int?
  var ratioLimit: Double?
  var seedTimeLimitMinutes: Int?
  var sequential: Bool
  var folder: String
  /// Transfers to the cloud aren't moved back.
  var isLocal: Bool

  /// The change that brings it back.
  var change: TransferChange {
    var change = TransferChange()
    change.category = category.map { CategoryAssignment.category($0, appliesSettings: false) } ?? CategoryAssignment.noCategory
    change.labels = labels
    change.priority = TransferPriority(rawValue: priority) ?? .normal
    change.limits = TransferLimits(download: downloadLimit, upload: uploadLimit)
    change.seeding = SeedingGoals(ratio: ratioLimit, minutes: seedTimeLimitMinutes)
    change.sequential = sequential
    if isLocal { change.folder = folder }
    return change
  }
}

/// One change for many transfers, and how far it got. Saved in the library after each transfer that moved, so that
/// it goes on after the app was closed.
struct BatchJob: Codable, Sendable, Hashable {
  var id: String
  var change: TransferChange
  var ids: [String]
  var next = 0
  /// What each transfer was like before, for undoing.
  var before: [String: TransferValues] = [:]
  /// Each transfer's own change when this undoes another batch.
  var changes: [String: TransferChange]?
  var failures: [String: String] = [:]
  /// The batch this undoes.
  var undoes: String?
  var finished: Date?
  var wasCancelled: Bool?

  init(id: String = UUID().uuidString, change: TransferChange, ids: [String]) {
    self.id = id
    self.change = change
    self.ids = ids
  }

  var status: BatchStatus {
    BatchStatus(
      id: id, total: ids.count, done: min(next, ids.count), failures: failures, isFinished: finished != nil, wasCancelled: wasCancelled == true,
      canUndo: finished != nil && !before.isEmpty, undoes: undoes, movesFiles: change.movesFiles || changes?.values.contains { $0.folder != nil } == true)
  }
}

/// The batches that are under way, and the last few that finished, which can still be undone.
struct BatchJournal: Codable, Sendable, Hashable {
  static let key = "categoryBatches"
  static let kept = 5

  var version = 1
  var jobs: [BatchJob] = []

  init() {}

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
    jobs = (try c.decodeIfPresent([Lenient<BatchJob>].self, forKey: .jobs) ?? []).compactMap(\.value)
  }

  private enum CodingKeys: String, CodingKey { case version, jobs }

  /// Forgets all but the last few that finished.
  mutating func trim() {
    let finished = jobs.filter { $0.finished != nil }
    guard finished.count > Self.kept else { return }
    let forgotten = Set(finished.prefix(finished.count - Self.kept).map(\.id))
    jobs.removeAll { forgotten.contains($0.id) }
  }
}

/// How far a change to many transfers got, for people.
public struct BatchStatus: Sendable, Hashable, Identifiable {
  public var id: String
  public var total: Int
  public var done: Int
  /// Why some didn't change, by transfer ID.
  public var failures: [String: String]
  public var isFinished: Bool
  public var wasCancelled: Bool
  public var canUndo: Bool
  /// The batch that this one undoes.
  public var undoes: String?
  public var movesFiles: Bool
  public var fraction: Double { total == 0 ? 1 : Double(done) / Double(total) }

  /// Public, for the apps that read another Swirl's batches from its `categories` state.
  public init(
    id: String, total: Int, done: Int, failures: [String: String], isFinished: Bool, wasCancelled: Bool, canUndo: Bool, undoes: String?, movesFiles: Bool
  ) {
    self.id = id
    self.total = total
    self.done = done
    self.failures = failures
    self.isFinished = isFinished
    self.wasCancelled = wasCancelled
    self.canUndo = canUndo
    self.undoes = undoes
    self.movesFiles = movesFiles
  }
}
