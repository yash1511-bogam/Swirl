import Foundation

/// Why a transfer waits, or why every transfer does. A transfer's snapshot has it (`TorrentSnapshot.waitReason`) next to
/// the same in words (`notice`), and the session's statistics have the one that holds back everything (`waiting`). The
/// apps show `message`, and can choose a picture, or something to offer, by what it is.
public enum WaitReason: Sendable, Hashable {
  /// Others go first: at most this many of its kind run at the same time.
  case queue(QueueSlot, limit: Int)
  /// A time plan pauses it, until then if that's within a week.
  case timePlan(until: Date?)
  case heat
  case lowBattery
  case notCharging
  case roaming
  /// Transfers don't use mobile data.
  case mobileData
  /// This month's mobile data is used up, until the next month of the data plan begins.
  case dataLimit(resets: Date)
  /// This Wi-Fi isn't one of those chosen for transfers.
  case otherNetwork
  /// Transfers don't run on this Wi-Fi.
  case avoidedNetwork
  /// The rules ask about the Wi-Fi's name, which the system doesn't tell Swirl.
  case networkNameUnknown
  /// Someone uses the device.
  case inUse

  /// What it is, in a word that stays the same, for the Android app and for JSON.
  public var kind: String {
    switch self {
    case .queue: "queue"
    case .timePlan: "timePlan"
    case .heat: "heat"
    case .lowBattery: "lowBattery"
    case .notCharging: "notCharging"
    case .roaming: "roaming"
    case .mobileData: "mobileData"
    case .dataLimit: "dataLimit"
    case .otherNetwork: "otherNetwork"
    case .avoidedNetwork: "avoidedNetwork"
    case .networkNameUnknown: "networkNameUnknown"
    case .inUse: "inUse"
    }
  }

  /// Whether it's about the device or its network, rather than the queue or a plan.
  public var isCondition: Bool {
    switch self {
    case .queue, .timePlan: false
    default: true
    }
  }

  /// In the words people see. They fit after "Waiting:" too.
  public var message: String {
    switch self {
    case .queue(.download, let limit): String(localized: "Other downloads go first. At the same time: \(limit)")
    case .queue(.seed, let limit): String(localized: "Other transfers seed first. At the same time: \(limit)")
    case .queue(.any, let limit): String(localized: "Other transfers go first. At the same time: \(limit)")
    case .queue(.category, let limit): String(localized: "Others in its category go first. At the same time: \(limit)")
    case .timePlan(let until?): String(localized: "A time plan pauses transfers until \(Self.moment(until)).")
    case .timePlan(nil): String(localized: "A time plan pauses transfers.")
    case .heat: String(localized: "This device is too warm.")
    case .lowBattery: String(localized: "The battery is low. Transfers continue when this device charges.")
    case .notCharging: String(localized: "Transfers only run while this device charges.")
    case .roaming: String(localized: "Transfers don’t run while roaming.")
    case .mobileData: String(localized: "Transfers don’t use mobile data.")
    case .dataLimit(let resets): String(localized: "This month’s mobile data is used up. Transfers continue on \(Self.day(resets)).")
    case .otherNetwork: String(localized: "Transfers only run on the Wi-Fi networks you chose.")
    case .avoidedNetwork: String(localized: "Transfers don’t run on this Wi-Fi.")
    case .networkNameUnknown: String(localized: "Swirl can’t see the name of this Wi-Fi, which your conditions ask about.")
    case .inUse: String(localized: "Transfers wait while this device is in use.")
    }
  }

  /// A time today, or a day of the next week with its time.
  static func moment(_ date: Date) -> String {
    Calendar.current.isDateInToday(date)
      ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday(.wide).hour().minute())
  }

  static func day(_ date: Date) -> String { date.formatted(.dateTime.day().month(.wide)) }
}

/// Which places in the queue a transfer waits for.
public enum QueueSlot: String, Sendable, Codable, CaseIterable {
  case download, seed
  /// The places of all transfers together.
  case any
  /// The places of its category.
  case category
}

extension WaitReason: Codable {
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "queue": self = .queue(try c.decode(QueueSlot.self, forKey: .slot), limit: try c.decode(Int.self, forKey: .limit))
    case "timePlan": self = .timePlan(until: try c.decodeIfPresent(Date.self, forKey: .until))
    case "heat": self = .heat
    case "lowBattery": self = .lowBattery
    case "notCharging": self = .notCharging
    case "roaming": self = .roaming
    case "mobileData": self = .mobileData
    case "dataLimit": self = .dataLimit(resets: try c.decode(Date.self, forKey: .resets))
    case "otherNetwork": self = .otherNetwork
    case "avoidedNetwork": self = .avoidedNetwork
    case "networkNameUnknown": self = .networkNameUnknown
    case "inUse": self = .inUse
    case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown reason \(other.prefix(40))")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    switch self {
    case .queue(let slot, let limit):
      try c.encode(slot, forKey: .slot)
      try c.encode(limit, forKey: .limit)
    case .timePlan(let until): try c.encodeIfPresent(until, forKey: .until)
    case .dataLimit(let resets): try c.encode(resets, forKey: .resets)
    default: break
    }
  }

  private enum CodingKeys: String, CodingKey { case kind, slot, limit, until, resets }
}
