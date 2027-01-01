import XCTest

/// Real touches on the simulator, with sample data only. Pictures of each step go to `build/screens/ios/gestures`.
@MainActor
final class GestureTests: XCTestCase {
  private var app: XCUIApplication!

  override func setUp() async throws { continueAfterFailure = false }

  private func launch(_ arguments: String...) {
    let ready = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/ios/gestures-ready").standardized
    try? FileManager.default.createDirectory(at: ready.deletingLastPathComponent(), withIntermediateDirectories: true)
    app = XCUIApplication()
    app.launchArguments = ["-demo", "-ready", ready.path, "-AppleLanguages", "(en)", "-haptics", "NO"] + arguments
    // The app says when it shows the sample. The first start after it was installed can be one of the system's, without the arguments.
    for _ in 0..<3 {
      try? FileManager.default.removeItem(at: ready)
      // A widget that the system starts while the app is still being installed ends at once, which counts as a crash.
      let often = XCTExpectedFailure.Options()
      often.isStrict = false
      XCTExpectFailure("Right after it was installed, the system can be starting the app itself", options: often) { app.launch() }
      for _ in 0..<20 {
        if FileManager.default.fileExists(atPath: ready.path) { return fillScreen() }
        sleep(1)
      }
    }
    XCTFail("The sample doesn't show")
  }

  /// On an iPad, an app can be in a window that's smaller than the display, and stays so. Tapping its top edge twice fills it.
  private func fillScreen() {
    guard UIDevice.current.userInterfaceIdiom == .pad else { return }
    let whole = XCUIApplication(bundleIdentifier: "com.apple.springboard").frame
    for _ in 0..<2 where window.frame.width < whole.width - 1 {
      point(0.5, 0.006).doubleTap()
      sleep(2)
    }
    XCTAssertEqual(window.frame.width, whole.width, accuracy: 1, "The window doesn't fill the iPad")
  }

