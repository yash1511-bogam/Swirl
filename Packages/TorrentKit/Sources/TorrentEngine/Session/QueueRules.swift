import Foundation

/// How the queue decides what runs, and when: slow transfers, the order of seeds, time plans and conditions. The apps keep
/// it as JSON with a version (`AppSettings.queue`), so that later versions and backups can read it, and hand it to the engine
/// as `SessionConfiguration.queue`.
public struct QueueRules: Sendable, Codable, Hashable {
  /// The version this one writes. Older ones are read as well; what a newer one adds is left out.
  public static let currentVersion = 1

  public var version = QueueRules.currentVersion
  public var slow = SlowTransfers()
  public var seedingOrder: SeedingOrder = .queue
  /// All of them count at once: see `TimePlans.effect(of:at:calendar:)`.
  public var plans: [TimePlan] = []
  public var conditions = RunConditions()

  public init() {}

  /// So that a damaged or hostile settings file can't take all the memory, or make every round of the queue slow.
  public static let maximumPlans = 100

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
    slow = (try? c.decodeIfPresent(SlowTransfers.self, forKey: .slow)) ?? SlowTransfers()
    seedingOrder = (try? c.decodeIfPresent(SeedingOrder.self, forKey: .seedingOrder)) ?? .queue
    // A plan that can't be read is left out, instead of taking the others with it.
    let plans = (try? c.decodeIfPresent([Readable<TimePlan>].self, forKey: .plans)) ?? []
    self.plans = plans.compactMap(\.value).prefix(Self.maximumPlans).map { $0 }
    conditions = (try? c.decodeIfPresent(RunConditions.self, forKey: .conditions)) ?? RunConditions()
  }

  private enum CodingKeys: String, CodingKey { case version, slow, seedingOrder, plans, conditions }

  /// Within the limits that make sense, with plans of the same ID only once. The apps hand it to the engine like this.
  public var tidied: QueueRules {
    var result = self
    result.slow = slow.tidied
    var seen = Set<String>()
    result.plans = plans.filter { seen.insert($0.id).inserted }.prefix(Self.maximumPlans).map(\.tidied)
    result.conditions = conditions.tidied
    return result
  }
}

/// Transfers that hardly move don't take a place in the queue, so that others can start. One that's faster again takes
/// its place again at once.
public struct SlowTransfers: Sendable, Codable, Hashable {
  /// Off unless the person turns it on: more transfers at once make this device known to more swarms.
  public var isEnabled = false
  /// Bytes per second. A download that gets less hardly moves.
  public var downloadThreshold = 2 * 1024
  /// Bytes per second. A seed that sends less hardly moves.
  public var uploadThreshold = 2 * 1024
  /// Seconds that a transfer has to be that slow before it no longer counts.
  public var patience = 60

  public init(isEnabled: Bool = false, downloadThreshold: Int = 2 * 1024, uploadThreshold: Int = 2 * 1024, patience: Int = 60) {
    self.isEnabled = isEnabled
    self.downloadThreshold = downloadThreshold
    self.uploadThreshold = uploadThreshold
    self.patience = patience
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? false
    downloadThreshold = (try? c.decodeIfPresent(Int.self, forKey: .downloadThreshold)) ?? 2 * 1024
    uploadThreshold = (try? c.decodeIfPresent(Int.self, forKey: .uploadThreshold)) ?? 2 * 1024
    patience = (try? c.decodeIfPresent(Int.self, forKey: .patience)) ?? 60
  }

  private enum CodingKeys: String, CodingKey { case isEnabled, downloadThreshold, uploadThreshold, patience }

  /// The longest patience: a day.
  public static let longestPatience = 86_400

  var tidied: SlowTransfers {
    var result = self
    result.downloadThreshold = min(max(downloadThreshold, 0), 1 << 30)
    result.uploadThreshold = min(max(uploadThreshold, 0), 1 << 30)
    result.patience = min(max(patience, 10), Self.longestPatience)
    return result
  }
}

/// Which finished transfers get the places for seeding first.
public enum SeedingOrder: String, Sendable, Codable, CaseIterable {
  /// By priority, then by their place in the queue, like downloads.
  case queue
  /// By priority, then those that need it most: first those whose seeding goal isn't reached yet, the furthest from it
  /// first; then those whose swarm has the fewest seeds; then those that went longest without uploading. A seed that
  /// started keeps its place for a while, so that the order doesn't change all the time.
  case need
}

/// Reads a part of a list, and leaves it out if it can't be read.
struct Readable<Value: Decodable>: Decodable {
  var value: Value?
  init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}
