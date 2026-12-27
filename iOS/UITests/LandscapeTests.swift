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
    ("transfers", ["-screen", "detail"]), ("video", ["-tab", "media"]), ("cloud", ["-screen", "browser"]), ("overview", ["-screen", "overview"]),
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
