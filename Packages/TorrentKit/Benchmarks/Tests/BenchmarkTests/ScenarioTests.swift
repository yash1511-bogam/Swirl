import Foundation
import Testing
import TorrentCore

@testable import BenchKit
@testable import BenchScenarios
@testable import BenchSwarm

@Suite("Scenarios")
struct CatalogTests {
  @Test(arguments: ScenarioName.allCases, Size.allCases)
  func everyScenarioIsComplete(name: ScenarioName, size: Size) throws {
    let scenario = Catalog.make(name, options: ScenarioOptions(size: size))
    #expect(scenario.timeout > 0)
    try scenario.fixture?.validate()
    switch scenario.role {
    case .download, .cloud, .playback: #expect(scenario.fixture != nil && (!scenario.peers.isEmpty || !scenario.transports.isEmpty))
    case .seed: #expect(scenario.library != nil && scenario.peers.allSatisfy { $0.role == .leecher } && scenario.window > 0)
    case .idle: #expect(scenario.library != nil && scenario.window > 0)
    case .check, .open: #expect(scenario.library != nil && scenario.expected != nil)
    case .prepare: Issue.record("A scenario that only prepares")
    case .web: #expect(scenario.web != nil && !scenario.targets.isEmpty)
    }
  }

  @Test func theSizesOfRoadmapQ2() {
    let full = ScenarioOptions(size: .full)
    #expect(Catalog.make(.slowPeers, options: full).peers.count == 200)
    #expect(Catalog.make(.seedingTo100, options: full).peers.count == 100)
    #expect(Catalog.make(.idleSeeds, options: full).expected == 1_000)
    #expect(Catalog.make(.coldStart, options: full).expected == 5_000)
    #expect(Catalog.make(.check, options: full).fixture?.totalSize == 100 << 30)
    #expect(Catalog.make(.smallFiles, options: full).fixture?.files.count == 10_000)
    #expect(Catalog.make(.fastSeed, options: full).peers.count == 1)
  }

  @Test func scenariosAreTheSameEveryTime() {
    let a = Catalog.make(.slowPeers, options: ScenarioOptions(size: .full)), b = Catalog.make(.slowPeers, options: ScenarioOptions(size: .full))
    #expect(a.peers == b.peers)
    #expect(Catalog.smallFiles(2_000) == Catalog.smallFiles(2_000))
    #expect(Catalog.idleSeed(3) != Catalog.idleSeed(4))
  }

  @Test func slowPeersHaveEveryPieceBetweenThem() {
    let peers = Catalog.slowPeers(200)
    #expect(peers.contains { $0.have >= 1 })
    #expect(peers.allSatisfy { ($0.rate ?? 0) >= 32_768 && ($0.rate ?? 0) <= 98_304 && $0.latencyMs >= 40 && $0.latencyMs <= 250 })
  }

  @Test func theComparisonGoesThroughATrackerOnALine() {
    let scenario = Catalog.make(.fastSeed, options: ScenarioOptions(size: .quick, line: LineProfile.named("1gbit"), viaTracker: true))
    #expect(scenario.viaTracker)
    #expect(scenario.line?.rate == 125_000_000)
    #expect(scenario.variant == "line 1gbit, tracker")
    #expect(Catalog.make(.fastSeed, options: ScenarioOptions(size: .quick)).variant.isEmpty)
  }

  @Test func onlySomeCanBeComparedWithOtherClients() {
    #expect(ScenarioName.allCases.filter(\.isComparable) == [.fastSeed, .slowPeers, .seedingTo100, .smallFiles])
  }

  @Test func generatedTransfersAreTorrentsTheEngineReads() throws {
    var generator = SeededGenerator(seed: 1)
    for index in 0..<8 {
      let metainfo = try Metainfo(data: LibraryMaker.transfer(index, using: &generator))
      #expect(metainfo.info.pieceCount > 0)
      #expect(metainfo.info.totalSize >= 99_000_000)
      #expect(metainfo.info.isMultiFile == (index % 4 == 3))
    }
  }
}

@Suite("Numbers from a run")
struct MetricsTests {
  static func counters(_ time: UInt64, cpu: Double, footprint: UInt64, threads: Int = 10, diskWritten: UInt64 = 0) -> ProcessCounters {
    ProcessCounters(
      time: time, cpu: cpu, footprint: footprint, peakFootprint: footprint, diskRead: 0, diskWritten: diskWritten, logicalWrites: 0, wakeups: 0,
      instructions: 0, cycles: 0, energy: 0, threads: threads, openFiles: 5, started: 0)
  }

