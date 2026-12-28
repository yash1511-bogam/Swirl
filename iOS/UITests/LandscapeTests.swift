import XCTest

/// The main screens with the device on its side. Pictures go to `build/screens/ios/<TEST_RUNNER_SWIRL_LOOK>`, or with
/// TEST_RUNNER_SWIRL_STORE, those for the App Store to that folder in `build/store`.
@MainActor
final class LandscapeTests: XCTestCase {
  private let screens: [(name: String, arguments: [String])] = [
    ("transfers", []), ("detail-general", ["-screen", "detail"]), ("media", ["-tab", "media"]), ("cloud", ["-tab", "cloud"]), ("feeds", ["-tab", "feeds"]),
    ("settings", ["-tab", "settings"]), ("settings-haptics", ["-screen", "settings", "-page", "haptics"]), ("sheet-add-torrent", ["-screen", "torrent"]),
    ("overview", ["-screen", "overview"]), ("setup-1-notifications", ["-screen", "welcome", "-setup", "-card", "0"]),
  ]

  /// See `Scripts/store/listing.json`.
  private let storeScreens: [(name: String, arguments: [String])] = [
    ("transfers", ["-screen", "detail"]), ("video", ["-screen", "media-choices"]), ("cloud", ["-screen", "browser"]), ("overview", ["-screen", "overview"]),
    ("feeds", ["-tab", "feeds"]), ("light", ["-screen", "detail", "-light"]),
  ]

  override func setUp() async throws {
    continueAfterFailure = false
    XCUIDevice.shared.orientation = .landscapeLeft
  }

  override func tearDown() async throws { XCUIDevice.shared.orientation = .portrait }

  /// Turning the device lays out the sidebar and the bars again, also while the app is still opening.
  func testTurning() {
    for look in [["-screen", "detail"], ["-tab", "media"], ["-tab", "cloud"]] {
      let app = XCUIApplication()
      app.launchArguments = ["-demo", "-AppleLanguages", "(en)", "-haptics", "NO"] + look
      app.launch()
      for side in [UIDeviceOrientation.portrait, .landscapeRight, .portrait, .landscapeLeft] {
        XCUIDevice.shared.orientation = side
        sleep(1)
        XCTAssertEqual(app.state, .runningForeground, "Stopped when turned")
      }
    }
  }

