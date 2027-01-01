/// Compares new results with a baseline from the same machine and decides whether to raise the alarm: something got more than
/// 5 % slower, needs more than 10 % more memory, or doesn't work any more.
public struct Comparison: Sendable {
  public struct Thresholds: Sendable, Hashable {
    /// As a fraction: 0.05 means that taking 5 % longer, or getting 5 % less done in a second, is too much.
    public var slower: Double
    public var memory: Double
    public init(slower: Double = 0.05, memory: Double = 0.10) {
      self.slower = slower
      self.memory = memory
    }
  }

  public enum Verdict: String, Sendable, Hashable {
    case regression, improvement, unchanged
    /// Only shown, such as the number of threads.
    case informational
    /// In the baseline, but not measured now.
    case missing
    /// Measured now, but not in the baseline.
    case new
    /// Worse than the limit, but not every time: a repetition was as good as the baseline's median, or it was worse in only
    /// one of two measurements. Shown, and no alarm.
    case unconfirmed
  }

  public struct Finding: Sendable, Hashable {
    public var key: SummaryEntry.Key
    public var unit: String
    public var kind: MetricKind
    public var baseline: Double?
    public var current: Double?
    /// How much worse (positive) or better (negative) it is, as a fraction, the way the threshold is meant.
    public var change: Double?
    public var verdict: Verdict
  }

  public enum Problem: Error, CustomStringConvertible, Equatable {
    case otherMachine(String, String)
    case otherSize(String, String)

    public var description: String {
      switch self {
      case .otherMachine(let baseline, let current):
        "The baseline was measured on \(baseline) and these results on \(current). Only numbers from the same machine can be compared."
      case .otherSize(let baseline, let current):
        "The baseline was measured with --size \(baseline) and these results with --size \(current)."
      }
    }
  }

  public var findings: [Finding]
  /// Runs that failed now. Each one counts as a regression.
  public var failures: [String]

  public var regressions: [Finding] { findings.filter { $0.verdict == .regression || $0.verdict == .missing } }
  public var raisesAlarm: Bool { !regressions.isEmpty || !failures.isEmpty }

  /// - Parameter clients: Whose numbers count. The other clients are measured for the comparison, not for the alarm.
  public init(current: BenchResults, baseline: BenchResults, thresholds: Thresholds = Thresholds(), clients: Set<String> = ["swirl"],
    allowOtherMachine: Bool = false) throws
  {
    if !allowOtherMachine, !current.machine.isComparable(with: baseline.machine) {
      throw Problem.otherMachine("\(baseline.machine.chip) (\(baseline.machine.model))", "\(current.machine.chip) (\(current.machine.model))")
    }
    guard current.settings.size == baseline.settings.size else { throw Problem.otherSize(baseline.settings.size, current.settings.size) }
    let now = Dictionary(current.summary.filter { clients.contains($0.key.client) }.map { ($0.key, $0) }) { first, _ in first }
    let before = Dictionary(baseline.summary.filter { clients.contains($0.key.client) }.map { ($0.key, $0) }) { first, _ in first }
    let measured = Set(current.settings.scenarios)
    // Runs that were attempted now, whether or not they finished: a number missing from one of them means something broke.
    let attempted = Set(current.runs.map { "\($0.scenario)|\($0.client)|\($0.variant)" })
    var findings: [Finding] = []
    for key in Set(now.keys).union(before.keys).sorted() {
      let new = now[key], old = before[key]
      let entry = new ?? old!
      var finding = Finding(key: key, unit: entry.unit, kind: entry.kind, baseline: old?.median, current: new?.median, change: nil, verdict: .unchanged)
      if let new, let old {
        finding.change = Self.change(from: old.median, to: new.median, better: new.better)
        finding.verdict = Self.verdict(finding.change, kind: new.kind, thresholds: thresholds)
        // A number that varies from run to run by more than the change can't show it: every repetition has to be worse.
        if finding.verdict == .regression, !Self.isWorseEveryTime(new, than: old) { finding.verdict = .unconfirmed }
      } else if new == nil {
        // A scenario, or a comparison, that wasn't asked for this time isn't missing.
        let scenario = key.scenario.hasPrefix("micro.") ? "micro" : key.scenario
        let wasAsked = attempted.contains("\(key.scenario)|\(key.client)|\(key.variant)") || (key.variant.isEmpty && measured.contains(scenario))
        guard wasAsked else { continue }
        finding.verdict = .missing
      } else {
        finding.verdict = .new
      }
      findings.append(finding)
    }
    self.findings = findings
    failures = current.failures.filter { clients.contains($0.client) }.map { failure in
      "\(failure.scenario)\(failure.variant.isEmpty ? "" : " (\(failure.variant))"): \(failure.reason)"
    }
  }

  /// What a second measurement of what looked worse says. Only what was worse both times stays worse: one slow run can be
  /// the machine, twice in a row it's the code.
  public func confirmed(by again: Comparison) -> Comparison {
    let suspects = Set(regressions.map(\.key))
    var result = again
    for index in result.findings.indices where result.findings[index].verdict == .regression && !suspects.contains(result.findings[index].key) {
      result.findings[index].verdict = .unconfirmed
    }
    return result
  }

  /// Whether every repetition of `new` is worse than the baseline's median, so that the change isn't one run's.
  static func isWorseEveryTime(_ new: SummaryEntry, than old: SummaryEntry) -> Bool {
    switch new.better {
    case .lower: new.minimum > old.median
    case .higher: new.maximum < old.median
    }
  }

  /// How much worse the new value is, as a fraction. For numbers per second, the time that the same work takes is what counts,
  /// so that "5 % slower" means the same for both kinds.
  static func change(from old: Double, to new: Double, better: Better) -> Double? {
    switch better {
    case .lower:
      guard old > 0 else { return new > 0 ? .infinity : 0 }
      return (new - old) / old
    case .higher:
      guard new > 0 else { return old > 0 ? .infinity : 0 }
      return (old - new) / new
    }
  }

  static func verdict(_ change: Double?, kind: MetricKind, thresholds: Thresholds) -> Verdict {
    guard let change else { return .unchanged }
    let limit: Double
    switch kind {
    case .time, .throughput: limit = thresholds.slower
    case .memory: limit = thresholds.memory
    case .other: return .informational
    }
    if change > limit { return .regression }
    if change < -limit { return .improvement }
    return .unchanged
  }
}
