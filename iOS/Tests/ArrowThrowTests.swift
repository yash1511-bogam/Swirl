import XCTest
@testable import Swirl

/// The arrow of the first screen moves like a thing with weight. The Android app has the same tests, in WelcomeTest.kt.
@MainActor
final class ArrowThrowTests: XCTestCase {
  private func arrow() -> ArrowThrow {
    let arrow = ArrowThrow()
    arrow.height = 1_000
    arrow.drop()
    return arrow
  }

  private func run(_ arrow: ArrowThrow, _ seconds: Double, rate: Double = 120, each: () -> Void = {}) {
    for _ in 0..<Int(seconds * rate) {
      arrow.advance(1 / rate)
      each()
    }
  }

  func testItComesToRest() {
    let arrow = arrow()
    XCTAssertFalse(arrow.hasLanded)
    run(arrow, 1.1)
    XCTAssertTrue(arrow.hasLanded)
    XCTAssertEqual(arrow.y, 0, accuracy: 3)
  }

  func testItNeverJumps() {
    let arrow = arrow()
    run(arrow, 3)
    var last = arrow.y, most: CGFloat = 0
    let note = {
      most = max(most, abs(arrow.y - last))
      last = arrow.y
    }
    // Taken in the middle of a breath, moved a little, and let go.
    arrow.take()
    run(arrow, 0.05, each: note)
    arrow.move(20)
    run(arrow, 0.02)
    last = arrow.y
    XCTAssertFalse(arrow.release(speed: 0))
    run(arrow, 1, each: note)
    XCTAssertLessThan(most, 6)
  }

  func testAFlickIsEnoughAndAShortPullIsNot() {
    func pulled(_ pull: CGFloat, speed: CGFloat) -> Bool {
      let arrow = arrow()
      run(arrow, 2)
      arrow.take()
      arrow.move(pull)
      return arrow.release(speed: speed)
    }
    XCTAssertFalse(pulled(60, speed: 0))
    XCTAssertTrue(pulled(200, speed: 0))
    XCTAssertTrue(pulled(40, speed: 1_500))
    XCTAssertFalse(pulled(200, speed: -1_500))
  }

  func testItFallsFasterAndFaster() {
    let arrow = arrow()
    run(arrow, 2)
    arrow.toss()
    XCTAssertTrue(arrow.isFalling)
    run(arrow, 0.15)
    var last = arrow.speed
    run(arrow, 0.4) {
      XCTAssertGreaterThan(arrow.speed, last)
      last = arrow.speed
    }
    XCTAssertTrue(arrow.pours)
  }

  func testEveryFrameRateFeelsTheSame() {
    let places = [60.0, 90, 120].map { rate in
      let arrow = arrow()
      run(arrow, 2, rate: rate)
      arrow.toss()
      run(arrow, 0.4, rate: rate)
      return arrow.y
    }
    XCTAssertLessThan(places.max()! - places.min()!, 40)
  }
}