  @Test func aDownload() throws {
    let scenario = Catalog.make(.fastSeed, options: ScenarioOptions(size: .quick))
    var record = RunRecord()
    let second: UInt64 = 1_000_000_000
    record.marks["added"] = ChildEvent(.mark, name: "added", time: 10 * second, counters: Self.counters(10 * second, cpu: 1, footprint: 50 << 20))
    record.marks["completed"] = ChildEvent(
      .mark, name: "completed", time: 14 * second, counters: Self.counters(14 * second, cpu: 3, footprint: 80 << 20, diskWritten: 1 << 30),
      values: ["bytes": 1e9])
    record.firstBlock = 10 * second + 500_000_000
    record.settleStart = 14 * second
    record.settleEnd = 24 * second
    record.samples = (14...24).map { Self.counters(UInt64($0) * second, cpu: 3, footprint: $0 < 19 ? 90 << 20 : 60 << 20) }
    record.last = Self.counters(24 * second, cpu: 3, footprint: 60 << 20)
    let metrics = Dictionary(Metrics.compute(scenario, record).metrics.map { ($0.name, $0.value) }) { first, _ in first }
    // A gigabyte in 3.5 seconds from the first byte, 2 seconds of processor time for it.
    #expect(abs((metrics["speed"] ?? 0) - 1e9 / 3.5) < 1)
    #expect(metrics["duration"] == 4)
    #expect(metrics["timeToFirstByte"] == 0.5)
    #expect(metrics["cpuPerGB"] == 2)
    #expect(metrics["memoryPeak"] == Double(90 << 20))
    #expect(metrics["memoryLasting"] == Double(60 << 20))
    #expect(metrics["diskWritten"] == Double(1 << 30))
  }

  @Test func idleSeedsOverTheirWindow() {
    let scenario = Catalog.make(.idleSeeds, options: ScenarioOptions(size: .quick))
    var record = RunRecord()
    let second: UInt64 = 1_000_000_000
    record.marks["opened"] = ChildEvent(.mark, name: "opened", time: 3 * second, counters: Self.counters(3 * second, cpu: 2, footprint: 100 << 20), values: ["seeding": 200])
    record.windowStart = Self.counters(20 * second, cpu: 10, footprint: 120 << 20)
    record.windowEnd = Self.counters(40 * second, cpu: 10.2, footprint: 120 << 20)
    record.samples = (20...40).map { Self.counters(UInt64($0) * second, cpu: 10, footprint: 120 << 20) }
    let metrics = Dictionary(Metrics.compute(scenario, record).metrics.map { ($0.name, $0.value) }) { first, _ in first }
    // 0.2 seconds in 20: 1 % of a core.
    #expect(abs((metrics["cpuPercent"] ?? 0) - 1) < 1e-9)
    #expect(metrics["memoryLasting"] == Double(120 << 20))
    #expect(metrics["timeToOpen"] == 3)
  }

  @Test func aRunWithoutItsMarksHasNoNumbersForThem() {
    let scenario = Catalog.make(.check, options: ScenarioOptions(size: .quick))
    let metrics = Metrics.compute(scenario, RunRecord()).metrics
    #expect(!metrics.contains { $0.name == "duration" })
  }
}

@Suite("What other programs say")
struct ParsingTests {
  @Test func androidStarts() {
    #expect(AndroidMeasurement.parseLaunch("Starting: Intent { }\nStatus: ok\nLaunchState: COLD\nActivity: app.bitrig.swirl/.MainActivity\nTotalTime: 812\nWaitTime: 815\nComplete") == 0.812)
    #expect(AndroidMeasurement.parseLaunch("Error: Activity not started") == nil)
    #expect(AndroidMeasurement.parseLaunch("TotalTime: -5") == nil)
  }

  @Test func androidDrawsItsList() {
    let package = "app.bitrig.swirl"
    let log = """
      --------- beginning of main
      01-31 10:00:01.234  1000  1500 I ActivityTaskManager: Displayed app.bitrig.swirl/.MainActivity: +812ms
      01-31 10:00:01.900  1000  1500 I ActivityTaskManager: Fully drawn app.bitrig.swirl/.MainActivity: +1s234ms
      """
    #expect(AndroidMeasurement.parseFullyDrawn(log, package: package) == 1.234)
    #expect(AndroidMeasurement.parseFullyDrawn("I ActivityManager: Fully drawn app.bitrig.swirl/.MainActivity: +834ms", package: package) == 0.834)
    #expect(AndroidMeasurement.parseFullyDrawn("I ActivityTaskManager: Fully drawn app.bitrig.swirl/.MainActivity: +1m2s5ms", package: package) == 62.005)
    #expect(AndroidMeasurement.parseFullyDrawn("I ActivityTaskManager: Fully drawn com.other/.Main: +834ms", package: package) == nil)
    for broken in ["Fully drawn app.bitrig.swirl/.MainActivity: +", "Fully drawn app.bitrig.swirl/.MainActivity: +12", "Fully drawn app.bitrig.swirl/.MainActivity: +5x",
      "Fully drawn app.bitrig.swirl/.MainActivity: +99999999999ms", "Fully drawn app.bitrig.swirl/.MainActivity: +11m"] {
      #expect(AndroidMeasurement.parseFullyDrawn(broken, package: package) == nil)
    }
  }

