import XCTest

/// An iPhone that folds, opened, bent and closed while the app is in front. Skipped on every other device. Pictures go to
/// `build/screens/ios/duo/<pose>-<screen>.png`, or with TEST_RUNNER_SWIRL_STORE, those for the App Store to that folder in `build/store`.
@MainActor
final class FoldTests: XCTestCase {
  private enum Pose: String {
    case closed, closedAside = "closed-aside", open, openUpright = "open-upright", book = "half-book", laptop = "half-laptop"

    var isInside: Bool { self != .closed && self != .closedAside }
    var isWide: Bool { self == .closedAside || self == .open || self == .book }
    var isBent: Bool { self == .book || self == .laptop }
  }

  /// A screen, and words that are on it in every pose.
  private let screens: [(name: String, arguments: [String], words: String)] = [
    ("transfers", [], "Ubuntu"), ("detail", ["-screen", "detail", "-section", "pieces"], "Verified"), ("empty", ["-screen", "empty"], "No Transfers"),
    ("select", ["-screen", "select"], "3 selected"), ("media", ["-tab", "media"], "Downloads"), ("media-choices", ["-screen", "media-choices"], "Quality"),
    ("cloud", ["-tab", "cloud"], "Add Storage"), ("browser", ["-screen", "browser"], "Sintel"), ("feeds", ["-tab", "feeds"], "All Feeds"),
    ("settings", ["-tab", "settings"], "Appearance"), ("bandwidth", ["-screen", "settings", "-page", "bandwidth"], "Bandwidth"),
    ("overview", ["-screen", "overview"], "Pause All"), ("sheet-torrent", ["-screen", "torrent"], "Add Torrent"), ("add", ["-screen", "add"], "Paste Link"),
    ("toast", ["-screen", "toast"], "Ubuntu"), ("setup", ["-screen", "welcome", "-setup"], "Continue"),
    ("film", ["-screen", "welcome", "-film", "-moment", "60"], "Get Started"),
  ]

  /// See `Scripts/store/listing.json`.
  private let storeScreens: [(name: String, pose: Pose, arguments: [String])] = [
    ("transfers", .open, ["-screen", "detail"]), ("video", .open, ["-screen", "media-choices"]), ("cloud", .open, ["-screen", "browser"]),
    ("overview", .open, ["-screen", "overview"]), ("feeds", .open, ["-tab", "feeds"]), ("details", .open, ["-screen", "detail", "-section", "pieces"]),
    ("light", .open, ["-screen", "detail", "-light"]), ("cover-transfers", .closed, []), ("cover-details", .closed, ["-screen", "detail", "-section", "pieces"]),
    ("cover-overview", .closed, ["-screen", "overview"]), ("half-transfers", .book, ["-screen", "detail"]),
  ]

  private var store: String? { ProcessInfo.processInfo.environment["SWIRL_STORE"] }
  private var root: URL { URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build").standardized }

  override func setUp() async throws {
    continueAfterFailure = false
    try XCTSkipIf(hinge == nil, "This device doesn't fold, or Xcode is older than 27.3")
  }

  override func tearDown() async throws {
    guard hinge != nil else { return }
    bend(to: 0)
    XCUIDevice.shared.orientation = .portrait
    XCUIDevice.shared.appearance = .light
  }

  // MARK: Tests

  func testMainScreens() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    // All of them take half an hour. TEST_RUNNER_SWIRL_SCREENS="overview add" takes only those.
    let wanted = ProcessInfo.processInfo.environment["SWIRL_SCREENS"].map { Set($0.split(separator: " ").map(String.init)) }
    for screen in screens where wanted?.contains(screen.name) ?? true {
      bend(to: 0)
      let app = launch(screen.arguments)
      // Standing like a laptop, the first transfer opens by itself, and its buttons take the place of the + button and its menu.
      for pose in [Pose.closed, .open, .book, .openUpright, .laptop, .closedAside, .closed] where screen.name != "add" || pose != .laptop {
        guard take(pose, app) else { continue }
        XCTAssertEqual(app.state, .runningForeground, "\(screen.name) isn't in front anymore: \(pose.rawValue)")
        XCTAssertTrue(words(screen.words, in: app).waitForExistence(timeout: 12), "\(screen.name) went somewhere else: \(pose.rawValue)")
        if screen.name == "detail" { XCTAssertTrue(app.buttons["Pieces"].firstMatch.isSelected, "Another part of the transfer shows: \(pose.rawValue)") }
        try picture("\(pose.rawValue)-\(screen.name)", pose)
      }
    }
  }

