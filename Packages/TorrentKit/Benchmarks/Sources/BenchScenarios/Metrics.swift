import BenchKit
import BenchSwarm
import Foundation

/// Everything one run left behind that a number is made from.
public struct RunRecord: Sendable {
  public var marks: [String: ChildEvent] = [:]
  public var samples: [ProcessCounters] = []
  /// What the simulated peers had done at the end.
  public var swarm = SwarmTotals()
  /// When the first block went or arrived at the simulated peers.
  public var firstBlock: UInt64?
  /// A stretch of time measured from outside, for scenarios that measure a steady state.
  public var windowStart: ProcessCounters?
  public var windowEnd: ProcessCounters?
  /// Bytes the simulated peers moved in that window.
  public var windowBytes: Double?
  /// After the work, before the end: where lasting memory is read.
  public var settleStart: UInt64?
  public var settleEnd: UInt64?
  public var player: PlayerResult?
  /// The last reading, right before the process was told to stop.
  public var last: ProcessCounters?

  public init() {}
}

/// Turns a run's record into its numbers. The same rules for Swirl and for the other clients.
public enum Metrics {
  public static func compute(_ scenario: Scenario, _ record: RunRecord, client: String = "swirl") -> (metrics: [BenchMetric], notes: [String]) {
    var metrics: [BenchMetric] = []
    var notes: [String] = []
    let marks = record.marks
    switch scenario.role {
    case .download, .cloud:
      guard let added = marks["added"], let completed = marks["completed"] else { break }
      let bytes = completed.values?["bytes"] ?? Double(scenario.fixture?.totalSize ?? 0)
      // At a destination, the speed is what arrived there; on a disk, what came from the peers.
      let first = scenario.role == .cloud ? completed.values?["firstArrival"].map { UInt64($0) } ?? record.firstBlock : record.firstBlock
      metrics.append(.time("duration", seconds: Monotonic.seconds(from: added.time, to: completed.time)))
      if let first {
        metrics.append(.time("timeToFirstByte", seconds: Monotonic.seconds(from: added.time, to: first)))
        let seconds = Monotonic.seconds(from: first, to: completed.time)
        if seconds > 0 { metrics.append(.speed("speed", bytesPerSecond: bytes / seconds)) }
      }
      if let start = added.counters, let end = completed.counters {
        let use = ProcessUse(from: start, to: end)
        if let cpu = BenchMetric.cpuPerGB(seconds: use.cpu, bytes: bytes) { metrics.append(cpu) }
        metrics.append(.other("diskWritten", Double(use.diskWritten), unit: "B"))
        if scenario.role == .cloud, use.diskWritten > 64 << 20 {
          notes.append("\(Report.format(Double(use.diskWritten), unit: "B")) went to the disk although the files went to the cloud.")
        }
      }
      if scenario.name == .smallFiles, let first, let count = scenario.fixture?.files.count {
        let seconds = Monotonic.seconds(from: first, to: completed.time)
        if seconds > 0 { metrics.append(.other("filesPerSecond", Double(count) / seconds, unit: "files/s", better: .higher)) }
      }
      if scenario.name == .slowPeers { metrics.append(.other("peersConnected", Double(record.swarm.connectionsMost), unit: "peers", better: .higher)) }
      if record.swarm.handshakesFailed > 0 {
        notes.append("\(record.swarm.handshakesFailed) connections to simulated peers ended before their handshake.")
      }
    case .seed:
      guard let start = record.windowStart, let end = record.windowEnd, let bytes = record.windowBytes else { break }
      let use = ProcessUse(from: start, to: end)
      if use.seconds > 0 { metrics.append(.speed("speed", bytesPerSecond: bytes / use.seconds)) }
      if let cpu = BenchMetric.cpuPerGB(seconds: use.cpu, bytes: bytes) { metrics.append(cpu) }
      metrics.append(.other("diskRead", Double(use.diskRead), unit: "B"))
      metrics.append(.other("peersConnected", Double(record.swarm.connectionsMost), unit: "peers", better: .higher))
      if let first = record.firstBlock, let added = marks["added"] {
        metrics.append(.time("timeToFirstByte", seconds: Monotonic.seconds(from: added.time, to: first)))
      }
    case .idle:
      guard let start = record.windowStart, let end = record.windowEnd else { break }
      let use = ProcessUse(from: start, to: end)
      metrics.append(BenchMetric("cpuPercent", use.cpuPercent, unit: "%", kind: .time, better: .lower))
      if use.seconds > 0 { metrics.append(.other("wakeupsPerSecond", Double(use.wakeups) / use.seconds, unit: "/s")) }
      metrics.append(.other("diskWritten", Double(use.diskWritten), unit: "B"))
      if let opened = marks["opened"], let started = opened.counters?.started {
        metrics.append(.time("timeToOpen", seconds: Monotonic.seconds(from: started, to: opened.time)))
      }
      if let seeding = marks["opened"]?.values?["seeding"], let expected = scenario.expected, Int(seeding) < expected {
        notes.append("\(Int(seeding)) of \(expected) were seeding when the library had opened.")
      }
    case .playback:
      guard let player = record.player else { break }
      if let value = player.firstByte { metrics.append(.time("timeToFirstByte", seconds: value)) }
      if let value = player.playing { metrics.append(.time("timeToPlayback", seconds: value)) }
      if let value = player.seekFirstByte { metrics.append(.time("seekToFirstByte", seconds: value)) }
      if let value = player.seekPlaying { metrics.append(.time("seekToPlayback", seconds: value)) }
      metrics.append(.other("stalled", player.stalled, unit: "s"))
      if player.stalled > 0.5 { notes.append(String(format: "The picture stood still for %.1f s while playing.", player.stalled)) }
      if let start = marks["added"]?.counters, let end = record.last {
        let use = ProcessUse(from: start, to: end)
        metrics.append(BenchMetric("cpuPercent", use.cpuPercent, unit: "%", kind: .time, better: .lower))
      }
    case .check:
      guard let started = marks["checkStarted"], let checked = marks["checked"] else { break }
      let bytes = checked.values?["bytes"] ?? 0
      let seconds = Monotonic.seconds(from: started.time, to: checked.time)
      metrics.append(.time("duration", seconds: seconds))
      if seconds > 0 { metrics.append(.speed("speed", bytesPerSecond: bytes / seconds)) }
      if let start = started.counters, let end = checked.counters {
        let use = ProcessUse(from: start, to: end)
        if let cpu = BenchMetric.cpuPerGB(seconds: use.cpu, bytes: bytes) { metrics.append(cpu) }
        metrics.append(.other("diskRead", Double(use.diskRead), unit: "B"))
      }
    case .open:
      guard let opened = marks["opened"], let counters = opened.counters else { break }
      metrics.append(.time("timeToOpen", seconds: Monotonic.seconds(from: counters.started, to: opened.time)))
      if let started = marks["started"] { metrics.append(.time("timeToStart", seconds: Monotonic.seconds(from: counters.started, to: started.time))) }
      metrics.append(.time("cpuToOpen", seconds: counters.cpu))
    case .prepare:
      break
    // Its numbers come from both sides at once: Comparisons.swift.
    case .web:
      break
    }
    metrics += memory(record, scenario: scenario)
    return (metrics, notes)
  }

