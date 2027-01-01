import Foundation
import TorrentEngine

/// The queue's settings: time plans, conditions, slow transfers and the order of seeds, kept as one JSON value with a
/// version (`queue`). What came before them is converted the first time, and the old values stay where they were:
/// the one schedule for the alternative limits, and the phones' "use mobile data" and "pause when the battery is low".
extension AppSettings {
  static func encoded(_ rules: QueueRules) -> Data? { try? JSONEncoder().encode(rules) }

  /// What's saved, or what the settings from before time plans mean, the first time.
  static func storedQueue(in defaults: UserDefaults) -> QueueRules {
    if let data = defaults.data(forKey: "queueRules"), let rules = try? JSONDecoder().decode(QueueRules.self, from: data) { return rules.tidied }
    var rules = QueueRules()
    // The one schedule, also if it was turned off, so that its times are still there.
    if defaults.object(forKey: "scheduleEnabled") != nil || defaults.object(forKey: "scheduleStart") != nil {
      let schedule = SpeedSchedule(
        start: defaults.object(forKey: "scheduleStart") as? Int ?? 9 * 60, end: defaults.object(forKey: "scheduleEnd") as? Int ?? 17 * 60,
        days: Set((defaults.array(forKey: "scheduleDays") as? [Int]) ?? [2, 3, 4, 5, 6]))
      rules.plans = TimePlans.converting(schedule, isEnabled: defaults.object(forKey: "scheduleEnabled") as? Bool ?? false)
    }
    // The iPhone's own conditions. Android's are moved by its app, which kept them itself.
    if defaults.object(forKey: "usesMobileData") as? Bool == false { rules.conditions.mobileData = .never }
    if defaults.object(forKey: "pausesOnLowBattery") as? Bool == true { rules.conditions.minimumBattery = Self.lowBattery }
    return rules
  }

  /// What "pause when the battery is low" always meant: below 20 percent.
  static let lowBattery = 0.2

  // MARK: The pages from before time plans

  /// Plans that do what the one schedule did: the alternative limits for every transfer.
  private var schedulePlans: [Int] { queue.plans.indices.filter { queue.plans[$0].action == .alternativeSpeeds && queue.plans[$0].categories.isEmpty } }

  /// Whether a plan with the alternative limits for every transfer is on. Turning it on without one makes one for the
  /// working week, as the schedule had.
  var scheduleEnabled: Bool {
    get { schedulePlans.contains { queue.plans[$0].isEnabled } }
    set {
      let plans = schedulePlans
      if plans.isEmpty {
        if newValue { queue.plans.append(TimePlan(days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60, action: .alternativeSpeeds)) }
      } else {
        var changed = queue
        for index in plans { changed.plans[index].isEnabled = newValue }
        queue = changed
      }
      if !newValue, alternativeSpeedsFromSchedule { alternativeSpeedsEnabled = false }
    }
  }

  /// The times and days of the first such plan.
  var scheduleStart: Int {
    get { schedulePlans.first.map { queue.plans[$0].start } ?? 9 * 60 }
    set { changeSchedulePlan { $0.start = min(max(newValue, 0), 1439) } }
  }

  var scheduleEnd: Int {
    get { schedulePlans.first.map { queue.plans[$0].end } ?? 17 * 60 }
    set { changeSchedulePlan { $0.end = min(max(newValue, 0), 1440) } }
  }

  var scheduleDays: Set<Int> {
    get { schedulePlans.first.map { queue.plans[$0].days } ?? [2, 3, 4, 5, 6] }
    set { changeSchedulePlan { $0.days = newValue.filter { (1...7).contains($0) } } }
  }

  private func changeSchedulePlan(_ change: (inout TimePlan) -> Void) {
    if let index = schedulePlans.first {
      change(&queue.plans[index])
    } else {
      var plan = TimePlan(days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60, action: .alternativeSpeeds, isEnabled: false)
      change(&plan)
      queue.plans.append(plan)
    }
  }

  /// "Use mobile data", as the phones' pages had it.
  var usesMobileData: Bool {
    get { queue.conditions.mobileData != .never }
    set {
      guard newValue != usesMobileData else { return }
      queue.conditions.mobileData = newValue ? .allowed : .never
    }
  }

  /// "Pause when the battery is low", below 20 percent.
  var pausesOnLowBattery: Bool {
    get { queue.conditions.minimumBattery != nil }
    set {
      guard newValue != pausesOnLowBattery else { return }
      queue.conditions.minimumBattery = newValue ? Self.lowBattery : nil
    }
  }

  // MARK: Going on anyway

  /// Whether the condition that holds transfers back can be turned off from where it's shown. Heat can't, since that
  /// protects the device, nor the rules about networks, which their page explains.
  func canAllowAnyway(_ reason: WaitReason) -> Bool {
    switch reason {
    case .mobileData, .dataLimit, .lowBattery, .notCharging, .roaming, .inUse: true
    case .queue, .timePlan, .heat, .otherNetwork, .avoidedNetwork, .networkNameUnknown: false
    }
  }

  /// Turns off the condition that holds transfers back, for "Continue" where it's shown.
  func allowAnyway(_ reason: WaitReason) {
    switch reason {
    case .mobileData, .dataLimit: queue.conditions.mobileData = .allowed
    case .lowBattery: queue.conditions.minimumBattery = nil
    case .notCharging: queue.conditions.onlyWhileCharging = false
    case .roaming: queue.conditions.allowsRoaming = true
    case .inUse: queue.conditions.idleSeconds = nil
    case .queue, .timePlan, .heat, .otherNetwork, .avoidedNetwork, .networkNameUnknown: break
    }
  }
}