  @Test func androidFrames() {
    let output = """
      ** Graphics info for pid 1234 [app.bitrig.swirl] **
      Total frames rendered: 1200
      Janky frames: 36 (3.00%)
      Janky frames (legacy): 50 (4.17%)
      50th percentile: 7ms
      90th percentile: 11ms
      95th percentile: 14ms
      99th percentile: 32ms
      """
    let stats = AndroidMeasurement.parseFrames(output)
    #expect(stats == AndroidMeasurement.FrameStats(total: 1_200, jankyPercent: 3, p50: 7, p90: 11, p95: 14, p99: 32))
    #expect(AndroidMeasurement.parseFrames("nothing here") == AndroidMeasurement.FrameStats())
  }

  @Test func androidProcessTime() {
    // The name has a space and a parenthesis of its own.
    let stat = "1234 (app.bitrig (x)) S 1 1234 0 0 -1 1077952832 9000 0 12 0 4500 700 0 0 20 0 40 0 123456"
    #expect(AndroidMeasurement.parseProcessTicks(stat) == 5_200)
    #expect(AndroidMeasurement.parseProcessTicks("garbage") == nil)
    #expect(AndroidMeasurement.parseProcessTicks("1 (x) S 1 2") == nil)
  }

  @Test func androidMemoryAndBattery() {
    #expect(AndroidMeasurement.parseMemory("  App Summary\n  TOTAL PSS:   204800   TOTAL RSS:   300000") == 204_800 * 1_024)
    #expect(AndroidMeasurement.parseMemory("no totals") == nil)
    #expect(AndroidMeasurement.parseMemoryTotal("MemTotal:        7812345 kB\nMemFree: 1 kB") == 7_812_345 * 1_024)
    #expect(AndroidMeasurement.parseUserID("  userId=10123\n  pkg=Package{}") == 10_123)
    #expect(AndroidMeasurement.parsePower("Estimated power use (mAh):\n    UID u0a123: 4.56 ( cpu=4.0 )\n    UID u0a124: 9.9", uid: 10_123) == 4.56)
    #expect(AndroidMeasurement.parsePower("UID u0a123: lots", uid: 10_123) == nil)
    #expect(AndroidMeasurement.parseScreenSize("Physical size: 1080x2400\nOverride size: 720x1600")! == (720, 1_600))
    #expect(AndroidMeasurement.parseScreenSize("Physical size: 99999x1") == nil)
  }

  @Test func qBittorrentSettingsAreChangedInPlace() {
    let text = "[BitTorrent]\nSession\\Port=6881\n\n[WebUI]\nPort=8080"
    let changed = QBittorrentClient.setting("Port", "9999", section: "WebUI", in: text)
    #expect(changed.contains("[WebUI]\nPort=9999"))
    #expect(changed.contains("Session\\Port=6881"))
    let added = QBittorrentClient.setting("Session\\TempPathEnabled", "false", section: "BitTorrent", in: text)
    #expect(added.contains("[BitTorrent]\nSession\\TempPathEnabled=false"))
    #expect(QBittorrentClient.setting("Enabled", "true", section: "Missing", in: text).hasSuffix("[Missing]\nEnabled=true\n"))
  }

  @Test func q1sSettingsAreTheBase() {
    let base = QBittorrentClient.baseSettings()
    #expect(base.contains("MultiConnectionsPerIp=true"))
    #expect(base.contains("DHTEnabled=false"))
  }

  @Test func streamHeadersEndWithAnEmptyLine() {
    #expect(Player.Connection.headerEnd(Array("HTTP/1.1 206 Partial Content\r\nContent-Length: 5\r\n\r\nhello".utf8)) == 51)
    #expect(Player.Connection.headerEnd(Array("HTTP/1.1 206".utf8)) == nil)
  }
}
