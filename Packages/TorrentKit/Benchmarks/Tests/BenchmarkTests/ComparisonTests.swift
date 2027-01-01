import Foundation
import Testing

@testable import BenchKit

@Suite("The alarm")
struct ComparisonTests {
  static let machine = MachineInfo(
    label: "bench", model: "Mac16,10", chip: "Apple M4", performanceCores: 4, efficiencyCores: 6, memory: 16 << 30, system: "26.2 (25C56)",
    thermalState: "nominal", lowPowerMode: false, onBattery: false)

  static func results(_ runs: [BenchRun], scenarios: [String] = ["fast-seed", "micro"], machine: MachineInfo = ComparisonTests.machine, size: String = "full") -> BenchResults {
    BenchResults(
      machine: machine, build: BuildInfo(commit: "abc", configuration: "release"),
      settings: BenchSettings(size: size, repetitions: 3, scenarios: scenarios, clients: ["swirl"], line: "1gbit", checkData: "sparse"), runs: runs)
  }

  static func fastSeed(speed: Double, memory: Double, threads: Double = 20, repetition: Int = 1) -> BenchRun {
    BenchRun(
      scenario: "fast-seed", repetition: repetition,
      metrics: [.speed("speed", bytesPerSecond: speed), .memory("memoryPeak", bytes: memory), .other("threadsPeak", threads, unit: "threads")])
  }

