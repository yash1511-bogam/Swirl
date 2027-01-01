import Foundation

/// What a number is about, which decides whether a change raises the alarm.
public enum MetricKind: String, Codable, Sendable, CaseIterable {
  /// How long something takes.
  case time
  /// How much gets done per second.
  case throughput
  /// Bytes of memory.
  case memory
  /// Shown and compared, but never an alarm: threads, bytes on disk, wakeups.
  case other
}

/// Which way a number gets better.
public enum Better: String, Codable, Sendable {
  case lower, higher
}

public struct BenchMetric: Codable, Sendable, Hashable {
  public var name: String
  public var value: Double
  public var unit: String
  public var kind: MetricKind
  public var better: Better

  public init(_ name: String, _ value: Double, unit: String, kind: MetricKind, better: Better) {
    self.name = name
    self.value = value
    self.unit = unit
    self.kind = kind
    self.better = better
  }

  public static func time(_ name: String, seconds: Double) -> BenchMetric { BenchMetric(name, seconds, unit: "s", kind: .time, better: .lower) }
  public static func speed(_ name: String, bytesPerSecond: Double) -> BenchMetric {
    BenchMetric(name, bytesPerSecond, unit: "B/s", kind: .throughput, better: .higher)
  }
  public static func memory(_ name: String, bytes: Double) -> BenchMetric { BenchMetric(name, bytes, unit: "B", kind: .memory, better: .lower) }
  /// Processor seconds for each gigabyte that was moved or checked. Rising means slower on a busy or small device.
  public static func cpuPerGB(_ name: String = "cpuPerGB", seconds: Double, bytes: Double) -> BenchMetric? {
    guard bytes > 0 else { return nil }
    return BenchMetric(name, seconds / (bytes / 1e9), unit: "s/GB", kind: .time, better: .lower)
  }
  public static func other(_ name: String, _ value: Double, unit: String, better: Better = .lower) -> BenchMetric {
    BenchMetric(name, value, unit: unit, kind: .other, better: better)
  }
}

/// One measurement of one scenario with one client.
public struct BenchRun: Codable, Sendable {
  public var scenario: String
  /// "swirl", or the other client that was measured.
  public var client: String
  /// What was different from the scenario's usual form, such as the line it ran on. Empty if nothing.
  public var variant: String
  public var repetition: Int
  public var metrics: [BenchMetric]
  /// What someone reading the numbers should know about this run.
  public var notes: [String]
  /// Why the run didn't finish. A run that fails raises the alarm like one that got slower.
  public var failure: String?
  /// Goals from the roadmap that numbers of this run have to reach (Targets.swift). Results of earlier versions have none.
  public var targets: [BenchTarget]?

  public init(scenario: String, client: String = "swirl", variant: String = "", repetition: Int = 1, metrics: [BenchMetric] = [], notes: [String] = [], failure: String? = nil) {
    self.scenario = scenario
    self.client = client
    self.variant = variant
    self.repetition = repetition
    self.metrics = metrics
    self.notes = notes
    self.failure = failure
  }
}

/// Another client that was measured, with what it was set to.
public struct ClientInfo: Codable, Sendable, Hashable {
  public var name: String
  public var version: String
  /// The library underneath, such as libtorrent's version.
  public var engine: String?
  public var path: String?
  public var settings: [String: String]

  public init(name: String, version: String, engine: String? = nil, path: String? = nil, settings: [String: String] = [:]) {
    self.name = name
    self.version = version
    self.engine = engine
    self.path = path
    self.settings = settings
  }
}

/// How the measurements were made.
public struct BenchSettings: Codable, Sendable, Hashable {
  /// "full", or "quick" for trying something out. Only the same size can be compared.
  public var size: String
  public var repetitions: Int
  public var scenarios: [String]
  public var clients: [String]
  /// The simulated line for the comparison with other clients, such as "1gbit".
  public var line: String
  /// "sparse" or "random": what the check of 100 GB reads.
  public var checkData: String
  /// The engine's settings that the scenarios start from, as JSON.
  public var engine: String?

  public init(size: String, repetitions: Int, scenarios: [String], clients: [String], line: String, checkData: String, engine: String? = nil) {
    self.size = size
    self.repetitions = repetitions
    self.scenarios = scenarios
    self.clients = clients
    self.line = line
    self.checkData = checkData
    self.engine = engine
  }
}

public struct BuildInfo: Codable, Sendable, Hashable {
  public var commit: String
  public var configuration: String
  public var compiler: String?

  public init(commit: String, configuration: String, compiler: String? = nil) {
    self.commit = commit
    self.configuration = configuration
    self.compiler = compiler
  }
}

/// Everything one invocation measured. A baseline is a results file that the owner chose to keep.
public struct BenchResults: Codable, Sendable {
  public static let currentFormat = 1
  /// Larger files aren't read: no run writes anything near this.
  public static let sizeLimit = 32 << 20

  public var format: Int
  public var date: Date
  public var machine: MachineInfo
  public var build: BuildInfo
  public var settings: BenchSettings
  public var clients: [ClientInfo]
  public var runs: [BenchRun]

