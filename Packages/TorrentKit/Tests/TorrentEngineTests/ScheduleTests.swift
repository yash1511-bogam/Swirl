import Foundation
import Testing
@testable import TorrentEngine

/// A time plan with the alternative limits does what the one schedule before time plans did, and reports when it takes
/// effect, so the app can show it.
@Suite("Speed schedule", .timeLimit(.minutes(1)))
struct ScheduleTests {
  private let allDay = [TimePlan(days: Set(1...7), start: 0, end: 24 * 60, action: .alternativeSpeeds)]
  private let never = [TimePlan(days: [], start: 0, end: 24 * 60, action: .alternativeSpeeds)]

  private func waitForSchedule(_ session: TorrentSession, active: Bool) async -> Bool {
    for await update in await session.updates()
    where update.statistics.isScheduleActive == active && update.statistics.alternativeSpeedsActive == active {
      return true
    }
    return false
  }

  @Test func turnsAlternativeSpeedsOnAndOff() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "SwirlSchedule-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    var configuration = SessionConfiguration(downloadDirectory: root)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.queue.plans = allDay
    let session = TorrentSession(configuration: configuration, databaseURL: root.appending(path: "library.sqlite"))
    await session.start()

    #expect(await waitForSchedule(session, active: true))

    // Editing the schedule applies right away rather than at the next periodic check.
    configuration.alternativeSpeedsEnabled = true
    configuration.queue.plans = never
    await session.updateConfiguration(configuration)
    #expect(await waitForSchedule(session, active: false))

    // Turning the schedule off and on again starts it afresh.
    configuration.alternativeSpeedsEnabled = false
    configuration.queue.plans = []
    await session.updateConfiguration(configuration)
    configuration.queue.plans = allDay
    await session.updateConfiguration(configuration)
    #expect(await waitForSchedule(session, active: true))
    await session.shutdown()
  }

  @Test func oldSchedulesApplyAtTheSameMinutes() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let schedules = [
      SpeedSchedule(), SpeedSchedule(start: 22 * 60, end: 6 * 60, days: [2, 3, 4, 5, 6]), SpeedSchedule(start: 23 * 60, end: 7 * 60, days: Set(1...7)),
      SpeedSchedule(start: 20 * 60, end: 0, days: [1, 7]), SpeedSchedule(start: 600, end: 600, days: [3]), SpeedSchedule(start: 0, end: 1440, days: [4]),
      SpeedSchedule(start: 90, end: 60, days: [1]), SpeedSchedule(start: 480, end: 1020, days: []), SpeedSchedule(start: 1, end: 0, days: [2, 4, 6]),
    ]
    // A week from a Sunday at midnight, every minute of it.
    let sunday = calendar.date(from: DateComponents(year: 2026, month: 1, day: 4))!
    var differences: [String] = []
    for schedule in schedules {
      for enabled in [true, false] {
        let plans = TimePlans.converting(schedule, isEnabled: enabled)
        #expect(plans.allSatisfy { $0.action == .alternativeSpeeds && $0.categories.isEmpty && $0.isEnabled == enabled })
        for minute in 0..<(7 * 24 * 60) {
          let moment = sunday.addingTimeInterval(TimeInterval(minute * 60))
          let isOn = TimePlans.effect(of: plans, at: moment, calendar: calendar).alternativeSpeeds
          if isOn != (enabled && schedule.isActive(at: moment, calendar: calendar)) { differences.append("\(schedule) at minute \(minute)") }
        }
      }
    }
    #expect(differences.isEmpty, "\(differences.prefix(5))")
    // A schedule past midnight on some days only becomes two plans, and one on every day stays one.
    #expect(TimePlans.converting(schedules[1], isEnabled: true).map { [$0.start, $0.end] } == [[22 * 60, 1440], [0, 6 * 60]])
    #expect(TimePlans.converting(schedules[2], isEnabled: true).count == 1)
    #expect(TimePlans.converting(schedules[4], isEnabled: true).isEmpty)
  }
}