  /// Everything at the bottom of an iPad's pages is one row, in the same place on each of them, and as wide as the cards above it.
  func testRow() throws {
    try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad, "Only on an iPad")
    continueAfterFailure = true
    for side in [UIDeviceOrientation.portrait, .landscapeLeft] {
      XCUIDevice.shared.orientation = side
      var lowest: CGFloat?, line: CGFloat?, start: CGFloat?
      let titles = ["transfers": "Transfers", "detail": "Transfers", "media": "Video & Audio", "cloud": "Cloud", "feeds": "Feeds", "settings": "Settings"]
      for look in [["-screen", "transfers"], ["-screen", "detail"], ["-tab", "media"], ["-tab", "cloud"], ["-tab", "feeds"], ["-tab", "settings"]] {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-AppleLanguages", "(en)", "-haptics", "NO"] + look
        app.launch()
        let measures = Measures(app: app, place: "ipad-\(side == .portrait ? "upright" : "aside")-\(look[1])")
        // The first start after it was installed can be one of the system's, without the arguments.
        if !measures.overview.waitForExistence(timeout: 20) { app.launch() }
        XCTAssertTrue(measures.overview.waitForExistence(timeout: 20), "No row: \(measures.place)")
        sleep(3)
        let whole = app.windows.firstMatch.frame
        let overview = try XCTUnwrap(measures.frame("overview", measures.overview)), add = measures.frame("add", measures.add)
        var row = [overview]
        XCTAssertTrue((280...440.5).contains(overview.width), "The overview is \(overview.width) wide: \(measures.place)")
        if let add {
          row.append(add)
          measures.same(add.width, 52, "The + isn't round")
        }
        measures.checkEdges(title: titles[look[1]] ?? "")
        if look[1] == "detail" {
          let names = ["Remove", "Share…", "Verify Local Data", "Show in Files", "Pause"], bar = app.descendants(matching: .any).matching(identifier: "actions").firstMatch
          let buttons = try names.map { try XCTUnwrap(measures.frame($0, bar.buttons[$0].firstMatch), $0) }
          row += buttons
          XCTAssertTrue((111.5...180.5).contains(buttons[4].width), "Pause is \(buttons[4].width) wide")
          for (one, next) in zip(buttons, buttons.dropFirst()).prefix(3) { measures.same(next.minX - one.maxX, 8, "Uneven gaps") }
          let sections = try XCTUnwrap(measures.frame("sections", app.otherElements["sections"].firstMatch))
          measures.same(sections.minX, buttons[0].minX, "The buttons begin elsewhere than what's above them")
          measures.same(sections.maxX, buttons[4].maxX, "The buttons end elsewhere than what's above them")
        }
        measures.checkRow(row)
        // A title is as large everywhere, and in the same place.
        let title = try XCTUnwrap(measures.frame("title", app.staticTexts.matching(NSPredicate(format: "label == %@", titles[look[1]] ?? "")).allElementsBoundByIndex.first { $0.frame.height > 36 } ?? app.staticTexts["none"]), "No large title: \(measures.place)")
        measures.same(title.midY, line ?? title.midY, "The title is higher or lower than on other pages")
        measures.same(title.minX - overview.minX, start ?? (title.minX - overview.minX), "The title begins elsewhere than on other pages")
        (line, start) = (title.midY, title.minX - overview.minX)
        if look[1] == "detail" {
          let ring = try XCTUnwrap(measures.frame("ring", app.otherElements["Progress"].firstMatch)), more = try XCTUnwrap(measures.frame("More", app.buttons["More"].firstMatch))
          // The button's glass is 4 points larger than what can be hit.
          measures.same(ring.minY, more.minY - 4, "The page doesn't begin on a line with the list")
        }
        let below = whole.maxY - overview.maxY
        measures.same(below, lowest ?? below, "The row is higher or lower than on other pages")
        lowest = below
        measures.checkCards(isList: ["transfers", "detail", "feeds"].contains(look[1]))
      }
    }
  }

  /// On a phone, the videos' cards are all the same, too.
  func testCards() throws {
    try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "See testRow")
    for side in [UIDeviceOrientation.portrait, .landscapeLeft] {
      XCUIDevice.shared.orientation = side
      for look in ["media", "cloud"] {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-AppleLanguages", "(en)", "-haptics", "NO", "-tab", look]
        app.launch()
        let kind = look == "media" ? "card" : "storage"
        if !app.descendants(matching: .any).matching(identifier: kind).firstMatch.waitForExistence(timeout: 20) { app.launch() }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: kind).firstMatch.waitForExistence(timeout: 20), "No cards on \(look)")
        sleep(2)
        Measures(app: app, place: "phone-\(side == .portrait ? "upright" : "aside")-\(look)").checkCards()
      }
    }
  }

  // SCENES BEGIN
  /// name|upright or aside, and "sidebar" to press its button|arguments
  func testScenes() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/helpers/ios").standardized, folder = root.appending(path: "pad")
    for line in try String(contentsOf: root.appending(path: "padscenes.txt"), encoding: .utf8).split(separator: "\n") where !line.hasPrefix("#") {
      let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
      XCUIDevice.shared.orientation = parts[1].contains("aside") ? .landscapeLeft : .portrait
      let app = XCUIApplication(), views = folder.appending(path: parts[0] + ".views.txt")
      try? FileManager.default.removeItem(at: views)
      let language = parts[2].contains("(de)") ? [] : ["-AppleLanguages", "(en)"]
      app.launchArguments = ["-demo", "-haptics", "NO", "-survey", views.path] + language + parts[2].split(separator: " ").map(String.init)
      app.launch()
      sleep(4)
      if parts[1].contains("sidebar") {
        let button = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'sidebar' OR identifier CONTAINS[c] 'sidebar'")).firstMatch
        if button.exists { button.tap() } else { print("no sidebar button") }
        sleep(3)
      }
      try XCUIScreen.main.screenshot().pngRepresentation.write(to: folder.appending(path: parts[0] + ".png"))
      try? app.debugDescription.write(to: folder.appending(path: parts[0] + ".tree.txt"), atomically: true, encoding: .utf8)
    }
  }
  func testTabs() throws {
    var notes = ""
    func note(_ app: XCUIApplication, _ name: String) {
      sleep(2)
      let bars = app.navigationBars.allElementsBoundByIndex.map { "\($0.identifier) \($0.frame)" }
      let ring = app.otherElements["Progress"].firstMatch
      notes += name + ": " + bars.joined(separator: " | ") + (ring.exists ? " ring \(ring.frame)" : "") + "\n"
    }
    let app = XCUIApplication()
    XCUIDevice.shared.orientation = .portrait
    app.launchArguments = ["-demo", "-haptics", "NO", "-AppleLanguages", "(en)"]
    app.launch()
    sleep(5)
    note(app, "start")
    for name in ["Video & Audio", "Cloud", "Feeds", "Transfers"] {
      app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch.tap()
      note(app, name)
    }
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ubuntu'")).firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.2)).tap()
    note(app, "Transfers with details")
    XCUIDevice.shared.orientation = .landscapeLeft
    sleep(2)
    note(app, "turned aside")
    XCUIDevice.shared.orientation = .portrait
    sleep(2)
    note(app, "turned back")
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Cloud'")).firstMatch.tap()
    note(app, "Cloud again")
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Backblaze'")).firstMatch.tap()
    note(app, "a connection")
    try notes.write(to: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/helpers/ios/tabs.txt").standardized, atomically: true, encoding: .utf8)
  }
  // SCENES END

  func testMainScreens() throws {
    let environment = ProcessInfo.processInfo.environment, store = environment["SWIRL_STORE"]
    let place = store.map { "store/\($0)" } ?? "screens/ios/\(environment["SWIRL_LOOK"] ?? "landscape")"
    let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/\(place)").standardized
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for screen in store == nil ? screens : storeScreens {
      let app = XCUIApplication()
      app.launchArguments = ["-demo", "-AppleLanguages", "(en)", "-haptics", "NO"] + (store == nil ? [] : ["-store"]) + screen.arguments
      app.launch()
      sleep(4)
      XCTAssertEqual(app.state, .runningForeground, "\(screen.name) isn't in front")
      let picture = XCUIScreen.main.screenshot()
      XCTAssertGreaterThan(picture.image.size.width, picture.image.size.height, "\(screen.name) isn't on its side")
      try picture.pngRepresentation.write(to: folder.appending(path: screen.name + ".png"))
    }
  }
}
