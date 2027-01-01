/// A goal from the roadmap that one number of a run has to reach, so that a run says whether it passed and not only what it
/// measured. The median of the repetitions decides, as for the alarm.
public struct BenchTarget: Codable, Sendable, Hashable {
  public enum Relation: String, Codable, Sendable {
    case atMost, atLeast
  }

  /// The name of the number in the same run.
  public var metric: String
  public var relation: Relation
  public var value: Double
  public var unit: String
  /// Where the goal comes from, such as "at least 80 % of TCP's speed".
  public var source: String

  public init(_ metric: String, _ relation: Relation, _ value: Double, unit: String, source: String) {
    self.metric = metric
    self.relation = relation
    self.value = value
    self.unit = unit
    self.source = source
  }

  public func isMet(by measured: Double) -> Bool {
    guard measured.isFinite else { return false }
    switch relation {
    case .atMost: return measured <= value
    case .atLeast: return measured >= value
    }
  }

  /// "at most 2.00 s", for people.
  public var text: String { (relation == .atMost ? "at most " : "at least ") + Report.format(value, unit: unit) }
}

/// What the runs of one scenario say about one of its targets.
public struct TargetVerdict: Sendable, Hashable {
  public var scenario: String
  public var client: String
  public var variant: String
  public var target: BenchTarget
  /// The median of the runs that finished. Nil if none of them measured the number: then the target is missed.
  public var measured: Double?

  public var isMet: Bool { measured.map(target.isMet) ?? false }
}

extension BenchResults {
  /// Every target of the runs, once for each scenario, client and variant, with the median of its number.
  public var targets: [TargetVerdict] {
    struct Key: Hashable {
      var scenario: String
      var client: String
      var variant: String
      var target: BenchTarget
    }
    var values: [Key: [Double]] = [:]
    var order: [Key] = []
    for run in runs {
      for target in run.targets ?? [] {
        let key = Key(scenario: run.scenario, client: run.client, variant: run.variant, target: target)
        if values[key] == nil {
          values[key] = []
          order.append(key)
        }
        // A run that failed has no numbers to count, and one that finished without the number counts as missing it.
        guard run.failure == nil, let metric = run.metrics.first(where: { $0.name == target.metric }) else { continue }
        values[key, default: []].append(metric.value)
      }
    }
    return order.map { key in
      let measured = values[key] ?? []
      return TargetVerdict(
        scenario: key.scenario, client: key.client, variant: key.variant, target: key.target, measured: measured.isEmpty ? nil : Stats.median(measured))
    }
  }

  /// Swirl's targets that weren't reached. Each one is a failure of the run as a whole.
  public var missedTargets: [TargetVerdict] { targets.filter { $0.client == "swirl" && !$0.isMet } }
}

extension Report {
  /// The table of targets, with "passed" or "missed" for each. Empty if no run has one.
  public static func targetLines(_ results: BenchResults) -> [String] {
    let verdicts = results.targets
    guard !verdicts.isEmpty else { return [] }
    var lines = ["", "### Targets", "", "| Scenario | Number | Target | Measured | | From |", "| --- | --- | ---: | ---: | --- | --- |"]
    for verdict in verdicts {
      let scenario = verdict.scenario + (verdict.variant.isEmpty ? "" : " (\(verdict.variant))") + (verdict.client == "swirl" ? "" : ", \(verdict.client)")
      let measured = verdict.measured.map { format($0, unit: verdict.target.unit) } ?? "–"
      lines.append(
        "| \(scenario) | \(verdict.target.metric) | \(verdict.target.text) | \(measured) | \(verdict.isMet ? "passed" : "**missed**") | \(verdict.target.source) |")
    }
    return lines
  }
}
