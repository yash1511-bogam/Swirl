import Foundation
import Testing

@testable import BenchKit
@testable import BenchScenarios

/// The roadmap's targets: a run says whether it reached them, by the median of its repetitions, and one that didn't finish
/// or didn't measure the number missed it. And what the measurements that have targets read.
@Suite("Targets")
struct TargetTests {
  private let share = BenchTarget("utpShare", .atLeast, 80, unit: "%", source: "a test's own goal")

  private func run(_ value: Double?, repetition: Int, failure: String? = nil) -> BenchRun {
    var run = BenchRun(scenario: "utp-speed", repetition: repetition, failure: failure)
    if let value { run.metrics = [.other("utpShare", value, unit: "%", better: .higher)] }
    run.targets = [share]
    return run
  }

  @Test func theMedianOfTheRepetitionsDecides() {
    let passed = ComparisonTests.results([run(70, repetition: 1), run(85, repetition: 2), run(90, repetition: 3)])
    #expect(passed.targets.count == 1)
    #expect(passed.targets.first?.measured == 85)
    #expect(passed.missedTargets.isEmpty)
    let missed = ComparisonTests.results([run(70, repetition: 1), run(75, repetition: 2), run(90, repetition: 3)])
    #expect(missed.missedTargets.map(\.target) == [share])
  }

  @Test func whatWasntMeasuredIsMissed() {
    let failed = ComparisonTests.results([run(nil, repetition: 1, failure: "It didn't finish")])
    #expect(failed.targets.first?.measured == nil)
    #expect(failed.missedTargets.count == 1)
    let silent = ComparisonTests.results([run(nil, repetition: 1)])
    #expect(silent.missedTargets.count == 1)
  }

  @Test func bothWaysAndTheEdge() {
    let most = BenchTarget("timePerOperation", .atMost, 0.000_01, unit: "s", source: "a test's own goal")
    #expect(most.isMet(by: 0.000_01) && most.isMet(by: 0.000_002) && !most.isMet(by: 0.000_011))
    #expect(share.isMet(by: 80) && !share.isMet(by: 79.9) && !share.isMet(by: .nan))
    #expect(most.text == "at most 10.00 µs")
  }

  @Test func targetsSurviveTheResultsFileAndOldFilesHaveNone() throws {
    let results = ComparisonTests.results([run(85, repetition: 1)])
    let decoded = try BenchResults.decode(try results.encoded())
    #expect(decoded.runs.first?.targets == [share])
    // A file of an earlier version, without targets, still opens.
    var old = results
    old.runs[0].targets = nil
    let reopened = try BenchResults.decode(try old.encoded())
    #expect(reopened.runs.first?.targets == nil && reopened.targets.isEmpty)
  }

  @Test func theReportSaysPassedOrMissed() {
    let text = Report.markdown(ComparisonTests.results([run(70, repetition: 1)]))
    #expect(text.contains("### Targets"))
    #expect(text.contains("**missed**"))
    #expect(Report.markdown(ComparisonTests.results([run(85, repetition: 1)])).contains("| passed |"))
  }

  @Test func theScenariosHaveTheRoadmapsTargets() {
    let full = ScenarioOptions(size: .full)
    #expect(Catalog.make(.utpSpeed, options: full).targets.map(\.metric) == ["utpShare"])
    #expect(Catalog.make(.utpSpeed, options: full).transports == [.onlyTCP, .onlyUTP])
    #expect(Catalog.make(.webDownload, options: full).targets.map(\.metric) == ["shareOfAria2"])
    #expect(Catalog.make(.webNetworkChange, options: full).web?.changeAt == 0.4)
    #expect(Catalog.make(.webNetworkChange, options: full).targets.first?.value == 2)
  }

  // MARK: What they read

  @Test func theWebServerReadsRequestsStrictly() {
    #expect(WebServer.parse("GET /file.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=100-199") == WebServer.Request(method: "GET", path: "/file.bin", range: (100, 199)))
    #expect(WebServer.parse("GET /file.bin HTTP/1.1\r\nrange: bytes=4096-")?.range?.last == nil)
    #expect(WebServer.parse("GET /file.bin HTTP/1.1\r\nRange: bytes=0-1,5-9") == nil)
    #expect(WebServer.parse("GET /file.bin HTTP/1.1\r\nRange: bytes=-500") == nil)
    #expect(WebServer.parse("GET /file.bin HTTP/1.1\r\nRange: bytes=5-x") == nil)
    #expect(WebServer.parse("GET /file.bin") == nil)
    #expect(WebServer.parse("") == nil)
  }

  @Test func theWebServerServesWhatItSaysItsFileIs() throws {
    let server = try WebServer(size: 3 << 20, seed: 5, rate: nil)
    defer { server.close() }
    let whole = server.bytes(at: 0, count: 3 << 20)
    #expect(server.bytes(at: 1_000_000, count: 64) == whole.subdata(in: 1_000_000..<1_000_064))
    #expect(server.sha256().count == 64)
    #expect(server.recoveryTime() == nil)
  }

  @Test func aDevicesNumberIsReadFromTheInstrumentationsOutput() {
    let output = """
      INSTRUMENTATION_STATUS: class=app.bitrig.swirl.BlocklistLoadTest
      INSTRUMENTATION_STATUS: swirl.blocklist.loadSeconds=0.8125
      INSTRUMENTATION_STATUS_CODE: 2
      """
    #expect(AndroidMeasurement.parseStatus(output, key: "swirl.blocklist.loadSeconds") == 0.8125)
    #expect(AndroidMeasurement.parseStatus("INSTRUMENTATION_STATUS: swirl.blocklist.loadSeconds=-1", key: "swirl.blocklist.loadSeconds") == nil)
    #expect(AndroidMeasurement.parseStatus("INSTRUMENTATION_STATUS: other=3", key: "swirl.blocklist.loadSeconds") == nil)
  }

  @Test func digestsAreReadAsHexadecimal() {
    #expect(WebSubject.hexBytes("00ff10") == Data([0, 255, 16]))
    #expect(WebSubject.hexBytes("0g") == nil && WebSubject.hexBytes("abc") == nil)
  }
}
