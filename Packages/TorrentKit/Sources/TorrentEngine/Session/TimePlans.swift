import Foundation

/// A time on some days of the week when something else applies: other speed limits, or no transfers at all, for every
/// transfer or only for some categories. Several plans can apply at once, and then the strictest of each counts.
///
/// Times are the device's own, so a plan follows the change to and from summer time: on the day the clocks go forward,
/// the hour that doesn't exist never applies, and on the day they go back, the hour that comes twice applies both times.
public struct TimePlan: Sendable, Codable, Hashable, Identifiable {
  public enum Action: Sendable, Hashable {
    /// The alternative limits from the settings, as the one schedule before time plans had.
    case alternativeSpeeds
    /// Limits of its own, in bytes per second. Nil is no limit that way.
    case limits(download: Int?, upload: Int?)
    /// Nothing moves, except what was started at once.
    case pause
  }

  public var id: String
  /// What people call it. Empty: the apps name it after what it does.
  public var name: String
  public var isEnabled: Bool
  /// The days it starts on, 1 for Sunday to 7 for Saturday, as `Calendar` counts them.
  public var days: Set<Int>
  /// Minutes after midnight, from 0 to 1439.
  public var start: Int
  /// Minutes after midnight, from 0 to 1440. At or before `start`, it ends on the next day, so 22:00 to 6:00 on a Friday
  /// lasts until Saturday morning, and the same start and end is a whole day.
  public var end: Int
  public var action: Action
  /// Only for transfers in these categories, by their IDs. Empty: for every transfer.
  public var categories: [String]

  public init(
    id: String = UUID().uuidString, name: String = "", days: Set<Int>, start: Int, end: Int, action: Action, categories: [String] = [],
    isEnabled: Bool = true
  ) {
    self.id = id
    self.name = name
    self.isEnabled = isEnabled
    self.days = days
    self.start = start
    self.end = end
    self.action = action
    self.categories = categories
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
    name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
    isEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isEnabled)) ?? true
    days = Set(((try? c.decodeIfPresent([Int].self, forKey: .days)) ?? []).filter { (1...7).contains($0) })
    start = (try? c.decodeIfPresent(Int.self, forKey: .start)) ?? 0
    end = (try? c.decodeIfPresent(Int.self, forKey: .end)) ?? 0
    // What it does has to be known: a plan of a later version that does something else is left out.
    action = try c.decode(Action.self, forKey: .action)
    categories = ((try? c.decodeIfPresent([String].self, forKey: .categories)) ?? []).prefix(Self.maximumCategories).map { $0 }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(isEnabled, forKey: .isEnabled)
    try c.encode(days.sorted(), forKey: .days)
    try c.encode(start, forKey: .start)
    try c.encode(end, forKey: .end)
    try c.encode(action, forKey: .action)
    try c.encode(categories, forKey: .categories)
  }

  private enum CodingKeys: String, CodingKey { case id, name, isEnabled, days, start, end, action, categories }

  public static let maximumCategories = 50

  /// Within the limits that make sense. A limit below 1 KB/s is 1 KB/s, since none at all is what pausing is for.
  var tidied: TimePlan {
    var plan = self
    plan.id = String(id.prefix(100))
    plan.name = String(name.prefix(200))
    plan.days = days.filter { (1...7).contains($0) }
    plan.start = min(max(start, 0), 1439)
    plan.end = min(max(end, 0), 1440)
    if case .limits(let download, let upload) = action { plan.action = .limits(download: download.map { max($0, 1024) }, upload: upload.map { max($0, 1024) }) }
    var seen = Set<String>()
    plan.categories = categories.map { String($0.prefix(200)) }.filter { seen.insert($0).inserted }.prefix(Self.maximumCategories).map { $0 }
    return plan
  }

  /// Whether it applies at a moment of the device's own clock.
  /// - Parameters:
  ///   - weekday: 1 for Sunday to 7 for Saturday.
  ///   - minute: Minutes after midnight.
  func covers(weekday: Int, minute: Int) -> Bool {
    guard isEnabled, !days.isEmpty else { return false }
    let start = min(max(self.start, 0), 1439), end = min(max(self.end, 0), 1440)
    if start < end { return days.contains(weekday) && minute >= start && minute < end }
    // Past midnight: the evening of the day it starts, and the morning after.
    let previous = (weekday + 5) % 7 + 1
    return (days.contains(weekday) && minute >= start) || (days.contains(previous) && minute < end)
  }
}

