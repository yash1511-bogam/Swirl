import Foundation

/// When transfers may run on this device: on which Wi-Fi networks, how much mobile data, while roaming or not, and how the
/// device is. All of them have to be met.
///
/// They hold back every transfer, also those that were started at once, because they're about the device and the data
/// plan rather than about the order. The engine decides, with what each app measured (`TorrentSession.deviceChanged`) and
/// the network it sees itself. Whatever a device can't tell holds nothing back, and the settings say so where it's set.
public struct RunConditions: Sendable, Codable, Hashable {
  /// On Wi-Fi, only these networks, by name. Empty: any. Other kinds of network are judged by the other rules.
  public var onlyNetworks: [String] = []
  /// Wi-Fi networks where nothing runs, by name.
  public var avoidedNetworks: [String] = []
  public var mobileData: MobileDataRule = .allowed
  /// Whether transfers go on while the device is roaming. Only Android tells.
  public var allowsRoaming = false
  public var onlyWhileCharging = false
  /// From 0 to 1. Below it, transfers wait unless the device is plugged in. Nil: at any level.
  public var minimumBattery: Double?
  public var heat: HeatRule = .critical
  /// Transfers only run once nobody used the device for this many seconds. Nil: also while it's used.
  public var idleSeconds: Int?

  public init() {}

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    onlyNetworks = ((try? c.decodeIfPresent([String].self, forKey: .onlyNetworks)) ?? []).prefix(Self.maximumNetworks).map { $0 }
    avoidedNetworks = ((try? c.decodeIfPresent([String].self, forKey: .avoidedNetworks)) ?? []).prefix(Self.maximumNetworks).map { $0 }
    // A rule of a later version can't be judged here, and the one that uses no mobile data at all is the safe one.
    mobileData = c.contains(.mobileData) ? (try? c.decode(MobileDataRule.self, forKey: .mobileData)) ?? .never : .allowed
    allowsRoaming = (try? c.decodeIfPresent(Bool.self, forKey: .allowsRoaming)) ?? false
    onlyWhileCharging = (try? c.decodeIfPresent(Bool.self, forKey: .onlyWhileCharging)) ?? false
    minimumBattery = try? c.decodeIfPresent(Double.self, forKey: .minimumBattery)
    heat = (try? c.decodeIfPresent(HeatRule.self, forKey: .heat)) ?? .critical
    idleSeconds = try? c.decodeIfPresent(Int.self, forKey: .idleSeconds)
  }

  private enum CodingKeys: String, CodingKey {
    case onlyNetworks, avoidedNetworks, mobileData, allowsRoaming, onlyWhileCharging, minimumBattery, heat, idleSeconds
  }

  /// A Wi-Fi network's name is at most 32 bytes, and nobody chooses more than a few.
  public static let maximumNetworks = 50

  /// Within the limits that make sense.
  var tidied: RunConditions {
    var result = self
    func names(_ list: [String]) -> [String] {
      var seen = Set<String>()
      return list.map(DeviceState.networkName).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(Self.maximumNetworks).map { $0 }
    }
    result.onlyNetworks = names(onlyNetworks)
    result.avoidedNetworks = names(avoidedNetworks)
    if case .limited(let bytes, let day) = mobileData { result.mobileData = .limited(bytes: max(bytes, 0), resetDay: min(max(day, 1), 31)) }
    result.minimumBattery = minimumBattery.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
    result.idleSeconds = idleSeconds.map { min(max($0, 60), 86_400) }
    return result
  }

  /// Why transfers have to wait now, or nil if they may run. The device itself comes first, then what costs money, then
  /// the network, then whoever uses the device.
  func reason(device: DeviceState, connection: ConnectionFacts, mobileData use: MobileDataUse, now: Date) -> WaitReason? {
    if let level = heat.threshold, let current = device.heat, current >= level { return .heat }
    if let minimumBattery, device.isCharging == false, let level = device.batteryLevel, level < minimumBattery { return .lowBattery }
    if onlyWhileCharging, device.isCharging == false { return .notCharging }
    if connection.isAvailable {
      if !allowsRoaming, connection.isRoaming == true { return .roaming }
      if connection.isMobile {
        switch mobileData {
        case .allowed: break
        case .never: return .mobileData
        case .limited(let bytes, _): if use.used >= bytes { return .dataLimit(resets: use.resets) }
        }
      }
      if connection.kind == .wifi, !onlyNetworks.isEmpty || !avoidedNetworks.isEmpty {
        guard let name = connection.wifiName else { return .networkNameUnknown }
        func matches(_ other: String) -> Bool { other.compare(name, options: [.caseInsensitive]) == .orderedSame }
        if avoidedNetworks.contains(where: matches) { return .avoidedNetwork }
        if !onlyNetworks.isEmpty, !onlyNetworks.contains(where: matches) { return .otherNetwork }
      }
    }
    if let idleSeconds {
      if device.isInUse == true { return .inUse }
      if let since = device.idleSince, now.timeIntervalSince(since) < TimeInterval(idleSeconds) { return .inUse }
    }
    return nil
  }
}

