import XCTest

/// Swirl outside the app: in the Dynamic Island, on the Lock Screen and on the Home Screen.
@MainActor
final class SystemTests: XCTestCase {
  private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

  /// The store's pictures of an iPad have it on its side.
  override func setUp() async throws {
    continueAfterFailure = false
    if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
  }

  override func tearDown() async throws {
    // The Home Screen with the widgets is photographed once more afterwards, without the test runner on the device.
    if ProcessInfo.processInfo.environment["SWIRL_WIDGETS"] == nil { XCUIDevice.shared.orientation = .portrait }
  }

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
    // The first start after it was installed takes much longer.
    XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 90))
    turnForStore()
    // iOS only starts an activity for an app in front, and right after the device was set up it takes its time.
    sleep(12)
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
    let allow = springboard.buttons["Allow"].firstMatch
    if allow.waitForExistence(timeout: 5) {
      picture("lock-screen-asks")
      allow.tap()
    }
    clearNotifications()
    // The system draws it with the widgets' extension, which takes a while to start the first time.
    let card = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Ubuntu' OR label CONTAINS 'Pause All'")).firstMatch
    // Widgets behind it say the same, but can't be tapped.
    let isShown = card.waitForExistence(timeout: 60) && card.isHittable
    // Below an app's first few, iOS asks whether there may be more.
    let always = springboard.buttons["Always Allow"].firstMatch
    if always.waitForExistence(timeout: 3) { always.tap() }
    sleep(3)
    picture("lock-screen")
    XCTAssertTrue(isShown, "The transfer isn't on the Lock Screen")
    XCTAssertFalse(always.exists, "iOS still asks about Live Activities")
  }

  /// The iPad lies on its side in its pictures for the App Store.
  private func turnForStore() {
    guard UIDevice.current.userInterfaceIdiom == .pad else { return }
    XCUIDevice.shared.orientation = .landscapeLeft
    sleep(3)
  }

  /// Older ones would be below the activity. The button asks once more before it does anything.
  private func clearNotifications() {
    for _ in 0..<2 {
      let clear = springboard.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'clear'")).firstMatch
      guard clear.waitForExistence(timeout: 3) else { return }
      clear.tap()
      sleep(1)
    }
  }

  /// Adds the widgets in the sizes of TEST_RUNNER_SWIRL_WIDGETS, the last one on top, and takes a picture of the Home Screen. Those for
  /// the stores (`small,medium,large`) are dark, like the pages beside them.
  func testWidgets() {
    let chosen = ProcessInfo.processInfo.environment["SWIRL_WIDGETS"]
    if chosen != nil, ProcessInfo.processInfo.environment["SWIRL_LIGHT"] == nil { XCUIDevice.shared.appearance = .dark }
    let sizes = (chosen ?? "large").split(separator: ",").map(String.init)
    let app = launch()
    XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 90))
    if chosen != nil { turnForStore() }
    sleep(3)
    XCUIDevice.shared.press(.home)
    sleep(2)
    hideRunner()
    // They stay where they are until the app is removed.
    if !springboard.staticTexts["Seeding"].firstMatch.waitForExistence(timeout: 5) { for size in sizes { addWidget(size) } }
    // They're filled in by the widgets' extension. Ones that were added before the app wrote anything get it when it's in front again.
    let shown = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Ubuntu'")).firstMatch
    if !shown.waitForExistence(timeout: 30) {
      app.launch()
      sleep(8)
      XCUIDevice.shared.press(.home)
    }
    let isShown = shown.waitForExistence(timeout: 60)
    if chosen != nil {
      // Adding them takes minutes, in which they've moved on. The app says once more how things are, and the last one gets time to be drawn.
      app.launch()
      sleep(8)
      XCUIDevice.shared.press(.home)
      sleep(45)
    }
    sleep(3)
    picture("widget-home")
    XCTAssertTrue(isShown, "The widgets are empty")
    XCTAssertFalse(runnerIcon.exists && runnerIcon.isHittable, "The test runner's icon is in the picture")
  }

  private var runnerIcon: XCUIElement { springboard.icons.matching(NSPredicate(format: "label CONTAINS 'Runner' OR label CONTAINS 'UI Tests'")).firstMatch }

  /// Moves the test runner's icon to the App Library, since it doesn't belong in a picture.
  private func hideRunner() {
    guard runnerIcon.exists, runnerIcon.isHittable else { return }
    runnerIcon.press(forDuration: 1.4)
    let remove = springboard.buttons["Remove App"].firstMatch
    guard remove.waitForExistence(timeout: 6) else { return picture("runner-menu") }
    remove.tap()
    let hide = springboard.buttons["Remove from Home Screen"].firstMatch
    guard hide.waitForExistence(timeout: 6) else { return picture("runner-remove") }
    hide.tap()
    sleep(2)
  }

  /// Which size the widget picker shows, from 1, by the dots in the middle above its button. The Home Screen behind it has dots of its own, on an iPad at almost the same height.
  private func shownSize(above button: XCUIElement) -> Int? {
    let place = button.frame
    let dots = springboard.pageIndicators.allElementsBoundByIndex.filter { $0.frame.maxY <= place.minY + 4 && abs($0.frame.midX - place.midX) < 40 }.max { $0.frame.maxY < $1.frame.maxY }
    return (dots?.value as? String)?.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) }
  }

  /// Opens the widget picker with Swirl's widgets. Right after the app was installed, the system doesn't know them yet.
  private func openPicker() -> Bool {
    for _ in 0..<6 {
      point(0.5, UIDevice.current.userInterfaceIdiom == .pad ? 0.62 : 0.72).press(forDuration: 1.8)
      let edit = springboard.buttons["Edit"].firstMatch
      guard edit.waitForExistence(timeout: 8) else {
        picture("home-without-edit")
        return false
      }
      edit.tap()
      let add = springboard.buttons["Add Widget"].firstMatch
      XCTAssertTrue(add.waitForExistence(timeout: 8))
      add.tap()
      let search = springboard.searchFields.firstMatch
      XCTAssertTrue(search.waitForExistence(timeout: 15))
      search.tap()
      search.typeText("Swirl")
      sleep(3)
      picture("widget-search")
      if !springboard.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No Results'")).firstMatch.exists { return true }
      // Once for the picker, and once for the icons that can be moved.
      XCUIDevice.shared.press(.home)
      sleep(2)
      XCUIDevice.shared.press(.home)
      sleep(12)
    }
    XCTFail("The system doesn't know Swirl's widgets")
    return false
  }

  private func addWidget(_ size: String) {
    guard openPicker() else { return }
    springboard.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Swirl'")).allElementsBoundByIndex.last?.tap()
    sleep(3)
    let place = springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).firstMatch
    XCTAssertTrue(place.waitForExistence(timeout: 8))
    guard let wanted = ["small", "medium", "large", "extra"].firstIndex(of: size).map({ $0 + 1 }) else { return XCTFail("There's no widget called \(size)") }
    // While the sizes are still being drawn, a swipe can get lost. The dots say which one is there.
    // On an iPad the list of apps is on the left, and a long swipe would go past a size.
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    let left = isPad ? 0.5 : 0.1, right = 0.8
    for _ in 0..<12 {
      guard let page = shownSize(above: place), page != wanted else { break }
      let start = point(page < wanted ? right : left, 0.62), end = point(page < wanted ? left : right, 0.62)
      start.press(forDuration: 0.02, thenDragTo: end, withVelocity: isPad ? 900 : 1600, thenHoldForDuration: 0)
      sleep(2)
    }
    picture("widget-\(size)")
    XCTAssertEqual(shownSize(above: place), wanted, "The \(size) widget isn't the one that's shown")
    place.tap()
    sleep(2)
    let done = springboard.buttons["Done"].firstMatch
    if done.waitForExistence(timeout: 6) { done.tap() } else { XCUIDevice.shared.press(.home) }
    sleep(3)
  }

  // MARK: Sharing

  /// A video from Photos goes to Swirl's Video & Audio, with its formats to choose from. Needs a video there: xcrun simctl addmedia.
  func testSharingAVideo() {
    let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
    photos.launch()
    for title in ["Continue", "Not Now", "Allow", "Done"] {
      let button = photos.buttons[title].firstMatch
      if button.waitForExistence(timeout: title == "Continue" ? 12 : 2) { button.tap() }
    }
    let video = photos.images.matching(NSPredicate(format: "label CONTAINS[c] 'video'")).firstMatch
    XCTAssertTrue(video.waitForExistence(timeout: 30), "There's no video in Photos")
    video.tap()
    share(from: photos, name: "share-video")
    let app = open()
    // The sample is 720 lines high, and Swirl knows it.
    XCTAssertTrue(app.staticTexts["720p"].firstMatch.waitForExistence(timeout: 60) || app.buttons["720p"].firstMatch.exists, "The video's quality can't be chosen")
    picture("share-video-options")
  }

  func testSharingAPage() {
    let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
    safari.launchArguments = ["-u", "https://archive.org/details/BigBuckBunny_124"]
    safari.launch()
    safari.open(URL(string: "https://archive.org/details/BigBuckBunny_124")!)
    sleep(12)
    share(from: safari, name: "share-page")
    let app = open()
    XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Big Buck Bunny'")).firstMatch.waitForExistence(timeout: 90), "The page's video isn't shown")
    picture("share-page-options")
  }

  private func share(from app: XCUIApplication, name: String) {
    if !app.buttons["Share"].firstMatch.waitForExistence(timeout: 10) {
      // Safari keeps it behind its menu.
      app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'more' OR identifier CONTAINS[c] 'more'")).firstMatch.tap()
    }
    app.buttons["Share"].firstMatch.tap()
    let swirl = app.cells.matching(NSPredicate(format: "label == 'Swirl'")).firstMatch
    XCTAssertTrue(swirl.waitForExistence(timeout: 30), "Swirl isn't in the share sheet")
    picture(name + "-sheet")
    swirl.tap()
    // The first time, the system takes a while to start what an app has in there. Opening the app earlier would end it.
    XCTAssertTrue(app.staticTexts["Added to Swirl"].firstMatch.waitForExistence(timeout: 90), "Swirl hasn't taken it")
    picture(name + "-added")
    sleep(4)
  }

  /// The app as people have it, without samples.
  private func open() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-hasCompletedOnboarding", "YES", "-hasSeenFilm", "YES", "-AppleLanguages", "(en)"]
    app.launch()
    return app
  }
}
