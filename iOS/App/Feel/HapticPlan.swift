import Foundation

/// Something that can be felt. Each one belongs to a kind that can be turned off.
enum HapticMoment: String, CaseIterable, Sendable {
  /// Another tab, chip or filter, a slider passing a step, a switch of our own.
  case tick
  /// A swipe or pull that will now do something, and one that won't after all.
  case arm, disarm
  /// Picking something up, a row changing places, and putting something down.
  case lift, shift, land
  /// How something ended, and a word of caution before something that can't be undone.
  case success, failure, warning

  var kind: HapticKind {
    switch self {
    case .tick: .controls
    case .arm, .disarm, .lift, .shift, .land: .gestures
    case .success, .failure, .warning: .results
    }
  }

  /// Of several results at once, the one that matters more is felt.
  var weight: Int {
    switch self {
    case .failure: 3
    case .warning: 2
    default: 1
    }
  }
}

enum HapticKind: String, CaseIterable, Identifiable, Sendable {
  case controls, gestures, results
  var id: String { rawValue }
}

enum HapticStrength: String, CaseIterable, Identifiable, Sendable {
  case subtle, standard, strong
  var id: String { rawValue }

  /// How strong something is, compared to how it's meant to be.
  func scaled(_ intensity: Double) -> Double {
    switch self {
    case .subtle: intensity * 0.55
    case .standard: intensity
    case .strong: min(intensity * 1.45, 1)
    }
  }
}

/// Decides what's felt and what isn't. It knows nothing of the phone, so that it can be tested without one.
struct HapticPlan: Sendable {
  var isOn = true
  var strength = HapticStrength.standard
  var kinds = Set(HapticKind.allCases)

  /// Results are gathered this long, which is too short to notice, and then felt as one.
  static let gathering: TimeInterval = 0.08
  /// Another result this soon afterwards belongs to the last one, unless it's worse.
  static let echo: TimeInterval = 1
  /// Ticks closer together than this would blur into a buzz.
  static let tickGap: TimeInterval = 0.035

  enum Decision: Equatable, Sendable {
    case nothing
    case now
    /// Ask `result(at:)` for what to play at this time.
    case gather(until: TimeInterval)
  }

  private var lastTick = -TimeInterval.infinity
  private var gathered: HapticMoment?
  private var lastResult: (moment: HapticMoment, time: TimeInterval)?

  init(isOn: Bool = true, strength: HapticStrength = .standard, kinds: Set<HapticKind> = Set(HapticKind.allCases)) {
    self.isOn = isOn
    self.strength = strength
    self.kinds = kinds
  }

  func allows(_ moment: HapticMoment) -> Bool { isOn && kinds.contains(moment.kind) }

  mutating func decide(_ moment: HapticMoment, at time: TimeInterval, isInFront: Bool) -> Decision {
    guard isInFront, allows(moment) else { return .nothing }
    if moment.kind != .results {
      guard moment == .tick || moment == .shift else { return .now }
      guard time - lastTick >= Self.tickGap else { return .nothing }
      lastTick = time
      return .now
    }
    if let last = lastResult, time - last.time < Self.echo, moment.weight <= last.moment.weight { return .nothing }
    guard let waiting = gathered else {
      gathered = moment
      return .gather(until: time + Self.gathering)
    }
    if moment.weight > waiting.weight { gathered = moment }
    return .nothing
  }

  /// What became of the results that came together. Nothing if the person left the app or turned them off meanwhile.
  mutating func result(at time: TimeInterval, isInFront: Bool) -> HapticMoment? {
    defer { gathered = nil }
    guard let moment = gathered, isInFront, allows(moment) else { return nil }
    lastResult = (moment, time)
    return moment
  }
}
