import Foundation
import Testing
@testable import TorrentEngine

/// Time plans over a whole week, with every rule at once and the change to summer time in it, and the next change found
/// without looking at every minute. Calendars and time zones are fixed, so nothing depends on where the tests run.
@Suite("Time plans")
struct TimePlanTests {
  static let berlin: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
    return calendar
  }()

  static func utc(_ text: String) -> Date { try! Date(text, strategy: Date.ISO8601FormatStyle()) }

  static let work = TimePlan(id: "work", days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60, action: .alternativeSpeeds)
  static let night = TimePlan(id: "night", days: Set(1...7), start: 23 * 60, end: 7 * 60, action: .limits(download: 1_000_000, upload: 250_000))
  static let films = TimePlan(id: "films", days: [7], start: 10 * 60, end: 12 * 60, action: .pause, categories: ["films"])
  static let early = TimePlan(id: "early", days: [1], start: 2 * 60, end: 3 * 60 + 30, action: .pause)
  static let off = TimePlan(id: "off", days: Set(1...7), start: 0, end: 1440, action: .pause, isEnabled: false)
  static let plans = [work, night, films, early, off]

  /// The week from Monday 23 March 2026 at midnight, when the clocks in Berlin go forward on Sunday the 29th at 2:00.
  static let weekStart = utc("2026-03-22T23:00:00Z")
  static let weekEnd = utc("2026-03-29T22:00:00Z")

  @Test func aWeekWithEveryRuleIsExactlyAsPlanned() {
    var expected: [PlanSpan] = []
    func span(_ start: String, _ end: String, _ active: [String]) { expected.append(PlanSpan(start: Self.utc(start), end: Self.utc(end), active: active)) }
    // Monday to Friday are the same, an hour ahead of UTC.
    span("2026-03-22T23:00:00Z", "2026-03-23T06:00:00Z", ["night"])
    for day in 23...27 {
      let today = String(format: "2026-03-%02d", day), tomorrow = String(format: "2026-03-%02d", day + 1)
      span("\(today)T06:00:00Z", "\(today)T08:00:00Z", [])
      span("\(today)T08:00:00Z", "\(today)T16:00:00Z", ["work"])
      span("\(today)T16:00:00Z", "\(today)T22:00:00Z", [])
      span("\(today)T22:00:00Z", "\(tomorrow)T06:00:00Z", ["night"])
    }
    // Saturday: the films pause in the morning.
    span("2026-03-28T06:00:00Z", "2026-03-28T09:00:00Z", [])
    span("2026-03-28T09:00:00Z", "2026-03-28T11:00:00Z", ["films"])
    span("2026-03-28T11:00:00Z", "2026-03-28T22:00:00Z", [])
    // Sunday: at 2:00 the clocks go to 3:00, so the early pause only has its last half hour, and the night ends at 7:00
    // summer time, which is an hour earlier in UTC.
    span("2026-03-28T22:00:00Z", "2026-03-29T01:00:00Z", ["night"])
    span("2026-03-29T01:00:00Z", "2026-03-29T01:30:00Z", ["night", "early"])
    span("2026-03-29T01:30:00Z", "2026-03-29T05:00:00Z", ["night"])
    span("2026-03-29T05:00:00Z", "2026-03-29T21:00:00Z", [])
    span("2026-03-29T21:00:00Z", "2026-03-29T22:00:00Z", ["night"])

    let timeline = TimePlans.timeline(of: Self.plans, from: Self.weekStart, to: Self.weekEnd, calendar: Self.berlin)
    #expect(timeline == expected)
    #expect(timeline.map(\.start).allSatisfy { minute in Int(minute.timeIntervalSince1970) % 60 == 0 })
  }

  @Test func whatPlansMeanTogether() {
    let alternative = (download: Optional(50_000), upload: Optional(10_000))
    // Monday 10:00: the alternative limits for everyone.
    var effect = TimePlans.effect(of: Self.plans, at: Self.utc("2026-03-23T09:00:00Z"), calendar: Self.berlin, alternative: alternative)
    #expect(effect.alternativeSpeeds && effect.downloadLimit == nil && !effect.pausesAll && effect.caps.isEmpty)
    // Tuesday 2:00: the night's own limits.
    effect = TimePlans.effect(of: Self.plans, at: Self.utc("2026-03-24T01:00:00Z"), calendar: Self.berlin, alternative: alternative)
    #expect(!effect.alternativeSpeeds && effect.downloadLimit == 1_000_000 && effect.uploadLimit == 250_000)
    // Saturday 10:30: only films wait.
    effect = TimePlans.effect(of: Self.plans, at: Self.utc("2026-03-28T09:30:00Z"), calendar: Self.berlin)
    #expect(effect.pauses(category: "films") && !effect.pauses(category: "music") && !effect.pauses(category: nil))
    // Sunday 3:15 summer time: everything waits, and the night's limits apply besides.
    effect = TimePlans.effect(of: Self.plans, at: Self.utc("2026-03-29T01:15:00Z"), calendar: Self.berlin)
    #expect(effect.pausesAll && effect.downloadLimit == 1_000_000 && effect.active == ["night", "early"])
    // The strictest of two limits counts, and categories share theirs.
    let strict = TimePlan(days: Set(1...7), start: 0, end: 0, action: .limits(download: 400_000, upload: nil))
    let shared = TimePlan(days: Set(1...7), start: 0, end: 0, action: .alternativeSpeeds, categories: ["films", "music"])
    effect = TimePlans.effect(of: [Self.night, strict, shared], at: Self.utc("2026-03-24T01:00:00Z"), calendar: Self.berlin, alternative: alternative)
    #expect(effect.downloadLimit == 400_000 && effect.uploadLimit == 250_000)
    #expect(effect.caps == [PlanCap(categories: ["films", "music"], download: 50_000, upload: 10_000)])
  }

  @Test func pausesSayWhenTheyEnd() {
    // Saturday 10:30 for films: until 12:00. Sunday 3:10 for everyone: until 3:30, half an hour after the clocks went forward.
    #expect(TimePlans.endOfPause(of: Self.plans, category: "films", after: Self.utc("2026-03-28T09:30:00Z"), calendar: Self.berlin) == Self.utc("2026-03-28T11:00:00Z"))
    #expect(TimePlans.endOfPause(of: Self.plans, category: nil, after: Self.utc("2026-03-29T01:10:00Z"), calendar: Self.berlin) == Self.utc("2026-03-29T01:30:00Z"))
    // A pause that never ends within a week has no end to say.
    let always = TimePlan(days: Set(1...7), start: 0, end: 1440, action: .pause)
    #expect(TimePlans.endOfPause(of: [always], category: nil, after: Self.weekStart, calendar: Self.berlin) == nil)
  }

  @Test func theHourThatComesTwiceAppliesBothTimes() {
    // On 25 October 2026 the clocks in Berlin go back from 3:00 to 2:00.
    let twice = TimePlan(id: "twice", days: [1], start: 2 * 60, end: 2 * 60 + 30, action: .pause)
    let timeline = TimePlans.timeline(of: [twice], from: Self.utc("2026-10-24T22:00:00Z"), to: Self.utc("2026-10-25T04:00:00Z"), calendar: Self.berlin)
    #expect(timeline.filter { $0.active == ["twice"] }.map(\.start) == [Self.utc("2026-10-25T00:00:00Z"), Self.utc("2026-10-25T01:00:00Z")])
    #expect(timeline.filter { $0.active == ["twice"] }.map(\.end) == [Self.utc("2026-10-25T00:30:00Z"), Self.utc("2026-10-25T01:30:00Z")])
  }

  /// The next change, found from one boundary to the next, is the same as looking at every minute, around every change of the
  /// clocks of time zones that change them by an hour, by half an hour, at midnight, or never.
  @Test(arguments: ["Europe/Berlin", "America/New_York", "Australia/Lord_Howe", "America/Havana", "Asia/Tehran", "Pacific/Chatham"])
  func findsEveryChangeThatEveryMinuteShows(zone: String) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    let plans = Self.plans + [
      TimePlan(id: "midnight", days: [1, 3, 5, 7], start: 0, end: 90, action: .limits(download: 2_000_000, upload: nil)),
      TimePlan(id: "late", days: [1, 2], start: 22 * 60 + 45, end: 2 * 60 + 15, action: .pause, categories: ["music"]),
    ]
    var windows = [(Self.utc("2026-01-05T00:00:00Z"), 3 * 86_400.0)]
    var moment = Self.utc("2026-01-01T00:00:00Z")
    for _ in 0..<2 {
      guard let change = calendar.timeZone.nextDaylightSavingTimeTransition(after: moment) else { break }
      windows.append((change.addingTimeInterval(-2 * 86_400), 4 * 86_400))
      moment = change
    }
    for (start, length) in windows {
      let end = start.addingTimeInterval(length)
      var changes: [Date] = []
      var before = TimePlans.active(plans, at: start, calendar: calendar)
      for minute in 1..<Int(length / 60) {
        let at = start.addingTimeInterval(TimeInterval(minute * 60))
        let now = TimePlans.active(plans, at: at, calendar: calendar)
        if now != before { changes.append(at) }
        before = now
      }
      let timeline = TimePlans.timeline(of: plans, from: start, to: end, calendar: calendar)
      #expect(Array(timeline.map(\.start).dropFirst()) == changes, "\(zone) from \(start)")
      #expect(zip(timeline, timeline.dropFirst()).allSatisfy { $0.end == $1.start && $0.active != $1.active })
    }
  }

  @Test func nothingChangesWithoutPlans() {
    #expect(TimePlans.nextChange(of: [], after: Self.weekStart, calendar: Self.berlin) == nil)
    #expect(TimePlans.nextChange(of: [Self.off], after: Self.weekStart, calendar: Self.berlin) == nil)
    #expect(TimePlans.timeline(of: [], from: Self.weekStart, to: Self.weekEnd, calendar: Self.berlin) == [PlanSpan(start: Self.weekStart, end: Self.weekEnd, active: [])])
  }

  @Test func plansThatCantBeReadAreLeftOut() throws {
    let json = """
      {"version": 7, "plans": [
        {"id": "a", "days": [0, 8, -1, 3, 3], "start": -50, "end": 99999, "action": {"kind": "pause"}},
        {"id": "b", "days": [2], "start": 60, "end": 120, "action": {"kind": "somethingNew"}},
        {"id": "c", "days": [2], "start": 60, "end": 120},
        {"id": "d", "days": [4], "start": 0, "end": 60, "action": {"kind": "limits", "download": -5}},
        "not a plan", 42, null
      ], "slow": {"isEnabled": "yes", "patience": -3}, "seedingOrder": "random", "conditions": {"mobileData": {"kind": "weird"}}}
      """
    let rules = try JSONDecoder().decode(QueueRules.self, from: Data(json.utf8)).tidied
    #expect(rules.plans.map(\.id) == ["a", "d"])
    #expect(rules.plans[0].days == [3] && rules.plans[0].start == 0 && rules.plans[0].end == 1440)
    #expect(rules.plans[1].action == .limits(download: 1024, upload: nil))
    #expect(rules.slow == SlowTransfers(isEnabled: false, patience: 10))
    #expect(rules.seedingOrder == .queue)
    // A rule about mobile data that this version doesn't know uses none, which is the safe choice.
    #expect(rules.conditions.mobileData == .never)
    // As many plans as anyone could want, and not more.
    let many = "{\"plans\": [" + (0..<5_000).map { "{\"id\": \"\($0)\", \"days\": [1], \"start\": 0, \"end\": 60, \"action\": {\"kind\": \"pause\"}}" }.joined(separator: ",") + "]}"
    #expect(try JSONDecoder().decode(QueueRules.self, from: Data(many.utf8)).plans.count == QueueRules.maximumPlans)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(QueueRules.self, from: Data("[1, 2]".utf8)) }
    // What's written is read back the same.
    var original = QueueRules()
    original.plans = Self.plans
    original.seedingOrder = .need
    original.conditions.mobileData = .limited(bytes: 5 << 30, resetDay: 14)
    original.conditions.heat = .never
    original.conditions.onlyNetworks = ["Home"]
    #expect(try JSONDecoder().decode(QueueRules.self, from: JSONEncoder().encode(original)) == original)
  }
}
