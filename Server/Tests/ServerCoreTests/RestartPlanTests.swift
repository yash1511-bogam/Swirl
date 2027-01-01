import Foundation
import Testing

@testable import ServerCore

/// What the server does when a person's engine ended by itself: it starts it again later and later, starts over once it
/// ran long, and gives up on what trying again can't mend.
@Suite("Starting engines again", .timeLimit(.minutes(1)))
struct RestartPlanTests {
  /// One second, then twice as long each time, at most a minute, however often it ended.
  @Test func waitsLongerEachTime() {
    let waits = (0..<10).compactMap { RestartPlan.wait(code: 1, uptime: .seconds(5), restarts: $0) }
    #expect(waits == [1, 2, 4, 8, 16, 32, 60, 60, 60, 60].map { Duration.seconds($0) })
    #expect(RestartPlan.wait(code: 1, uptime: .seconds(5), restarts: 1_000_000) == .seconds(60))
    // A count that can't be is the first time, not a shift into nonsense.
    #expect(RestartPlan.wait(code: 1, uptime: nil, restarts: -3) == .seconds(1))
  }

  /// An engine that ran for more than ten minutes before it ended is started again as if it had ended for the first time.
  @Test func startsOverAfterALongRun() {
    #expect(RestartPlan.wait(code: 1, uptime: .seconds(601), restarts: 9) == .seconds(1))
    #expect(RestartPlan.wait(code: 1, uptime: .seconds(600), restarts: 9) == .seconds(60))
    #expect(RestartPlan.wait(code: 1, uptime: nil, restarts: 2) == .seconds(4))
  }

  /// Settings the engine refused (78) and a start message it couldn't read (64) stay so: it isn't started again, however
  /// long it ran. Everything else is, also a crash (128 and the signal) and a folder that can't be made yet (73).
  @Test func givesUpOnlyOnWhatDoesntMend() {
    for code: Int32 in [64, 78] {
      #expect(RestartPlan.wait(code: code, uptime: nil, restarts: 0) == nil)
      #expect(RestartPlan.wait(code: code, uptime: .seconds(86_400), restarts: 0) == nil)
    }
    for code: Int32 in [0, 1, 70, 71, 73, 75, 77, 128 + 9, 128 + 11, 128 + 15, 255] {
      #expect(RestartPlan.wait(code: code, uptime: .seconds(1), restarts: 0) == .seconds(1), "code \(code)")
    }
  }
}