/// How much mobile data transfers may use.
public enum MobileDataRule: Sendable, Hashable {
  case allowed
  case never
  /// Up to this many bytes in a month of the data plan, counting what Swirl used. A month starts on `resetDay`, from 1 to
  /// 31, or on the last day of a shorter month.
  case limited(bytes: Int64, resetDay: Int)

  /// The monthly limit, if there is one.
  public var limit: Int64? { if case .limited(let bytes, _) = self { bytes } else { nil } }
  /// The day a month of the data plan starts on, which counting also goes by without a limit.
  public var resetDay: Int { if case .limited(_, let day) = self { min(max(day, 1), 31) } else { 1 } }

  /// The month of the data plan that a moment is in: from its reset day at midnight to the next one.
  public static func period(containing date: Date, resetDay: Int, calendar: Calendar) -> DateInterval {
    let day = min(max(resetDay, 1), 31)
    let parts = calendar.dateComponents([.year, .month], from: date)
    let year = parts.year ?? 2000, month = parts.month ?? 1
    func start(_ year: Int, _ month: Int) -> Date {
      // Months are counted from 1 to 12, so others are moved into the year before or after.
      let index = year * 12 + (month - 1)
      let y = index >= 0 ? index / 12 : (index - 11) / 12, m = index - y * 12 + 1
      let first = calendar.date(from: DateComponents(year: y, month: m, day: 1)) ?? date
      let length = calendar.range(of: .day, in: .month, for: first)?.count ?? 28
      let reset = calendar.date(from: DateComponents(year: y, month: m, day: min(day, length))) ?? first
      // Where midnight doesn't exist on that day, the day begins when it does.
      return calendar.startOfDay(for: reset)
    }
    var begin = start(year, month), monthOfBegin = month
    if begin > date {
      monthOfBegin = month - 1
      begin = start(year, monthOfBegin)
    }
    let end = start(year, monthOfBegin + 1)
    return DateInterval(start: begin, end: max(end, begin))
  }
}

extension MobileDataRule: Codable {
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "allowed": self = .allowed
    case "never": self = .never
    case "limited": self = .limited(bytes: try c.decode(Int64.self, forKey: .bytes), resetDay: (try? c.decodeIfPresent(Int.self, forKey: .resetDay)) ?? 1)
    case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown rule \(other.prefix(40))")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .allowed: try c.encode("allowed", forKey: .kind)
    case .never: try c.encode("never", forKey: .kind)
    case .limited(let bytes, let day):
      try c.encode("limited", forKey: .kind)
      try c.encode(bytes, forKey: .bytes)
      try c.encode(day, forKey: .resetDay)
    }
  }

  private enum CodingKeys: String, CodingKey { case kind, bytes, resetDay }
}

/// From which heat on transfers wait.
public enum HeatRule: String, Sendable, Codable, CaseIterable {
  /// Already when the system says that it's hot and slows itself down.
  case serious
  /// Only when it's so hot that the system has to cool down at once.
  case critical
  /// Never because of the heat.
  case never

  var threshold: DeviceHeat? {
    switch self {
    case .serious: .serious
    case .critical: .critical
    case .never: nil
    }
  }
}

/// How warm a device is, in the steps Apple's systems use. Android's seven are put into these by the app.
public enum DeviceHeat: String, Sendable, Codable, CaseIterable, Comparable {
  case nominal, fair, serious, critical

