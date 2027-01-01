import XCTest

/// What the iPhone and iPad app costs: starting, opening the list of transfers, scrolling it, and sitting still with it on
/// the screen. Xcode keeps a baseline for each number and each device, and says when one gets worse.
///
/// With the library that `Packages/TorrentKit/Benchmarks/Scripts/ios-library.sh` puts into the app, the list is that of 5,000
/// transfers, like the Mac's cold start. Without it, it's whatever the app has.
///
/// A simulator is enough to see starting, frames, processor time and memory change. Energy needs a real iPhone and
/// Instruments' Power Profiler, and numbers that count need a Release build: see Docs/PERFORMANCE.md.
@MainActor
final class PerformanceTests: XCTestCase {
  override func setUp() async throws {
    continueAfterFailure = false
  }

  private func app() -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-hasCompletedOnboarding", "YES", "-AppleLanguages", "(en)", "-haptics", "NO"]
    return app
  }

  /// The first card of the list.
  private func card(_ app: XCUIApplication) -> XCUIElement { app.descendants(matching: .any).matching(identifier: "card").firstMatch }

  /// The list itself: SwiftUI makes it a collection view or a scroll view.
  private func list(_ app: XCUIApplication) -> XCUIElement {
    app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
  }

  private func options(_ count: Int, manually: Bool = false) -> XCTMeasureOptions {
    let options = XCTMeasureOptions()
    options.iterationCount = count
    if manually { options.invocationOptions = [.manuallyStop] }
    return options
  }

  /// How many transfers the library has, as the script that put it there said.
  private var transfers: Int? { ProcessInfo.processInfo.environment["SWIRL_LIBRARY"].flatMap { Int($0) } }

  func testStarting() {
    measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options(5)) { app().launch() }
  }

  /// From starting until the first transfer is on the screen: what someone waits for.
  func testOpeningTheList() {
    let app = app()
    var seconds: [Double] = []
    measure(metrics: [XCTClockMetric()], options: options(5, manually: true)) {
      let start = ContinuousClock.now
      app.launch()
      XCTAssertTrue(card(app).waitForExistence(timeout: 120), "No transfer on the screen")
      let elapsed = ContinuousClock.now - start
      stopMeasuring()
      seconds.append(Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
      app.terminate()
    }
    PerformanceRecord.write("ios.open-list", metric: "timeToList", seconds: seconds, transfers: transfers)
  }

  /// How long frames came late while the list was dragged and while it slid on, per second of each.
  func testScrollingTheList() {
    let app = app()
    app.launch()
    XCTAssertTrue(card(app).waitForExistence(timeout: 120), "No transfer on the screen")
    let list = list(app)
    measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options(5, manually: true)) {
      for _ in 0..<4 { list.swipeUp(velocity: .fast) }
      stopMeasuring()
      for _ in 0..<4 { list.swipeDown(velocity: .fast) }
    }
  }

  /// Sitting on the list for half a minute: the processor time is the closest a simulator gets to energy.
  func testSittingStill() {
    let app = app()
    app.launch()
    XCTAssertTrue(card(app).waitForExistence(timeout: 120), "No transfer on the screen")
    sleep(5)
    measure(metrics: [XCTCPUMetric(application: app), XCTMemoryMetric(application: app), XCTStorageMetric(application: app)], options: options(3)) {
      sleep(30)
    }
  }
}

/// The opening times in the format of Packages/TorrentKit/Benchmarks, so that `swirl-bench report` and `compare` read them:
/// `build/benchmarks/ios-ui.json`. XCTest keeps its own numbers in the test results, where these can't be read from.
enum PerformanceRecord {
  struct Results: Encodable {
    var format = 1
    var date = Date()
    var machine: Machine
    var build: Build
    var settings: Settings
    var clients: [String] = []
    var runs: [Run]
  }

  struct Machine: Encodable {
    var label, model, chip: String
    var performanceCores = 0, efficiencyCores = 0
    var memory: UInt64
    var system: String
    var thermalState: String
    var lowPowerMode: Bool
  }

  struct Build: Encodable {
    var commit = "unknown"
    var configuration: String
  }

  struct Settings: Encodable {
    var size = "ios"
    var repetitions: Int
    var scenarios: [String]
    var clients = ["swirl"]
    var line = ""
    var checkData = ""
  }

  struct Run: Encodable {
    var scenario: String
    var client = "swirl"
    var variant: String
    var repetition = 1
    var metrics: [Metric]
    var notes: [String]
  }

  struct Metric: Encodable {
    var name: String
    var value: Double
    var unit = "s"
    var kind = "time"
    var better = "lower"
  }

  private static let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../build/benchmarks/ios-ui.json").standardized

  @MainActor
  static func write(_ scenario: String, metric: String, seconds: [Double], transfers: Int?) {
    guard !seconds.isEmpty else { return }
    let sorted = seconds.sorted()
    let median = sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    let environment = ProcessInfo.processInfo.environment
    let model = environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model
    let isSimulator = environment["SIMULATOR_MODEL_IDENTIFIER"] != nil
    let thermal: String =
      switch ProcessInfo.processInfo.thermalState {
      case .nominal: "nominal"
      case .fair: "fair"
      case .serious: "serious"
      case .critical: "critical"
      @unknown default: "unknown"
      }
    let results = Results(
      machine: Machine(
        label: "ios-\(model)", model: model, chip: isSimulator ? "simulator" : "device", memory: ProcessInfo.processInfo.physicalMemory,
        system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)", thermalState: thermal,
        lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled),
      build: Build(configuration: isDebug ? "debug" : "release"), settings: Settings(repetitions: seconds.count, scenarios: [scenario]),
      runs: [
        Run(
          scenario: scenario, variant: transfers.map { "\($0) transfers" } ?? "", metrics: [Metric(name: metric, value: median)],
          notes: ["\(seconds.count) launches, from \(String(format: "%.2f", sorted[0])) to \(String(format: "%.2f", sorted[sorted.count - 1])) s"])
      ])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data = try? encoder.encode(results) else { return }
    try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }

  /// Whether the app under test is a debug build: its launch arguments for samples only work there. A test can't ask the
  /// app, so this goes by the test runner, which is built the same way.
  private static var isDebug: Bool {
    #if DEBUG
    true
    #else
    false
    #endif
  }
}
