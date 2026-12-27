import XCTest

/// Swirl outside the app: in the Dynamic Island, on the Lock Screen and on the Home Screen.
@MainActor
final class SystemTests: XCTestCase {
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  override func setUp() async throws { continueAfterFailure = false }

  private func launch() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-demo", "-store", "-AppleLanguages", "(en)", "-haptics", "NO"]
    app.launch()
    return app
  }

  private func picture(_ name: String) {
    let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/ios/system").standardized
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appending(path: name + ".png"))
  }

  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { springboard.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }

  func testLiveActivity() {
    let app = launch()
    XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 20))
    sleep(3)
    XCUIDevice.shared.press(.home)
    sleep(3)
    picture("island-compact")
    point(0.5, 0.03).press(forDuration: 1.2)
    sleep(2)
    picture("island-expanded")
    point(0.5, 0.7).tap()
    sleep(1)
    // Notification Center looks like the Lock Screen and has the same activities.
    point(0.2, 0.0).press(forDuration: 0.05, thenDragTo: point(0.2, 0.8))
    sleep(3)
    picture("lock-screen")
    let allow = springboard.buttons["Allow"].firstMatch
    if allow.exists {
      picture("lock-screen-asks")
      allow.tap()
      sleep(2)
      picture("lock-screen")
    }
  }

  func testWidgets() {
    _ = launch()
    sleep(3)
    XCUIDevice.shared.press(.home)
    sleep(2)
    point(0.5, 0.72).press(forDuration: 1.8)
    let edit = springboard.buttons["Edit"].firstMatch
    guard edit.waitForExistence(timeout: 6) else { return picture("home-without-edit") }
    edit.tap()
    let add = springboard.buttons["Add Widget"].firstMatch
    XCTAssertTrue(add.waitForExistence(timeout: 6))
    add.tap()
    let search = springboard.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 10))
    search.tap()
    search.typeText("Swirl")
    sleep(3)
    picture("widget-search")
    let result = springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Swirl'")).allElementsBoundByIndex.last
    result?.tap()
    sleep(3)
    for size in ["small", "medium", "large"] {
      picture("widget-\(size)")
      point(0.8, 0.62).press(forDuration: 0.02, thenDragTo: point(0.05, 0.62), withVelocity: 1600, thenHoldForDuration: 0)
      sleep(2)
    }
    let place = springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).firstMatch
    if place.exists {
      place.tap()
      sleep(2)
      springboard.buttons["Done"].firstMatch.tap()
      sleep(3)
      picture("widget-home")
    }
  }
}