  @Test func sameNumbersRaiseNoAlarm() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let comparison = try Comparison(current: baseline, baseline: baseline)
    #expect(!comparison.raisesAlarm)
    #expect(comparison.findings.allSatisfy { $0.verdict == .unchanged || $0.verdict == .informational })
  }

  @Test func fivePercentSlowerIsAllowedAndMoreIsNot() throws {
    let baseline = Self.results([Self.fastSeed(speed: 105e6, memory: 200e6)])
    // 105 / 100.5 is 4.5 % more time for the same bytes.
    let fine = try Comparison(current: Self.results([Self.fastSeed(speed: 100.5e6, memory: 200e6)]), baseline: baseline)
    #expect(!fine.raisesAlarm)
    // 105 / 99.5 is 5.5 % more time.
    let slower = try Comparison(current: Self.results([Self.fastSeed(speed: 99.5e6, memory: 200e6)]), baseline: baseline)
    #expect(slower.raisesAlarm)
    #expect(slower.regressions.map(\.key.metric) == ["speed"])
  }

  @Test func tenPercentMoreMemoryIsAllowedAndMoreIsNot() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    #expect(try !Comparison(current: Self.results([Self.fastSeed(speed: 100e6, memory: 219e6)]), baseline: baseline).raisesAlarm)
    let more = try Comparison(current: Self.results([Self.fastSeed(speed: 100e6, memory: 221e6)]), baseline: baseline)
    #expect(more.regressions.map(\.key.metric) == ["memoryPeak"])
  }

  @Test func threadsAreShownButNeverAnAlarm() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6, threads: 10)])
    let comparison = try Comparison(current: Self.results([Self.fastSeed(speed: 100e6, memory: 200e6, threads: 40)]), baseline: baseline)
    #expect(!comparison.raisesAlarm)
    #expect(comparison.findings.first { $0.key.metric == "threadsPeak" }?.verdict == .informational)
  }

  @Test func theMedianCountsNotOneBadRun() throws {
    let baseline = Self.results((1...3).map { Self.fastSeed(speed: 100e6, memory: 200e6, repetition: $0) })
    let current = Self.results([
      Self.fastSeed(speed: 100e6, memory: 200e6, repetition: 1), Self.fastSeed(speed: 50e6, memory: 200e6, repetition: 2),
      Self.fastSeed(speed: 101e6, memory: 200e6, repetition: 3),
    ])
    #expect(try !Comparison(current: current, baseline: baseline).raisesAlarm)
  }

  @Test func aChangeThatSomeRepetitionsDontShowIsNotCounted() throws {
    let baseline = Self.results([95e6, 100e6, 105e6].enumerated().map { Self.fastSeed(speed: $1, memory: 200e6, repetition: $0 + 1) })
    // The median takes 10 % longer, but one repetition was as fast as the baseline's median.
    let noisy = try Comparison(
      current: Self.results([88e6, 91e6, 100e6].enumerated().map { Self.fastSeed(speed: $1, memory: 200e6, repetition: $0 + 1) }), baseline: baseline)
    #expect(!noisy.raisesAlarm)
    #expect(noisy.findings.first { $0.key.metric == "speed" }?.verdict == .unconfirmed)
    // Every repetition slower: that's the code.
    let slower = try Comparison(
      current: Self.results([88e6, 91e6, 93e6].enumerated().map { Self.fastSeed(speed: $1, memory: 200e6, repetition: $0 + 1) }), baseline: baseline)
    #expect(slower.regressions.map(\.key.metric) == ["speed"])
  }

  @Test func onlyWhatsWorseBothTimesCounts() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let first = try Comparison(current: Self.results([Self.fastSeed(speed: 80e6, memory: 200e6)]), baseline: baseline)
    // Measured again, the speed is back, and the memory looks worse instead: neither was worse twice.
    let other = try Comparison(current: Self.results([Self.fastSeed(speed: 100e6, memory: 230e6)]), baseline: baseline)
    let confirmed = first.confirmed(by: other)
    #expect(!confirmed.raisesAlarm)
    #expect(confirmed.findings.first { $0.key.metric == "memoryPeak" }?.verdict == .unconfirmed)
    let slowerAgain = try Comparison(current: Self.results([Self.fastSeed(speed: 81e6, memory: 200e6)]), baseline: baseline)
    #expect(first.confirmed(by: slowerAgain).regressions.map(\.key.metric) == ["speed"])
  }

  @Test func aRunThatFailedRaisesTheAlarm() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let current = Self.results([BenchRun(scenario: "fast-seed", failure: "It didn't finish within 900 seconds")])
    let comparison = try Comparison(current: current, baseline: baseline)
    #expect(comparison.raisesAlarm)
    #expect(comparison.failures.count == 1)
    #expect(comparison.findings.contains { $0.verdict == .missing })
  }

  @Test func scenariosThatWerentAskedForArentMissing() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6), BenchRun(scenario: "check", metrics: [.time("duration", seconds: 50)])])
    let current = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)], scenarios: ["fast-seed"])
    #expect(try !Comparison(current: current, baseline: baseline).raisesAlarm)
  }

  @Test func otherClientsDontRaiseTheAlarm() throws {
    var slow = Self.fastSeed(speed: 10e6, memory: 900e6)
    slow.client = "qbittorrent"
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6), Self.fastSeed(speed: 100e6, memory: 200e6)])
    let current = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6), slow])
    #expect(try !Comparison(current: current, baseline: baseline).raisesAlarm)
  }

  @Test func improvementsAreNamed() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let comparison = try Comparison(current: Self.results([Self.fastSeed(speed: 120e6, memory: 150e6)]), baseline: baseline)
    #expect(comparison.findings.filter { $0.verdict == .improvement }.count == 2)
  }

  @Test func onlyTheSameMachineCanBeCompared() {
    var other = Self.machine
    other.chip = "Apple M2"
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let current = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)], machine: other)
    #expect(throws: Comparison.Problem.self) { try Comparison(current: current, baseline: baseline) }
    #expect(throws: Never.self) { try Comparison(current: current, baseline: baseline, allowOtherMachine: true) }
  }

  @Test func onlyTheSameSizeCanBeCompared() {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let current = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)], size: "quick")
    #expect(throws: Comparison.Problem.self) { try Comparison(current: current, baseline: baseline) }
  }

  @Test func changesAreMeasuredInTime() {
    // Twice the speed is half the time; half the speed twice the time.
    #expect(Comparison.change(from: 100, to: 200, better: .higher) == -0.5)
    #expect(Comparison.change(from: 100, to: 50, better: .higher) == 1)
    #expect(Comparison.change(from: 2, to: 3, better: .lower) == 0.5)
    #expect(Comparison.change(from: 0, to: 0, better: .lower) == 0)
  }

  @Test func theReportNamesWhatGotWorse() throws {
    let baseline = Self.results([Self.fastSeed(speed: 100e6, memory: 200e6)])
    let comparison = try Comparison(current: Self.results([Self.fastSeed(speed: 80e6, memory: 200e6)]), baseline: baseline)
    let text = Report.markdown(comparison, thresholds: Comparison.Thresholds())
    #expect(text.contains("**Alarm:**"))
    #expect(text.contains("| fast-seed | speed | 100 MB/s | 80.0 MB/s | +25.0 % | worse |"))
  }
}