  public init(date: Date = Date(), machine: MachineInfo, build: BuildInfo, settings: BenchSettings, clients: [ClientInfo] = [], runs: [BenchRun] = []) {
    format = Self.currentFormat
    self.date = date
    self.machine = machine
    self.build = build
    self.settings = settings
    self.clients = clients
    self.runs = runs
  }

  public enum Problem: Error, CustomStringConvertible, Equatable {
    case tooLarge(Int)
    case unreadable(String)
    case unsupportedFormat(Int)
    case implausible(String)

    public var description: String {
      switch self {
      case .tooLarge(let bytes): "The results file has \(bytes) bytes, more than any run writes."
      case .unreadable(let why): "The results file can't be read: \(why)"
      case .unsupportedFormat(let format): "The results file has format \(format), which this version doesn't know."
      case .implausible(let what): "The results file has \(what), which no run writes."
      }
    }
  }

  public static func decode(_ data: Data) throws -> BenchResults {
    guard data.count <= sizeLimit else { throw Problem.tooLarge(data.count) }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let results: BenchResults
    do { results = try decoder.decode(BenchResults.self, from: data) } catch { throw Problem.unreadable(String(describing: error)) }
    try results.validate()
    return results
  }

  public static func load(from url: URL) throws -> BenchResults {
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    guard size <= sizeLimit else { throw Problem.tooLarge(size) }
    return try decode(try Data(contentsOf: url))
  }

  /// Numbers that can't be compared, and amounts that only a damaged or made-up file has.
  func validate() throws {
    guard (1...Self.currentFormat).contains(format) else { throw Problem.unsupportedFormat(format) }
    guard runs.count <= 100_000 else { throw Problem.implausible("\(runs.count) runs") }
    for run in runs {
      guard run.metrics.count <= 500, run.notes.count <= 100 else { throw Problem.implausible("a run with \(run.metrics.count) numbers") }
      guard run.repetition >= 0, run.repetition <= 10_000 else { throw Problem.implausible("repetition \(run.repetition)") }
      for text in [run.scenario, run.client, run.variant] + run.notes + [run.failure ?? ""] where text.utf8.count > 4_096 {
        throw Problem.implausible("a text of \(text.utf8.count) bytes")
      }
      for metric in run.metrics where !metric.value.isFinite {
        throw Problem.implausible("“\(metric.name)” without a finite value")
      }
      guard (run.targets?.count ?? 0) <= 50, run.targets?.allSatisfy({ $0.value.isFinite && $0.metric.utf8.count <= 256 }) ?? true else {
        throw Problem.implausible("a run with targets that no run writes")
      }
    }
  }

  public func encoded() throws -> Data {
    var clean = self
    // JSON has no room for infinity, and such a number can't be compared anyway.
    for index in clean.runs.indices {
      let broken = clean.runs[index].metrics.filter { !$0.value.isFinite }.map(\.name)
      clean.runs[index].metrics.removeAll { !$0.value.isFinite }
      if !broken.isEmpty { clean.runs[index].notes.append("Not a number, so left out: \(broken.joined(separator: ", "))") }
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(clean)
  }

  public func write(to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoded().write(to: url, options: .atomic)
  }
}

// MARK: Summaries

/// What all repetitions of one number say together.
public struct SummaryEntry: Sendable, Hashable {
  public struct Key: Hashable, Sendable, Comparable {
    public var scenario: String
    public var client: String
    public var variant: String
    public var metric: String

    public init(scenario: String, client: String, variant: String, metric: String) {
      self.scenario = scenario
      self.client = client
      self.variant = variant
      self.metric = metric
    }

    public static func < (a: Key, b: Key) -> Bool {
      (a.scenario, a.variant, a.metric, a.client) < (b.scenario, b.variant, b.metric, b.client)
    }
  }

  public var key: Key
  public var unit: String
  public var kind: MetricKind
  public var better: Better
  public var median: Double
  public var minimum: Double
  public var maximum: Double
  public var count: Int

  /// How far apart the repetitions are, as a share of their median.
  public var spread: Double { median != 0 ? (maximum - minimum) / abs(median) : 0 }
}

extension BenchResults {
  /// One entry for each number of each scenario, client and variant, from the runs that didn't fail.
  public var summary: [SummaryEntry] {
    var groups: [SummaryEntry.Key: [BenchMetric]] = [:]
    for run in runs where run.failure == nil {
      for metric in run.metrics {
        groups[SummaryEntry.Key(scenario: run.scenario, client: run.client, variant: run.variant, metric: metric.name), default: []].append(metric)
      }
    }
    return groups.map { key, metrics in
      let values = metrics.map(\.value)
      return SummaryEntry(
        key: key, unit: metrics[0].unit, kind: metrics[0].kind, better: metrics[0].better, median: Stats.median(values),
        minimum: values.min() ?? 0, maximum: values.max() ?? 0, count: values.count)
    }
    .sorted { $0.key < $1.key }
  }

  /// Runs that didn't finish, by scenario, client and variant.
  public var failures: [(scenario: String, client: String, variant: String, reason: String)] {
    runs.compactMap { run in run.failure.map { (run.scenario, run.client, run.variant, $0) } }
  }
}