  /// Every page of the settings turns to its side and back. TEST_RUNNER_SWIRL_PAGES="bandwidth queue" takes only those.
  func testPagesTurnBack() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    continueAfterFailure = true
    let all = "bandwidth general appearance touch haptics notifications downloads queue power connection privacy advanced help openSource terms"
    for page in (ProcessInfo.processInfo.environment["SWIRL_PAGES"] ?? all).split(separator: " ").map(String.init) {
      bend(to: 0)
      let app = launch(["-screen", "settings", "-page", page]), window = app.windows.firstMatch
      for side in [UIDeviceOrientation.landscapeLeft, .portrait] {
        XCUIDevice.shared.orientation = side
        var isThere = false
        for _ in 0..<6 where !isThere {
          sleep(1)
          isThere = (window.frame.width > window.frame.height) == (side != .portrait)
        }
        XCTAssertTrue(isThere, "\(page) \(side == .portrait ? "doesn't turn back" : "doesn't turn")")
      }
    }
  }

  /// The panel beside the list is only there with a transfer in it, whatever was open when the app was last used.
  func testNoEmptyPanel() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    let before = launch(["-screen", "detail"])
    XCTAssertTrue(take(.open, before))
    XCTAssertTrue(before.buttons["Pause"].firstMatch.waitForExistence(timeout: 12))
    bend(to: 0)
    for screen in ["empty", "select"] {
      let app = launch(["-screen", screen])
      XCTAssertTrue(take(.open, app))
      try picture("open-panel-\(screen)", .open)
      let whole = app.windows.firstMatch.frame
      if screen == "empty" { XCTAssertGreaterThan(app.buttons["Open Torrent File…"].firstMatch.frame.minX, whole.midX, "There's an empty panel") }
      bend(to: 0)
    }
  }

  /// A sheet stays open with what's in it.
  func testTextStays() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    let app = launch(["-screen", "magnet"])
    for pose in [Pose.closed, .open, .book, .closed] {
      guard take(pose, app) else { continue }
      let link = app.descendants(matching: .any).matching(NSPredicate(format: "value CONTAINS 'btih'")).firstMatch
      XCTAssertTrue(link.waitForExistence(timeout: 12), "The link is gone: \(pose.rawValue)")
      try picture("\(pose.rawValue)-sheet-magnet", pose)
    }
  }

  /// The film goes on, and its buttons keep out of the bend.
  func testPlayer() throws {
    // Long enough for a slow simulator: the player leaves when the film is over.
    let film = root.appending(path: "screens/long.mp4")
    try XCTSkipUnless(FileManager.default.fileExists(atPath: film.path), "There's no film at \(film.path)")
    let app = launch(["-screen", "player", "-file", film.path, "-controls"])
    for pose in store == nil ? [Pose.closed, .closedAside, .open, .book, .openUpright, .laptop, .closed] : [.book, .laptop] {
      guard take(pose, app) else { continue }
      let forward = app.buttons["Forward 10 Seconds"].firstMatch
      if !forward.waitForExistence(timeout: 12) { try picture("\(pose.rawValue)-player-failed", pose) }
      XCTAssertTrue(forward.exists, "The controls don't show: \(pose.rawValue)")
      let frame = forward.frame, whole = app.windows.firstMatch.frame
      XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 44, "Too small to hit: \(pose.rawValue)")
      let back = app.buttons["Back 10 Seconds"].firstMatch.frame
      for one in [app.buttons["Close"].firstMatch, app.buttons["More"].firstMatch, app.buttons["Forward 10 Seconds"].firstMatch] {
        XCTAssertTrue(whole.contains(one.frame), "\(one.label) isn't on the display: \(pose.rawValue) \(one.frame)")
      }
      if pose == .open || pose == .book { XCTAssertGreaterThanOrEqual(back.minX, whole.midX + 24, "A button is at the fold") }
      if pose == .open || pose == .book || pose == .openUpright { XCTAssertGreaterThan(back.minY, whole.height * 0.6, "The buttons are out of reach") }
      if pose == .laptop { XCTAssertGreaterThan(back.minY, whole.midY, "A button is in the bend") }
      try picture(store == nil ? "\(pose.rawValue)-player" : "\(pose.rawValue.replacing("half-", with: "half-player-"))", pose)
      // A tap on the film takes them away, and the next one brings them back.
      if store == nil, pose == .open {
        let empty = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.4))
        empty.tap()
        XCTAssertTrue(forward.waitForNonExistence(timeout: 12), "A tap doesn't take the controls away")
        empty.tap()
        XCTAssertTrue(forward.waitForExistence(timeout: 12), "A tap doesn't bring the controls back")
      }
    }
  }

  /// Thumbs rest at the lower outer corners, so that's where the main things are, in one row, or on the outer display upright in the
  /// strip. Nothing to tap is in the fold, and Remove isn't under a thumb.
  func testThumbsReach() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    let app = launch(["-screen", "detail"])
    for pose in [Pose.closed, .closedAside, .open, .book, .openUpright, .laptop] {
      guard take(pose, app) else { continue }
      let whole = app.windows.firstMatch.frame, measures = Measures(app: app, place: "duo-\(pose.rawValue)-detail")
      XCTAssertTrue(app.buttons["Share…"].firstMatch.waitForExistence(timeout: 12), "No buttons: \(pose.rawValue)")
      let bar = app.descendants(matching: .any).matching(identifier: "actions").firstMatch
      let names = ["Remove", "Share…", "Verify Local Data", "Show in Files", "Pause"]
      let buttons = try names.map { try XCTUnwrap(measures.frame($0, bar.buttons[$0].firstMatch), "No \($0): \(pose.rawValue)") }, pause = buttons[4]
      let tabs = measures.frame("tabs", measures.tabs)
      var row = buttons + [tabs].compactMap(\.self)
      if pose.isInside || tabs != nil {
        XCTAssertTrue((95.4...210.5).contains(pause.width), "Pause is \(pause.width) wide: \(pose.rawValue)")
        for button in buttons.dropLast() { measures.same(button.width, 52, "A button isn't round") }
        for (one, next) in zip(buttons, buttons.dropFirst()).prefix(3) { measures.same(next.minX - one.maxX, 8, "Uneven gaps") }
        let sections = try XCTUnwrap(measures.frame("sections", app.descendants(matching: .any).matching(identifier: "sections").firstMatch))
        measures.same(sections.minX, buttons[0].minX, "The buttons begin elsewhere than what's above them")
        measures.same(sections.maxX, (tabs ?? pause).maxX, "The buttons end elsewhere than what's above them")
      } else {
        for (one, next) in zip(buttons, buttons.dropFirst()) {
          measures.same(one.midX, next.midX, "Not on one line")
          XCTAssertGreaterThanOrEqual(next.minY - one.maxY, -0.5, "Two buttons overlap: \(pose.rawValue)")
        }
        XCTAssertGreaterThan(pause.midY, whole.height * 0.75, "Pause is out of reach: \(pose.rawValue)")
      }
      if pose == .open || pose == .book {
        let overview = try XCTUnwrap(measures.frame("overview", measures.overview)), add = try XCTUnwrap(measures.frame("add", measures.add))
        let card = try XCTUnwrap(measures.frame("card", measures.card)), settings = try XCTUnwrap(measures.frame("Settings", app.buttons["Settings"].firstMatch))
        row += [overview, add]
        XCTAssertTrue((279.5...440.5).contains(overview.width), "The overview is \(overview.width) wide: \(pose.rawValue)")
        XCTAssertLessThan(add.maxX, whole.width / 4, "The add button isn't in the outer corner: \(pose.rawValue)")
        measures.same(card.minX, add.minX, "The row begins elsewhere than the cards")
        measures.same(card.maxX, overview.maxX, "The row ends elsewhere than the cards")
        // The tabs have 2 points of glass around them.
        measures.same(overview.maxY, settings.maxY + 2, "The row ends elsewhere than the tabs")
      }
      if pose.isInside || tabs != nil { measures.checkRow(row) }
      // The fold is a little to the right of the middle.
      for one in row {
        XCTAssertGreaterThanOrEqual(min(one.width, one.height), 43.9, "Too small: \(pose.rawValue) \(one)")
        XCTAssertGreaterThan(one.midY, whole.midY, "In the upper half: \(pose.rawValue) \(one)")
        XCTAssertLessThan(one.maxY, whole.maxY - 20, "Under the home indicator: \(pose.rawValue) \(one)")
        if pose == .open || pose == .book { XCTAssertFalse(one.insetBy(dx: -23, dy: 0).contains(CGPoint(x: whole.midX + 4, y: one.midY)), "At the fold: \(pose.rawValue) \(one)") }
      }
      try picture("\(pose.rawValue)-thumbs", pose)
    }
  }

  /// For the left hand everything is on the other side, and nothing lies over anything else.
  func testLeftHand() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    continueAfterFailure = true
    for look in ["transfers", "detail"] {
      let app = launch(["-leftHanded", "YES"] + (look == "detail" ? ["-screen", "detail"] : []))
      for pose in [Pose.closed, .closedAside, .open, .book, .openUpright, .laptop] {
        guard take(pose, app) else { continue }
        let whole = app.windows.firstMatch.frame, measures = Measures(app: app, place: "left-\(pose.rawValue)-\(look)")
        let bar = app.descendants(matching: .any).matching(identifier: "actions").firstMatch
        if let settings = measures.frame("Settings", app.buttons["Settings"].firstMatch), pose != .closed {
          XCTAssertLessThan(settings.midX, whole.midX, "The tabs aren't near the left thumb: \(measures.place)")
          XCTAssertGreaterThan(settings.midY, whole.midY, "The tabs aren't near the left thumb: \(measures.place)")
        }
        if bar.exists, let pause = measures.frame("Pause", bar.buttons["Pause"].firstMatch), let remove = measures.frame("Remove", bar.buttons["Remove"].firstMatch) {
          // On its side, the closed phone has them above each other, and the thumb is at the lower end.
          if pose == .closedAside {
            XCTAssertLessThan(pause.midX, whole.midX, "Pause isn't near the left thumb: \(measures.place)")
            XCTAssertGreaterThan(pause.midY, remove.midY, "Remove is nearer to the left thumb than Pause: \(measures.place)")
          } else {
            XCTAssertLessThan(pause.midX, remove.midX, "Remove is nearer to the left thumb than Pause: \(measures.place)")
          }
        }
        let all = [("overview", measures.overview), ("add", measures.add), ("tabs", measures.tabs), ("actions", bar)].compactMap { name, one in measures.frame(name, one) }
        for (index, one) in all.enumerated() {
          for other in all.dropFirst(index + 1) { XCTAssertFalse(one.insetBy(dx: 1, dy: 1).intersects(other), "Something is covered: \(measures.place) \(one) \(other)") }
        }
        try picture("left-\(pose.rawValue)-\(look)", pose)
      }
      bend(to: 0)
    }
  }

  /// The row is in the same place on every tab, and in a strip, the tabs and a transfer's buttons end on the same line.
  func testRow() throws {
    try XCTSkipIf(store != nil, "Only the pictures for the App Store")
    // Every measure that's off, rather than the first.
    continueAfterFailure = true
    var lowest: [Pose: CGFloat] = [:]
    let titles = ["transfers": "Transfers", "media": "Video & Audio", "cloud": "Cloud", "feeds": "Feeds", "settings": "Settings"]
    // TEST_RUNNER_SWIRL_ROWS="transfers media" takes only those.
    let wanted = ProcessInfo.processInfo.environment["SWIRL_ROWS"].map { Set($0.split(separator: " ").map(String.init)) }
    for look in [["-screen", "transfers"], ["-tab", "media"], ["-tab", "cloud"], ["-tab", "feeds"], ["-tab", "settings"]] where wanted?.contains(look[1]) ?? true {
      let app = launch(look)
      for pose in [Pose.closed, .closedAside, .open, .book, .openUpright, .laptop, .closed] {
        guard take(pose, app) else { continue }
        let whole = app.windows.firstMatch.frame, measures = Measures(app: app, place: "duo-\(pose.rawValue)-\(look[1])")
        if pose == .laptop, look[1] == "transfers" {
          // The first transfer opened by itself, below the list, and its buttons are in the row.
          let bar = app.descendants(matching: .any).matching(identifier: "actions").firstMatch
          XCTAssertTrue(bar.waitForExistence(timeout: 12), "No transfer below the list")
          XCTAssertFalse(measures.overview.exists, "There's a second row in the upper half")
          let tabs = try XCTUnwrap(measures.frame("tabs", measures.tabs))
          measures.checkRow([bar.buttons["Pause"].firstMatch.frame, bar.buttons["Remove"].firstMatch.frame, tabs])
          try picture("\(pose.rawValue)-row-\(look[1])", pose)
          continue
        }
        XCTAssertTrue(measures.overview.waitForExistence(timeout: 12), "No row: \(measures.place)")
        let overview = try XCTUnwrap(measures.frame("overview", measures.overview)), add = measures.frame("add", measures.add)
        let settings = try XCTUnwrap(measures.frame("Settings", app.buttons["Settings"].firstMatch))
        let tabs = measures.frame("tabs", measures.tabs)
        measures.checkRow([overview] + [add, tabs].compactMap(\.self))
        XCTAssertEqual(tabs != nil, [.closedAside, .openUpright, .laptop].contains(pose), "The tabs are elsewhere: \(measures.place)")
        XCTAssertGreaterThan(settings.midX, whole.midX, "The tabs aren't near the right thumb: \(measures.place)")
        XCTAssertGreaterThan(settings.midY, whole.midY, "The tabs aren't near the right thumb: \(measures.place)")
        XCTAssertTrue((229.5...440.5).contains(overview.width), "The overview is \(overview.width) wide: \(measures.place)")
        measures.checkEdges(title: titles[look[1]] ?? "")
        if tabs == nil { measures.same(overview.maxY, settings.maxY + 2, "The row ends elsewhere than the tabs") }
        let below = whole.maxY - overview.maxY
        measures.same(below, lowest[pose] ?? below, "The row is higher or lower than on other pages")
        lowest[pose] = below
        // One below the other, transfers and feeds are as high as what's in them.
        measures.checkCards(isList: (pose != .open && pose != .book || look[1] == "transfers" && pose == .book) && ["transfers", "feeds"].contains(look[1]))
        try picture("\(pose.rawValue)-row-\(look[1])", pose)
      }
      bend(to: 0)
    }
  }

  /// name|poses|arguments, one in each line.
  func testScenes() throws {
    let folder = root.appending(path: "helpers/ios/scenes")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for line in try String(contentsOf: root.appending(path: "helpers/ios/scenes.txt"), encoding: .utf8).split(separator: "\n") where !line.hasPrefix("#") {
      let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
      bend(to: 0)
      let app = launch(["-survey", folder.appending(path: "survey.txt").path] + parts[2].split(separator: " ").map(String.init))
      for pose in parts[1].split(separator: " ").compactMap({ Pose(rawValue: String($0)) }) {
        guard take(pose, app) else { continue }
        sleep(3)
        let name = "\(parts[0])-\(pose.rawValue)"
        try? picture(name, pose, in: folder)
        try? app.debugDescription.write(to: folder.appending(path: name + ".tree.txt"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: folder.appending(path: name + ".views.txt"))
        try? FileManager.default.copyItem(at: folder.appending(path: "survey.txt"), to: folder.appending(path: name + ".views.txt"))
      }
    }
  }

  func testStorePictures() throws {
    try XCTSkipIf(store == nil, "Set TEST_RUNNER_SWIRL_STORE for these")
    for screen in storeScreens {
      let app = launch(screen.arguments)
      // Dark ones first of all, and one in light.
      XCUIDevice.shared.appearance = screen.name.contains("light") ? .light : .dark
      guard take(screen.pose, app) else { continue }
      sleep(2)
      XCTAssertEqual(app.state, .runningForeground, "\(screen.name) isn't in front")
      try picture(screen.name, screen.pose)
    }
  }

  // MARK: The device

  /// `XCUIDevice.hinge`, which only Xcode 27.3 and later know. Asking for it by its name builds with older ones, too.
  private var hinge: NSObject? {
    let device = XCUIDevice.shared
    return device.responds(to: NSSelectorFromString("hinge")) ? device.value(forKey: "hinge") as? NSObject : nil
  }

  /// In degrees, though the hinge counts in radians.
  private func bend(to degrees: Double) {
    hinge?.setValue(degrees * .pi / 180, forKey: "angle")
    sleep(2)
  }

  /// False, and a failure, if the device can't be turned that way, which older simulators refuse.
  private func take(_ pose: Pose, _ app: XCUIApplication) -> Bool {
    // Bent from flat it stays on the inner display. Bent from closed it would only get there late.
    bend(to: pose.isInside ? 180 : 0)
    if pose.isBent { bend(to: 120) }
    for side in [nil, UIDeviceOrientation.portrait, .landscapeLeft, .landscapeRight, .portrait, .landscapeLeft] {
      if let side {
        turn(to: side)
      }
      // The app itself always says it's upright.
      let window = app.windows.firstMatch
      for _ in 0..<8 {
        // It can pass through another position on its way, so the size has to stay.
        let frame = window.frame
        sleep(2)
        guard window.frame == frame, (frame.width > frame.height) == pose.isWide else { continue }
        sleep(2)
        if window.frame == frame { return true }
      }
    }
    // A position that's left out would look like one that's fine.
    XCTFail("The device can't be turned for \(pose.rawValue)")
    return false
  }

  /// A simulator on a slow Mac can confirm too late that it was turned. Only the third time that counts as a failure.
  private func turn(to side: UIDeviceOrientation) {
    for _ in 0..<2 {
      let often = XCTExpectedFailure.Options()
      often.isStrict = false
      XCTExpectFailure("The simulator didn't confirm in time that it was turned", options: often) { XCUIDevice.shared.orientation = side }
      sleep(2)
      if XCUIDevice.shared.orientation == side { return }
    }
    XCUIDevice.shared.orientation = side
    sleep(2)
  }

  // MARK: The app

  /// The app says when it shows the sample. The first start after it was installed can be one of the system's, without the arguments.
  private func launch(_ arguments: [String]) -> XCUIApplication {
    let app = XCUIApplication(), ready = root.appending(path: "screens/ios/duo-ready")
    app.launchArguments = ["-demo", "-ready", ready.path, "-haptics", "NO"] + (arguments.contains("(de)") ? [] : ["-AppleLanguages", "(en)"]) + (store == nil ? [] : ["-store"]) + arguments
    for _ in 0..<3 {
      try? FileManager.default.removeItem(at: ready)
      let often = XCTExpectedFailure.Options()
      often.isStrict = false
      XCTExpectFailure("Right after it was installed, the system can be starting the app itself", options: often) { app.launch() }
      for _ in 0..<30 {
        if FileManager.default.fileExists(atPath: ready.path) { return app }
        sleep(1)
      }
    }
    XCTFail("The sample doesn't show")
    return app
  }

  private func words(_ text: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR identifier CONTAINS %@", text, text)).firstMatch
  }

  /// Takes the picture of the display that's in use. After a start, simulators give black ones for a while.
  private func picture(_ name: String, _ pose: Pose, in place: URL? = nil) throws {
    let folder = place ?? root.appending(path: store.map { "store/\($0)" } ?? "screens/ios/duo")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let short: CGFloat = pose.isInside ? 2007 : 1398
    for _ in 0..<40 {
      var picture: XCUIScreenshot?
      let often = XCTExpectedFailure.Options()
      often.isStrict = false
      XCTExpectFailure("While it changes from one display to the other, there's none to photograph", options: often) { picture = XCUIScreen.main.screenshot() }
      if let picture, abs(min(picture.image.size.width, picture.image.size.height) * picture.image.scale - short) < 2, !isBlack(picture.image) {
        return try picture.pngRepresentation.write(to: folder.appending(path: name + ".png"))
      }
      sleep(3)
    }
    XCTFail("There's no picture of \(name): the displays are \(XCUIScreen.screens.map { $0.screenshot().image.size })")
  }

  private func isBlack(_ image: UIImage) -> Bool {
    let side = 24
    guard let picture = image.cgImage,
      let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return false }
    context.draw(picture, in: CGRect(x: 0, y: 0, width: side, height: side))
    guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
    return (0..<side * side * 4).allSatisfy { $0 % 4 == 3 || bytes[$0] < 4 }
  }
}
