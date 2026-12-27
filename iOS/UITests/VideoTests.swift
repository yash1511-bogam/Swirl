import XCTest

/// A real download from the web with yt-dlp and FFmpeg inside the app: Big Buck Bunny, which is free to share.
/// Needs the tools (`Scripts/mobile-tools`) and a network. The torrent engine isn't started. With an address in
/// TEST_RUNNER_SWIRL_TEST_FILM it takes the film from there, such as from a server on this Mac.
@MainActor
final class VideoTests: XCTestCase {
  private var app: XCUIApplication!
  private let link = ProcessInfo.processInfo.environment["SWIRL_TEST_FILM"] ?? "https://archive.org/details/BigBuckBunny_124"

  override func setUp() async throws {
    continueAfterFailure = false
    app = XCUIApplication()
    app.launchArguments = [
      "-mediaOnly", "-hasCompletedOnboarding", "YES", "-firstTab", "media", "-AppleLanguages", "(en)", "-stalls", Self.folder.appending(path: "stalls.txt").path,
    ]
    app.launch()
  }

  private static let folder = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/screens/ios/video").standardized

  private func picture(_ name: String) {
    try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
    try? XCUIScreen.main.screenshot().pngRepresentation.write(to: Self.folder.appending(path: name + ".png"))
  }

  private func text(containing part: String) -> XCUIElement {
    app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
  }

  private func lookUp(_ name: String) {
    let field = app.textFields.firstMatch.exists ? app.textFields.firstMatch : app.textViews.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 20))
    // Right after launch a tap can come before the field is ready for it.
    for _ in 0..<4 where !app.keyboards.firstMatch.exists {
      field.tap()
      _ = app.keyboards.firstMatch.waitForExistence(timeout: 4)
    }
    field.typeText(link)
    app.buttons["Continue"].firstMatch.tap()
    let asked = Date.now
    // With the tools at hand it can have the answer before there's time to look.
    let isLooking = text(containing: "Looking up").waitForExistence(timeout: 5)
    picture(name + "-looking")
    let download = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Download File' OR label BEGINSWITH 'Download All'")).firstMatch
    XCTAssertTrue(isLooking || download.exists, "It says that it's looking")
    let found = download.waitForExistence(timeout: 150)
    picture(name + "-choices")
    print("\(name): asked at \(asked.formatted(date: .omitted, time: .standard)), answered after \(Int(Date.now.timeIntervalSince(asked))) s")
    XCTAssertTrue(found, "The link leads to something")
  }

  private func start(_ name: String) {
    let download = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Download File' OR label BEGINSWITH 'Download All'")).firstMatch
    for _ in 0..<4 where !download.isHittable { app.swipeUp() }
    download.tap()
    sleep(1)
    app.swipeDown()
    picture(name + "-started")
  }

  func testVideoThenAudio() {
    lookUp("video")
    // The smallest that's H.264 there. The one below is in a format that has to be converted, which simulators can't.
    let heights = app.buttons.allElementsBoundByIndex.compactMap { button in
      button.label.range(of: #"^\d+p"#, options: .regularExpression).flatMap { Int(button.label[$0].dropLast()) }.map { ($0, button) }
    }.filter { $0.0 >= 360 }
    if let smallest = heights.min(by: { $0.0 < $1.0 })?.1 {
      for _ in 0..<3 where !smallest.isHittable { app.swipeUp() }
      smallest.tap()
    }
    picture("video-smallest")
    start("video")

    let row = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'buck bunny'")).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 20), "It's in the list")
    let isMoving = NSPredicate(format: "label CONTAINS '%'")
    expectation(for: isMoving, evaluatedWith: row)
    waitForExpectations(timeout: 120)
    picture("video-progress")

    // Swiping right across it pauses, and again resumes.
    func swipeAcross() {
      row.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        .press(forDuration: 0.03, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)), withVelocity: 700, thenHoldForDuration: 0.2)
    }
    // Only with enough left to do: a fast connection may be done before the finger is.
    let percent = row.label.range(of: #"\d+%"#, options: .regularExpression).flatMap { Int(row.label[$0].dropLast()) } ?? 0
    if percent < 25 {
      // The simulator misses a quick finger now and then.
      let isPaused = NSPredicate(format: "label CONTAINS 'Paused'")
      for _ in 0..<3 where !isPaused.evaluate(with: row) {
        swipeAcross()
        sleep(2)
      }
      XCTAssertTrue(isPaused.evaluate(with: row), "Swiping pauses")
      picture("video-paused")
      for _ in 0..<3 where isPaused.evaluate(with: row) {
        swipeAcross()
        sleep(2)
      }
      XCTAssertFalse(isPaused.evaluate(with: row), "Swiping again resumes")
    }
    // A finished one says what it is and how large. An error does neither.
    let isDone = NSPredicate(format: "label CONTAINS 'MP4' AND (label CONTAINS ' MB' OR label CONTAINS ' kB') AND NOT (label CONTAINS '%') AND NOT (label CONTAINS 'Paused') AND NOT (label CONTAINS 'Converting')")
    expectation(for: isDone, evaluatedWith: row)
    waitForExpectations(timeout: 480)
    picture("video-finished")
    row.tap()
    XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 20), "The file plays")
    sleep(2)
    picture("video-playing")
    // Its controls leave by themselves, and a tap brings them back.
    let close = app.buttons["Close"].firstMatch
    for _ in 0..<4 where !close.exists {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).tap()
      _ = close.waitForExistence(timeout: 2)
    }
    close.tap()

    // A second lookup, after the tools have been used, and as sound.
    lookUp("audio")
    let audio = app.buttons["Audio"].firstMatch
    if audio.waitForExistence(timeout: 5) { audio.tap() }
    if app.buttons["MP3"].firstMatch.exists { app.buttons["MP3"].firstMatch.tap() }
    picture("audio-mp3")
    start("audio")
    let count = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'buck bunny' AND label CONTAINS 'MP3' AND NOT (label CONTAINS '%') AND NOT (label CONTAINS 'Waiting') AND NOT (label CONTAINS 'Converting')"))
    expectation(for: NSPredicate(format: "count >= 1"), evaluatedWith: count)
    waitForExpectations(timeout: 480)
    picture("audio-finished")
  }
}