  /// Saves what's on screen, where it can be looked at afterwards.
  private func picture(_ name: String) {
    let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/ios/gestures").standardized
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appending(path: name + ".png"))
  }

  /// Places are measured in the window. On the inner display of an iPhone Duo, touches measured in the app itself never arrive.
  private var window: XCUIElement { app.windows.firstMatch }
  private func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { window.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
  private func element(_ label: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
  private func card(_ name: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch }
  private func expect(_ element: XCUIElement, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(element.waitForExistence(timeout: 12), message, file: file, line: line)
  }

  /// Where something is now. An element's own coordinate would move along when it opens.
  private func middle(of element: XCUIElement) -> XCUICoordinate {
    let frame = element.frame
    return at(frame.midX, frame.midY)
  }

  private func title(_ text: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR identifier == %@", text, text)).firstMatch
  }

  // MARK: Rows

  func testSwipeAcrossDoesTheFirstAction() {
    launch("-swipeRight", "copyMagnetLink")
    let ubuntu = card("Ubuntu")
    expect(ubuntu, "The sample transfers are shown")
    let start = ubuntu.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
    start.press(forDuration: 0.03, thenDragTo: ubuntu.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)), withVelocity: 600, thenHoldForDuration: 0.25)
    expect(element("Magnet link copied"), "Swiping all the way copies the link")
    picture("swipe-all-the-way")
  }

  func testShortSwipeShowsButtonsAndRemoveAsks() {
    launch()
    let ubuntu = card("Ubuntu")
    expect(ubuntu, "The sample transfers are shown")
    let place = ubuntu.frame
    // As far as on a phone. All the way across, it would do the first action.
    let far = min(place.width * 0.45, 170)
    at(place.maxX - 40, place.midY).press(forDuration: 0.03, thenDragTo: at(place.maxX - 40 - far, place.midY), withVelocity: 300, thenHoldForDuration: 0.3)
    sleep(1)
    picture("swipe-buttons")
    // Remove is the outermost button.
    at(place.maxX - 40, place.midY).tap()
    expect(app.buttons["Remove and Delete Data"], "Remove asks first")
    picture("remove-asks")
  }

  func testScrollingStillWorksOverTheRows() {
    launch()
    expect(card("Ubuntu"), "The sample transfers are shown")
    point(0.5, 0.7).press(forDuration: 0.02, thenDragTo: point(0.52, 0.2), withVelocity: 1500, thenHoldForDuration: 0)
    expect(card("Big Buck Bunny"), "The list scrolls")
    for _ in 0..<4 { app.swipeUp(velocity: .fast) }
    sleep(1)
    picture("scrolled-to-the-end")
    XCTAssertTrue(card("OpenStreetMap").isHittable, "The last one can be reached")
  }

  // MARK: The queue

  func testDraggingChangesTheQueue() {
    launch()
    expect(app.buttons["More"], "The menu is there")
    app.buttons["More"].tap()
    expect(app.buttons["Change Queue Order"], "The queue can be changed")
    app.buttons["Change Queue Order"].tap()
    let first = card("Ubuntu"), second = card("Blender Studio")
    expect(first, "Rows with handles")
    sleep(1)
    XCTAssertLessThan(first.frame.minY, second.frame.minY)
    let handle = first.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5))
    handle.press(forDuration: 0.2, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: 165)), withVelocity: 200, thenHoldForDuration: 0.4)
    sleep(1)
    picture("queue-dragged")
    XCTAssertGreaterThan(first.frame.minY, second.frame.minY, "Ubuntu moved below Blender Studio")
  }

  // MARK: The + button

  func testHoldingPlusAndSlidingChooses() {
    launch()
    expect(card("Ubuntu"), "The sample transfers are shown")
    let plus = app.buttons["Add Transfer"].firstMatch
    expect(plus, "The + button is there")
    let middle = middle(of: plus)
    // Add Magnet Link is the second of six rows, 52 points each, above the button.
    middle.press(forDuration: 1.5, thenDragTo: middle.withOffset(CGVector(dx: -90, dy: -266)), withVelocity: 350, thenHoldForDuration: 1.5)
    expect(app.navigationBars["Add Magnet Link"], "Letting go on Add Magnet Link opens it")
    picture("plus-slide")
  }

  func testTappingPlusOpensIt() {
    launch()
    expect(card("Ubuntu"), "The sample transfers are shown")
    let middle = middle(of: app.buttons["Add Transfer"].firstMatch)
    middle.tap()
    expect(app.buttons["Create Torrent…"].firstMatch, "The choices are there")
    sleep(1)
    picture("plus-open")
    middle.withOffset(CGVector(dx: -90, dy: -58)).tap()
    expect(app.navigationBars["Create Torrent"], "The last row creates a torrent")
  }

  // MARK: Pages

  func testDetailOpensPagesAndClosesWithTheFinger() {
    launch()
    let ubuntu = card("Ubuntu")
    expect(ubuntu, "The sample transfers are shown")
    ubuntu.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.25)).tap()
    let general = app.buttons["General"], files = app.buttons["Files"]
    expect(general, "The detail page opens")
    XCTAssertTrue(general.isSelected)
    sleep(1)
    // On an iPad, the page is beside the list.
    let end = UIDevice.current.userInterfaceIdiom == .pad ? 0.7 : 0.1
    // Not on the strip with the buttons of a closed iPhone Duo.
    point(end == 0.1 ? 0.7 : 0.95, 0.65).press(forDuration: 0.02, thenDragTo: point(end, 0.65), withVelocity: 900, thenHoldForDuration: 0)
    sleep(1)
    XCTAssertTrue(files.isSelected, "Swiping goes to the next part")
    picture("detail-swiped")
    app.buttons["Activity"].tap()
    sleep(1)
    XCTAssertTrue(app.buttons["Activity"].isSelected, "The bar goes to any part")
    picture("detail-activity")
    app.buttons["General"].tap()
    sleep(1)
    point(0.5, 0.18).press(forDuration: 0.02, thenDragTo: point(0.5, 0.85), withVelocity: 1200, thenHoldForDuration: 0)
    sleep(1)
    picture("detail-pulled")
    expect(card("Blender Studio"), "Pulling the page down puts it back")
  }

  func testCapsuleOpensTheOverview() {
    launch()
    // What's moving all together. How many transfers that are is only there when there's room for it.
    let capsule = app.buttons.matching(NSPredicate(format: "label CONTAINS 'remaining' AND label CONTAINS '48%'")).firstMatch
    expect(capsule, "The capsule shows what's moving")
    capsule.tap()
    expect(app.switches["Alternative Speed Limits"].firstMatch, "It opens the overview")
    sleep(1)
    picture("overview-opened")
    point(0.5, 0.25).press(forDuration: 0.02, thenDragTo: point(0.5, 0.9), withVelocity: 1300, thenHoldForDuration: 0)
    sleep(1)
    XCTAssertTrue(app.buttons["Close"].firstMatch.waitForNonExistence(timeout: 12), "Pulling it down closes it")
    XCTAssertTrue(card("Ubuntu").isHittable, "The list is back")
  }

  func testChoosingSeveral() {
    launch("-screen", "select")
    sleep(4)
    picture("selecting-three")
    expect(title("3 selected"), "Three are chosen")
    card("Blender Studio").tap()
    expect(title("4 selected"), "Tapping chooses another")
    picture("selecting")
    app.buttons["Done"].firstMatch.tap()
    expect(app.buttons["Add Transfer"].firstMatch, "Done ends choosing")
  }

  // MARK: Welcome

  func testFlickingTheArrowStartsTheWelcome() {
    launch("-screen", "welcome", "-film", "-patient")
    sleep(3)
    picture("welcome-arrow")
    point(0.5, 0.5).press(forDuration: 0.05, thenDragTo: point(0.5, 0.75), withVelocity: 1800, thenHoldForDuration: 0)
    sleep(2)
    picture("welcome-pouring")
    XCTAssertTrue(app.buttons["Get Started"].waitForExistence(timeout: 90), "The film ends with Get Started")
    picture("welcome-written")
    app.buttons["Get Started"].tap()
    expect(app.buttons["Continue"], "The setup follows")
    sleep(1)
    picture("welcome-setup")
    for step in 1...4 {
      app.buttons["Continue"].tap()
      sleep(1)
      picture("welcome-setup-\(step)")
    }
    expect(app.buttons["Start Using Swirl"], "The last card finishes")
  }

  /// A finger on a card's own control moves that, never the card.
  func testControlsOnTheCardsDontMoveThem() {
    launch("-screen", "welcome", "-setup")
    expect(app.buttons["Continue"], "The setup is there")
    let haptics = app.switches["Haptics"], background = app.switches["Continue in the background"]
    // The cards below are there too, but no finger reaches them.
    for _ in 0..<5 where !(haptics.exists && haptics.isHittable) {
      if background.exists, background.isHittable {
        slide(background, from: 0.95, to: 0.2)
        slide(background, from: 0.8, to: 1.0)
        XCTAssertTrue(background.isHittable, "Sliding a switch doesn't move its card")
      }
      app.buttons["Continue"].tap()
      sleep(1)
    }
    XCTAssertTrue(haptics.isHittable, "The card with the haptics is on top")
    picture("setup-haptics-before")
    // The track is just above the switch: on its knob, beside it, and quickly from end to end.
    let track = haptics.frame, y = track.minY - 36
    // Each ends at another notch than the one before.
    let slides: [(CGFloat, CGFloat, XCUIGestureVelocity)] = [(0.5, 0.95, .slow), (0.2, 0.7, .default), (0.9, 0.05, .fast), (0.05, 0.6, .fast)]
    let strip = CGRect(x: track.minX, y: y - 24, width: track.width, height: 48)
    for (start, end, speed) in slides {
      let before = look(strip)
      at(track.minX + track.width * start, y).press(forDuration: 0.05, thenDragTo: at(track.minX + track.width * end, y), withVelocity: speed, thenHoldForDuration: 0.1)
      sleep(1)
      XCTAssertTrue(haptics.isHittable, "The slider moves, not the card: from \(start) to \(end)")
      XCTAssertNotEqual(look(strip), before, "The slider follows the finger: from \(start) to \(end)")
    }
    // Fingers miss a little: just above the track, between it and the switch, and beside its ends.
    for (start, end, down) in [(0.3, 0.9, -34), (0.8, 0.1, 30), (-0.03, 0.8, 0), (1.03, 0.1, 0)] as [(CGFloat, CGFloat, CGFloat)] {
      at(track.minX + track.width * start, y + down).press(forDuration: 0.05, thenDragTo: at(track.minX + track.width * end, y + down), withVelocity: .fast, thenHoldForDuration: 0)
      sleep(1)
      XCTAssertTrue(haptics.isHittable, "Missing the slider a little doesn't move the card: from \(start), \(down) below it")
    }
    slide(haptics, from: 0.95, to: 0.4)
    sleep(1)
    XCTAssertTrue(haptics.isHittable, "Sliding the switch doesn't move the card")
    picture("setup-haptics-after")
    // Everywhere else the card still moves.
    at(track.midX, y - 90).press(forDuration: 0.05, thenDragTo: at(track.maxX + 20, y - 90), withVelocity: .fast, thenHoldForDuration: 0)
    sleep(2)
    XCTAssertFalse(haptics.isHittable, "The card itself can still be pushed away")
    picture("setup-haptics-pushed")
  }

  private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)) }

  /// What a part of the window looks like now, to see that something in it moved.
  private func look(_ area: CGRect) -> Data? {
    let image = window.screenshot().image, scale = image.size.width / max(window.frame.width, 1)
    return UIGraphicsImageRenderer(size: area.size).image { _ in
      image.draw(in: CGRect(x: -area.minX, y: -area.minY, width: image.size.width / scale, height: image.size.height / scale))
    }.pngData()
  }

  private func slide(_ element: XCUIElement, from start: CGFloat, to end: CGFloat) {
    let frame = element.frame
    at(frame.minX + frame.width * start, frame.midY).press(forDuration: 0.05, thenDragTo: at(frame.minX + frame.width * end, frame.midY), withVelocity: .default, thenHoldForDuration: 0.1)
  }

  // MARK: Player

  func testPlayerGestures() throws {
    let video = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/test.mp4").standardized
    guard FileManager.default.fileExists(atPath: video.path) else { throw XCTSkip("There's no test video") }
    launch("-screen", "player", "-file", video.path)
    expect(app.buttons["Pause"].firstMatch, "It plays")
    picture("player")
    point(0.88, 0.5).doubleTap()
    usleep(300_000)
    picture("player-skip")
    sleep(1)
    point(0.3, 0.6).press(forDuration: 0.05, thenDragTo: point(0.7, 0.6), withVelocity: 200, thenHoldForDuration: 0.5)
    picture("player-scrubbed")
    point(0.5, 0.3).press(forDuration: 0.02, thenDragTo: point(0.5, 0.95), withVelocity: 1500, thenHoldForDuration: 0)
    expect(card("Ubuntu"), "Pulling the player down closes it")
    XCTAssertTrue(card("Ubuntu").isHittable)
  }
}
