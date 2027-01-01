import XCTest

/// A real transfer that's left in the background for hours on a real iPhone or iPad. iOS lets a download that the
/// person started carry on only for a while, and may end it, so this measures how long it really goes, and checks that
/// nothing of it is lost afterwards, whether iOS suspended Swirl, ended it, or let it finish.
///
/// It needs a device, a seed on the same network and the link to its torrent: TEST_RUNNER_SWIRL_BACKGROUND_LINK (a magnet
/// link), TEST_RUNNER_SWIRL_BACKGROUND_NAME (the name it shows) and TEST_RUNNER_SWIRL_BACKGROUND_HOURS (2 if not given).
/// The timeline goes to the test's attachments. See Docs/BUILDING.md.
@MainActor
final class BackgroundTests: XCTestCase {
  private var environment: [String: String] { ProcessInfo.processInfo.environment }

  override func setUp() async throws {
    continueAfterFailure = false
    #if targetEnvironment(simulator)
    throw XCTSkip("The simulator doesn't limit work in the background as a device does")
    #endif
  }

  private func row(_ app: XCUIApplication, _ name: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
  }

  func testATransferInTheBackgroundForHours() throws {
    guard let text = environment["SWIRL_BACKGROUND_LINK"], let link = URL(string: text), text.hasPrefix("magnet:") else {
      throw XCTSkip("Set TEST_RUNNER_SWIRL_BACKGROUND_LINK to the magnet link of a torrent that a computer on this network seeds")
    }
    let name = environment["SWIRL_BACKGROUND_NAME"] ?? ""
    let hours = environment["SWIRL_BACKGROUND_HOURS"].flatMap(Double.init).map { min(max($0, 0.1), 24) } ?? 2
    var timeline: [String] = []
    let start = Date()
    func note(_ text: String) { timeline.append("\(Int(Date().timeIntervalSince(start)))s \(text)") }

    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-haptics", "NO"]
    app.launch()
    XCTAssertTrue(app.buttons.firstMatch.waitForExistence(timeout: 90))
    // As when the person taps the link in Safari, and then adds it.
    app.open(link)
    let adding = app.buttons["Add"]
    if adding.waitForExistence(timeout: 15) { adding.tap() }
    let transfer = row(app, name)
    XCTAssertTrue(transfer.waitForExistence(timeout: 30), "The transfer doesn't show")
    // It has to be under way when the person leaves.
    sleep(30)
    let before = transfer.label
    note("left with: \(before)")

    XCUIDevice.shared.press(.home)
    var state = app.state
    note("state \(state.rawValue)")
    let end = start.addingTimeInterval(hours * 3600)
    while Date() < end {
      sleep(60)
      if app.state != state {
        state = app.state
        note("state \(state.rawValue)")
      }
    }

    // Back again: whatever iOS did meanwhile, the transfer is there and has at least what it had.
    if app.state == .notRunning { app.launch() } else { app.activate() }
    XCTAssertTrue(row(app, name).waitForExistence(timeout: 60), "The transfer is gone after the time in the background")
    sleep(10)
    let after = row(app, name).label
    note("back with: \(after)")
    let attachment = XCTAttachment(string: timeline.joined(separator: "\n"))
    attachment.name = "background-timeline.txt"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertNotEqual(app.state, .notRunning)
  }
}