  private var rank: Int {
    switch self {
    case .nominal: 0
    case .fair: 1
    case .serious: 2
    case .critical: 3
    }
  }

  public static func < (lhs: DeviceHeat, rhs: DeviceHeat) -> Bool { lhs.rank < rhs.rank }
}

#if canImport(Darwin)
extension DeviceHeat {
  /// What Apple's systems say about their heat. A step they add later counts as hot.
  public init(_ state: ProcessInfo.ThermalState) {
    switch state {
    case .nominal: self = .nominal
    case .fair: self = .fair
    case .serious: self = .serious
    case .critical: self = .critical
    @unknown default: self = .serious
    }
  }
}
#endif

/// The kind of network that traffic goes over now.
public enum ConnectionKind: String, Sendable, Codable, CaseIterable {
  case wifi, cellular, wired, other
  /// There's no network.
  case offline

  init?(_ kind: NetworkInterface.Kind?) {
    switch kind {
    case .wifi?: self = .wifi
    case .cellular?: self = .cellular
    case .wired?: self = .wired
    case .other?, .loopback?: self = .other
    case nil: return nil
    }
  }
}

/// What an app measured about its device, for the conditions. Whatever it can't tell is nil.
public struct DeviceState: Sendable, Codable, Hashable {
  /// The kind of network traffic goes over, with a VPN the one below it. Nil: the engine goes by what it sees itself.
  public var connection: ConnectionKind?
  /// The Wi-Fi's name while on Wi-Fi, if the system tells it. Without permission it doesn't.
  public var wifiName: String?
  public var isRoaming: Bool?
  /// Plugged in, also once it's full. Nil if that's not known.
  public var isCharging: Bool?
  /// From 0 to 1. Nil without a battery.
  public var batteryLevel: Double?
  public var heat: DeviceHeat?
  /// Someone uses it right now, such as with its screen on.
  public var isInUse: Bool?
  /// Since when nobody used it.
  public var idleSince: Date?
  /// The system's battery saving mode is on: Low Power Mode, or Android's Battery Saver. Nil if the app doesn't say.
  public var isSavingPower: Bool?

  public init(
    connection: ConnectionKind? = nil, wifiName: String? = nil, isRoaming: Bool? = nil, isCharging: Bool? = nil, batteryLevel: Double? = nil,
    heat: DeviceHeat? = nil, isInUse: Bool? = nil, idleSince: Date? = nil
  ) {
    self.connection = connection
    self.wifiName = wifiName
    self.isRoaming = isRoaming
    self.isCharging = isCharging
    self.batteryLevel = batteryLevel
    self.heat = heat
    self.isInUse = isInUse
    self.idleSince = idleSince
  }

  /// A Wi-Fi's name as it's compared: anyone nearby can choose one, so it's cut to the 32 bytes the standard allows, and
  /// without spaces at its ends or characters that only control.
  public static func networkName(_ name: String) -> String {
    var bytes = 0
    var result = ""
    for character in name.trimmingCharacters(in: .whitespacesAndNewlines) where !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
      bytes += character.utf8.count
      if bytes > 32 { break }
      result.append(character)
    }
    return result
  }

  /// Within the limits that make sense.
  var tidied: DeviceState {
    var state = self
    state.wifiName = wifiName.map(Self.networkName).flatMap { $0.isEmpty ? nil : $0 }
    state.batteryLevel = batteryLevel.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
    return state
  }
}

/// What the conditions ask about the network in use: from the app where it knows better, such as the network below a VPN,
/// and otherwise from what the engine sees.
struct ConnectionFacts: Sendable, Hashable {
  var isAvailable: Bool
  var kind: ConnectionKind?
  /// Mobile data, a hotspot that uses it, or a network the system counts like that.
  var isMobile: Bool
  var wifiName: String?
  var isRoaming: Bool?
}

/// The mobile data that Swirl used in the current month of the data plan, in both directions.
public struct MobileDataUse: Sendable, Codable, Hashable {
  public var used: Int64
  /// Nil without a monthly limit.
  public var limit: Int64?
  /// When this month of the data plan began, and when the next one begins.
  public var since: Date
  public var resets: Date

  public init(used: Int64, limit: Int64?, since: Date, resets: Date) {
    self.used = used
    self.limit = limit
    self.since = since
    self.resets = resets
  }
}