extension TimePlan.Action: Codable {
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "alternativeSpeeds": self = .alternativeSpeeds
    case "limits":
      self = .limits(download: try? c.decodeIfPresent(Int.self, forKey: .download), upload: try? c.decodeIfPresent(Int.self, forKey: .upload))
    case "pause": self = .pause
    case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown action \(other.prefix(40))")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .alternativeSpeeds: try c.encode("alternativeSpeeds", forKey: .kind)
    case .limits(let download, let upload):
      try c.encode("limits", forKey: .kind)
      try c.encodeIfPresent(download, forKey: .download)
      try c.encodeIfPresent(upload, forKey: .upload)
    case .pause: try c.encode("pause", forKey: .kind)
    }
  }

  private enum CodingKeys: String, CodingKey { case kind, download, upload }
}

/// What the plans mean at one moment.
public struct PlanEffect: Sendable, Hashable {
  /// The plans that apply, by their IDs, in their order.
  public var active: [String] = []
  /// The alternative limits apply to every transfer.
  public var alternativeSpeeds = false
  /// The strictest limits of plans for every transfer, in bytes per second. Nil: no plan limits that way.
  public var downloadLimit: Int?
  public var uploadLimit: Int?
  /// Nothing moves, except what was started at once.
  public var pausesAll = false
  /// The categories whose transfers wait, by their IDs.
  public var pausedCategories: Set<String> = []
  /// Limits that the transfers of some categories share.
  public var caps: [PlanCap] = []

  public init() {}

  /// Whether a transfer in this category waits because of a plan.
  public func pauses(category: String?) -> Bool { pausesAll || category.map { pausedCategories.contains($0) } == true }
}

/// A limit that the transfers of some categories share while a plan applies.
public struct PlanCap: Sendable, Hashable {
  public var categories: Set<String>
  /// Bytes per second, with the alternative limits filled in. Nil: no limit that way.
  public var download: Int?
  public var upload: Int?
}

/// From when to when the same plans apply.
public struct PlanSpan: Sendable, Hashable, Codable {
  public var start: Date
  public var end: Date
  /// The plans that apply, by their IDs, in their order.
  public var active: [String]

  public init(start: Date, end: Date, active: [String]) {
    self.start = start
    self.end = end
    self.active = active
  }
}

