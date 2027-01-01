import Foundation
import Testing

@testable import BenchKit

@Suite("Results files")
struct ResultsTests {
  static let sample = ComparisonTests.results([
    ComparisonTests.fastSeed(speed: 812e6, memory: 210e6), BenchRun(scenario: "check", notes: ["sparse"], failure: "No “checked” within 3660 seconds"),
  ])

  @Test func roundTripsWithoutLosingAnything() throws {
    let decoded = try BenchResults.decode(try Self.sample.encoded())
    #expect(decoded.runs.count == 2)
    #expect(decoded.runs[0].metrics == Self.sample.runs[0].metrics)
    #expect(decoded.runs[1].failure == "No “checked” within 3660 seconds")
    #expect(decoded.machine == Self.sample.machine)
  }

  @Test func numbersThatArentNumbersAreLeftOutWhenWriting() throws {
    var results = Self.sample
    results.runs[0].metrics.append(BenchMetric("broken", .infinity, unit: "s", kind: .time, better: .lower))
    let decoded = try BenchResults.decode(try results.encoded())
    #expect(!decoded.runs[0].metrics.contains { $0.name == "broken" })
    #expect(decoded.runs[0].notes.contains { $0.contains("broken") })
  }

  @Test(arguments: [
    "", "{", "[]", "null", "{\"format\": 1}", "{\"format\": \"one\"}",
    // Truncated in the middle of a run.
    "{\"format\":1,\"date\":\"2026-12-27T09:41:00Z\",\"runs\":[{\"scenario\":\"fast-seed\",",
  ])
  func damagedFilesAreRefused(_ text: String) {
    #expect(throws: BenchResults.Problem.self) { try BenchResults.decode(Data(text.utf8)) }
  }

  @Test func filesFromAFutureVersionAreRefused() throws {
    var results = Self.sample
    results.format = 99
    let data = try results.encoded()
    #expect(throws: BenchResults.Problem.unsupportedFormat(99)) { try BenchResults.decode(data) }
  }

  @Test func implausibleAmountsAreRefused() throws {
    var results = Self.sample
    results.runs[0].scenario = String(repeating: "x", count: 5_000)
    #expect(throws: BenchResults.Problem.self) { try BenchResults.decode(try results.encoded()) }
    results = Self.sample
    results.runs[0].repetition = -1
    #expect(throws: BenchResults.Problem.self) { try BenchResults.decode(try results.encoded()) }
  }

  @Test func hugeFilesAreNotEvenRead() {
    let data = Data(count: BenchResults.sizeLimit + 1)
    #expect(throws: BenchResults.Problem.tooLarge(BenchResults.sizeLimit + 1)) { try BenchResults.decode(data) }
  }

  @Test func theSummaryTakesTheMedianOfRepetitionsAndLeavesOutFailures() {
    let results = ComparisonTests.results([
      ComparisonTests.fastSeed(speed: 100, memory: 1, repetition: 1), ComparisonTests.fastSeed(speed: 300, memory: 3, repetition: 2),
      ComparisonTests.fastSeed(speed: 200, memory: 2, repetition: 3), BenchRun(scenario: "fast-seed", repetition: 4, failure: "broken"),
    ])
    let speed = results.summary.first { $0.key.metric == "speed" }
    #expect(speed?.median == 200)
    #expect(speed?.minimum == 100)
    #expect(speed?.maximum == 300)
    #expect(speed?.count == 3)
  }

  @Test func eventsSurviveTheirWayThroughALine() throws {
    let event = ChildEvent(.mark, name: "completed", time: 42, values: ["bytes": 1e9, "broken": .nan], ports: [6881])
    let parsed = try #require(ChildEvent.parse(event.line()))
    #expect(parsed.kind == .mark)
    #expect(parsed.name == "completed")
    #expect(parsed.time == 42)
    #expect(parsed.values == ["bytes": 1e9])
    #expect(parsed.ports == [6881])
  }

  @Test(arguments: ["", "[trace] connect 127.0.0.1:6881 failed", "{\"kind\":\"nothing\"}", "{\"kind\":\"mark\"}", "{"])
  func linesThatArentEventsAreIgnored(_ line: String) {
    #expect(ChildEvent.parse(line) == nil)
  }

  @Test func overlongLinesAreIgnored() {
    #expect(ChildEvent.parse("{" + String(repeating: " ", count: ChildEvent.lineLimit) + "}") == nil)
  }
}

@Suite("Statistics and formatting")
struct StatsTests {
  @Test func medianAndPercentiles() {
    #expect(Stats.median([]) == 0)
    #expect(Stats.median([5]) == 5)
    #expect(Stats.median([1, 3, 2]) == 2)
    #expect(Stats.median([1, 2, 3, 4]) == 2.5)
    #expect(abs(Stats.percentile([1, 2, 3, 4, 5], 90) - 4.6) < 1e-9)
    #expect(Stats.median([1, .nan, 3]) == 2)
    #expect(Stats.medianAbsoluteDeviation([1, 2, 3, 4, 100]) == 1)
  }

  @Test func numbersAreWrittenTheWayPeopleReadThem() {
    #expect(Report.format(812_000_000, unit: "B/s") == "812 MB/s")
    #expect(Report.format(1_240_000, unit: "B") == "1.2 MB")
    #expect(Report.format(1.234, unit: "s") == "1.23 s")
    #expect(Report.format(0.0123, unit: "s") == "12.3 ms")
    #expect(Report.format(0.0000123, unit: "s") == "12.30 µs")
    #expect(Report.format(0.82, unit: "%") == "0.82 %")
    #expect(Report.format(.infinity, unit: "s") == "∞")
    #expect(Report.format(24, unit: "threads") == "24 threads")
  }

  @Test func machineLabelsAreSafeFileNames() {
    #expect(MachineInfo.safeLabel("Mac16,10") == "Mac16,10")
    #expect(MachineInfo.safeLabel("../../etc/passwd") == "..-..-etc-passwd")
    #expect(MachineInfo.safeLabel("..") == "machine")
    #expect(MachineInfo.safeLabel("") == "machine")
  }
}

@Suite("Command lines")
struct ArgumentsTests {
  @Test func optionsFlagsAndTheRest() throws {
    let arguments = try Arguments(
      ["fast-seed", "--size", "quick", "--others=qbittorrent,transmission", "--confirm", "check"], flags: ["confirm"], options: ["size", "others"])
    #expect(arguments.positional == ["fast-seed", "check"])
    #expect(arguments.value("size") == "quick")
    #expect(arguments.list("others") == ["qbittorrent", "transmission"])
    #expect(arguments.flag("confirm"))
  }

  @Test func mistakesAreSaidPlainly() {
    #expect(throws: Arguments.Problem.unknown("sise")) { try Arguments(["--sise", "quick"], flags: [], options: ["size"]) }
    #expect(throws: Arguments.Problem.missingValue("size")) { try Arguments(["--size"], flags: [], options: ["size"]) }
    #expect(throws: Arguments.Problem.invalid("repeat", "many")) {
      try Arguments(["--repeat", "many"], flags: [], options: ["repeat"]).int("repeat", default: 3)
    }
    #expect(throws: Arguments.Problem.invalid("repeat", "0")) {
      try Arguments(["--repeat", "0"], flags: [], options: ["repeat"]).int("repeat", default: 3, in: 1...50)
    }
  }
}