  /// Highest and lasting memory, threads and open files: the same for every scenario.
  static func memory(_ record: RunRecord, scenario: Scenario) -> [BenchMetric] {
    var metrics: [BenchMetric] = []
    let peak = max(record.last?.peakFootprint ?? 0, record.samples.map(\.footprint).max() ?? 0)
    if peak > 0 { metrics.append(.memory("memoryPeak", bytes: Double(peak))) }
    // Lasting is what stays: the second half of the settling time, or the whole window of a steady state.
    let lasting: [ProcessCounters]
    if let start = record.windowStart?.time, let end = record.windowEnd?.time {
      lasting = record.samples.filter { $0.time >= start && $0.time <= end }
    } else if let start = record.settleStart, let end = record.settleEnd, end > start {
      lasting = record.samples.filter { $0.time >= start + (end - start) / 2 && $0.time <= end }
    } else {
      lasting = []
    }
    if !lasting.isEmpty {
      metrics.append(.memory("memoryLasting", bytes: Stats.median(lasting.map { Double($0.footprint) })))
      metrics.append(.other("threadsLasting", Stats.median(lasting.map { Double($0.threads) }), unit: "threads"))
    }
    if let threads = record.samples.map(\.threads).max(), threads > 0 { metrics.append(.other("threadsPeak", Double(threads), unit: "threads")) }
    if let files = record.samples.map(\.openFiles).max(), files > 0 { metrics.append(.other("openFilesPeak", Double(files), unit: "files")) }
    if let energy = lastingEnergy(record), energy > 0 { metrics.append(.other("energy", energy, unit: "J")) }
    return metrics
  }

  /// Energy the system attributes to the process for the work, where it says. Not every Mac does.
  static func lastingEnergy(_ record: RunRecord) -> Double? {
    let readings = record.samples.filter { $0.energy > 0 }
    guard let first = readings.first, let last = readings.last, last.energy > first.energy else { return nil }
    return Double(last.energy - first.energy) / 1e9
  }
}