/// Works out what time plans mean: now, when that changes next, and over a week, for a preview.
public enum TimePlans {
  /// The calendar that plans are read with: weeks of seven days from Sunday, in the device's time zone. Weekdays are
  /// numbered like that in every calendar, so the person's own choice of calendar doesn't matter.
  public static var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    return calendar
  }

  /// The plans that apply at a moment, by their IDs, in their order.
  public static func active(_ plans: [TimePlan], at date: Date, calendar: Calendar = TimePlans.calendar) -> [String] {
    let enabled = plans.filter { $0.isEnabled && !$0.days.isEmpty }
    guard !enabled.isEmpty else { return [] }
    let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
    guard let weekday = parts.weekday else { return [] }
    let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    return enabled.filter { $0.covers(weekday: weekday, minute: minute) }.map(\.id)
  }

  /// What the plans mean at a moment.
  /// - Parameter alternative: The alternative limits from the settings, for plans that use them.
  public static func effect(
    of plans: [TimePlan], at date: Date, calendar: Calendar = TimePlans.calendar, alternative: (download: Int?, upload: Int?) = (nil, nil)
  ) -> PlanEffect {
    effect(of: plans, active: active(plans, at: date, calendar: calendar), alternative: alternative)
  }

  /// What the plans with these IDs mean together.
  static func effect(of plans: [TimePlan], active ids: [String], alternative: (download: Int?, upload: Int?)) -> PlanEffect {
    var effect = PlanEffect()
    effect.active = ids
    let wanted = Set(ids)
    for plan in plans where wanted.contains(plan.id) {
      let categories = Set(plan.categories)
      switch plan.action {
      case .pause:
        if categories.isEmpty { effect.pausesAll = true } else { effect.pausedCategories.formUnion(categories) }
      case .alternativeSpeeds:
        if categories.isEmpty {
          effect.alternativeSpeeds = true
        } else {
          effect.caps.append(PlanCap(categories: categories, download: alternative.download, upload: alternative.upload))
        }
      case .limits(let download, let upload):
        if categories.isEmpty {
          effect.downloadLimit = strictest(effect.downloadLimit, download)
          effect.uploadLimit = strictest(effect.uploadLimit, upload)
        } else {
          effect.caps.append(PlanCap(categories: categories, download: download, upload: upload))
        }
      }
    }
    return effect
  }

  /// The lower of two limits, where nil is none.
  static func strictest(_ a: Int?, _ b: Int?) -> Int? {
    guard let a else { return b }
    guard let b else { return a }
    return min(a, b)
  }

  /// The next moment after `date` at which other plans apply, or nil if nothing changes within `horizon`.
  ///
  /// What applies only changes where a plan starts or ends, at midnight, where the days change, and where the clocks
  /// change for summer time. So it goes from one of those to the next, and doesn't have to look at every minute.
  public static func nextChange(
    of plans: [TimePlan], after date: Date, calendar: Calendar = TimePlans.calendar, horizon: TimeInterval = 8 * 86_400
  ) -> Date? {
    let enabled = plans.filter { $0.isEnabled && !$0.days.isEmpty }
    guard !enabled.isEmpty else { return nil }
    var boundaries = Set([0])
    for plan in enabled {
      boundaries.insert(min(max(plan.start, 0), 1439))
      boundaries.insert(min(max(plan.end, 0), 1440) % 1440)
    }
    let sorted = boundaries.sorted()
    let now = active(enabled, at: date, calendar: calendar)
    let limit = date.addingTimeInterval(horizon)
    var moment = date
    while moment < limit {
      let parts = calendar.dateComponents([.hour, .minute], from: moment)
      let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
      let next = sorted.first { $0 > minute } ?? sorted[0] + 1440
      // Every time zone in use is whole minutes away from UTC, so its minutes begin where UTC's do.
      let minuteStart = Date(timeIntervalSinceReferenceDate: (moment.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
      var candidate = minuteStart.addingTimeInterval(TimeInterval(next - minute) * 60)
      // Unless the clocks change first: then the time of day jumps.
      if let jump = calendar.timeZone.nextDaylightSavingTimeTransition(after: moment), jump < candidate { candidate = jump }
      guard candidate > moment else { return nil }
      if active(enabled, at: candidate, calendar: calendar) != now { return candidate <= limit ? candidate : nil }
      moment = candidate
    }
    return nil
  }

  /// What applies from `start` to `end`, one span for each time that something changes. For a preview of the week, and
  /// for tests.
  public static func timeline(of plans: [TimePlan], from start: Date, to end: Date, calendar: Calendar = TimePlans.calendar) -> [PlanSpan] {
    var spans: [PlanSpan] = []
    var moment = start
    // A plan changes what applies at most a few times a day: this is far more than a month of a hundred plans needs.
    while moment < end, spans.count < 20_000 {
      let next = min(nextChange(of: plans, after: moment, calendar: calendar, horizon: end.timeIntervalSince(moment)) ?? end, end)
      spans.append(PlanSpan(start: moment, end: next, active: active(plans, at: moment, calendar: calendar)))
      moment = next
    }
    return spans
  }

  /// When a transfer in this category no longer waits because of a plan, or nil if that's more than a week away.
  public static func endOfPause(
    of plans: [TimePlan], category: String?, after date: Date, calendar: Calendar = TimePlans.calendar
  ) -> Date? {
    let limit = date.addingTimeInterval(8 * 86_400)
    var moment = date
    for _ in 0..<5_000 {
      guard let next = nextChange(of: plans, after: moment, calendar: calendar, horizon: limit.timeIntervalSince(moment)) else { return nil }
      if !effect(of: plans, at: next, calendar: calendar).pauses(category: category) { return next }
      moment = next
    }
    return nil
  }

  /// The one schedule from before time plans, as plans that apply at exactly the same times. It took the early hours of
  /// a schedule past midnight from the day itself, so such a schedule becomes two plans unless it applied every day.
  public static func converting(_ schedule: SpeedSchedule, isEnabled: Bool) -> [TimePlan] {
    let days = schedule.days.filter { (1...7).contains($0) }
    let start = min(max(schedule.start, 0), 1440), end = min(max(schedule.end, 0), 1440)
    // The same start and end never applied.
    guard !days.isEmpty, start != end else { return [] }
    func plan(_ start: Int, _ end: Int) -> TimePlan { TimePlan(days: days, start: start, end: end, action: .alternativeSpeeds, isEnabled: isEnabled) }
    if start < end { return [plan(start, end)] }
    if days.count == 7, start < 1440 { return [plan(start, end)] }
    var plans: [TimePlan] = []
    if start < 1440 { plans.append(plan(start, 1440)) }
    if end > 0 { plans.append(plan(0, end)) }
    return plans
  }
}
