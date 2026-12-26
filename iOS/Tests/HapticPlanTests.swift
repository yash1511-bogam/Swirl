import XCTest
@testable import Swirl

/// What's felt and what isn't. The simulator can't vibrate, so this is where haptics are tested.
final class HapticPlanTests: XCTestCase {
  func testEveryMomentHasItsKind() {
    XCTAssertEqual(HapticMoment.allCases.filter { $0.kind == .controls }, [.tick])
    XCTAssertEqual(HapticMoment.allCases.filter { $0.kind == .gestures }, [.arm, .disarm, .lift, .shift, .land])
    XCTAssertEqual(HapticMoment.allCases.filter { $0.kind == .results }, [.success, .failure, .warning])
  }

  func testNothingWhenOff() {
    var plan = HapticPlan(isOn: false)
    for moment in HapticMoment.allCases { XCTAssertEqual(plan.decide(moment, at: 0, isInFront: true), .nothing) }
  }

  func testAKindThatIsOffIsQuietAndTheOthersAreNot() {
    var plan = HapticPlan(kinds: [.controls, .results])
    XCTAssertEqual(plan.decide(.lift, at: 0, isInFront: true), .nothing)
    XCTAssertEqual(plan.decide(.tick, at: 0, isInFront: true), .now)
    XCTAssertEqual(plan.decide(.success, at: 0, isInFront: true), .gather(until: HapticPlan.gathering))
  }

  func testNothingInTheBackground() {
    var plan = HapticPlan()
    for moment in HapticMoment.allCases { XCTAssertEqual(plan.decide(moment, at: 0, isInFront: false), .nothing) }
  }

  func testLeavingTheAppBeforeAResultIsFelt() {
    var plan = HapticPlan()
    _ = plan.decide(.success, at: 0, isInFront: true)
    XCTAssertNil(plan.result(at: 0.08, isInFront: false))
    XCTAssertNil(plan.result(at: 0.2, isInFront: true), "It isn't kept for later")
  }

  func testStrengthScalesAndNeverPassesTheMost() {
    XCTAssertEqual(HapticStrength.standard.scaled(0.6), 0.6)
    XCTAssertLessThan(HapticStrength.subtle.scaled(0.6), 0.6)
    XCTAssertGreaterThan(HapticStrength.strong.scaled(0.6), 0.6)
    XCTAssertEqual(HapticStrength.strong.scaled(0.9), 1)
  }

  func testDownloadsThatFinishTogetherAreFeltOnce() {
    var plan = HapticPlan()
    XCTAssertEqual(plan.decide(.success, at: 10, isInFront: true), .gather(until: 10 + HapticPlan.gathering))
    XCTAssertEqual(plan.decide(.success, at: 10.02, isInFront: true), .nothing)
    XCTAssertEqual(plan.decide(.success, at: 10.04, isInFront: true), .nothing)
    XCTAssertEqual(plan.result(at: 10.08, isInFront: true), .success)
    XCTAssertEqual(plan.decide(.success, at: 10.6, isInFront: true), .nothing, "Still the same moment")
    XCTAssertNotEqual(plan.decide(.success, at: 12, isInFront: true), .nothing, "A new one is felt")
  }

  func testAFailureIsNeverHiddenBehindASuccess() {
    var plan = HapticPlan()
    _ = plan.decide(.success, at: 0, isInFront: true)
    _ = plan.decide(.failure, at: 0.03, isInFront: true)
    _ = plan.decide(.warning, at: 0.05, isInFront: true)
    XCTAssertEqual(plan.result(at: 0.08, isInFront: true), .failure)

    var later = HapticPlan()
    _ = later.decide(.success, at: 0, isInFront: true)
    _ = later.result(at: 0.08, isInFront: true)
    XCTAssertNotEqual(later.decide(.failure, at: 0.4, isInFront: true), .nothing)
  }

  func testFastTicksDoNotBlurIntoABuzz() {
    var plan = HapticPlan()
    let felt = stride(from: 0.0, to: 1, by: 0.01).filter { plan.decide(.tick, at: $0, isInFront: true) == .now }
    XCTAssertLessThanOrEqual(felt.count, Int(1 / HapticPlan.tickGap) + 1)
    XCTAssertGreaterThan(felt.count, 15)
  }

  func testGesturesAreNeverHeldBack() {
    var plan = HapticPlan()
    XCTAssertEqual(plan.decide(.arm, at: 0, isInFront: true), .now)
    XCTAssertEqual(plan.decide(.disarm, at: 0.01, isInFront: true), .now)
    XCTAssertEqual(plan.decide(.arm, at: 0.02, isInFront: true), .now)
  }
}
