import Foundation

/// Results as Markdown, for Docs/PERFORMANCE.md, the workflow's summary and people.
public enum Report {
  /// A number with its unit, in the size people read: "812 MB/s", "1.24 s", "312 MB".
  public static func format(_ value: Double, unit: String) -> String {
    guard value.isFinite else { return value > 0 ? "∞" : "–" }
    switch unit {
    case "B": return bytes(value)
    case "B/s": return bytes(value) + "/s"
    case "s":
      let size = abs(value)
      if size == 0 { return "0 s" }
      if size < 1e-6 { return String(format: "%.1f ns", value * 1e9) }
      if size < 1e-3 { return String(format: "%.2f µs", value * 1e6) }
      if size < 1 { return String(format: "%.1f ms", value * 1e3) }
      return String(format: "%.2f s", value)
    case "%": return String(format: "%.2f %%", value)
    default:
      let text = abs(value) >= 100 || value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.2f", value)
      return unit.isEmpty ? text : "\(text) \(unit)"
    }
  }

  static func bytes(_ value: Double) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var size = value, index = 0
    while abs(size) >= 1000, index < units.count - 1 {
      size /= 1000
      index += 1
    }
    return index == 0 ? String(format: "%.0f B", size) : String(format: size >= 100 ? "%.0f %@" : "%.1f %@", size, units[index])
  }

  /// A table for each scenario: a row for each number, a column for each client.
  public static func markdown(_ results: BenchResults) -> String {
    var lines: [String] = []
    let machine = results.machine
    lines.append("Measured on \(machine.chip) (\(machine.model), \(machine.performanceCores)+\(machine.efficiencyCores) cores, "
      + "\(bytes(Double(machine.memory)))), macOS \(machine.system), at commit \(results.build.commit.prefix(12)), "
      + "size \(results.settings.size), \(results.settings.repetitions) repetitions, "
      + "\(results.date.formatted(.iso8601.year().month().day())).")
    if machine.thermalState != "nominal" || machine.lowPowerMode || machine.onBattery == true {
      lines.append("")
      lines.append("**The machine wasn't at rest:** thermal state \(machine.thermalState), Low Power Mode \(machine.lowPowerMode ? "on" : "off"), "
        + "battery \(machine.onBattery == true ? "yes" : "no"). Numbers from such a run aren't comparable.")
    }
    for client in results.clients {
      let engine = client.engine.map { ", \($0)" } ?? ""
      let settings = client.settings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
      lines.append("")
      lines.append("- **\(client.name) \(client.version)**\(engine): \(settings.isEmpty ? "its usual settings" : settings)")
    }
    let entries = results.summary
    let clients = orderedClients(entries.map(\.key.client))
    var scenarios: [String: [SummaryEntry]] = [:]
    for entry in entries { scenarios["\(entry.key.scenario)\(entry.key.variant.isEmpty ? "" : " (\(entry.key.variant))")", default: []].append(entry) }
    for name in scenarios.keys.sorted() {
      let rows = scenarios[name]!
      let present = clients.filter { client in rows.contains { $0.key.client == client } }
      lines.append("")
      lines.append("### \(name)")
      lines.append("")
      lines.append("| Number | " + present.joined(separator: " | ") + " |")
      lines.append("| --- |" + String(repeating: " ---: |", count: present.count))
      var metrics: [String] = []
      for row in rows where !metrics.contains(row.key.metric) { metrics.append(row.key.metric) }
      for metric in metrics {
        let cells = present.map { client -> String in
          guard let entry = rows.first(where: { $0.key.client == client && $0.key.metric == metric }) else { return "–" }
          let spread = entry.count > 1 && entry.spread > 0.05 ? String(format: " ±%.0f %%", entry.spread * 50) : ""
          return format(entry.median, unit: entry.unit) + spread
        }
        lines.append("| \(metric) | " + cells.joined(separator: " | ") + " |")
      }
    }
    lines += targetLines(results)
    let failures = results.failures
    if !failures.isEmpty {
      lines.append("")
      lines.append("### Didn't finish")
      lines.append("")
      for failure in failures {
        lines.append("- \(failure.scenario) with \(failure.client)\(failure.variant.isEmpty ? "" : " (\(failure.variant))"): \(failure.reason)")
      }
    }
    let notes = Set(results.runs.flatMap(\.notes)).sorted()
    if !notes.isEmpty {
      lines.append("")
      lines.append("<details><summary>Notes</summary>")
      lines.append("")
      for note in notes { lines.append("- \(note)") }
      lines.append("")
      lines.append("</details>")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// What changed against the baseline. Regressions first.
  public static func markdown(_ comparison: Comparison, thresholds: Comparison.Thresholds) -> String {
    var lines: [String] = []
    let regressions = comparison.findings.filter { $0.verdict == .regression || $0.verdict == .missing }
    if comparison.raisesAlarm {
      lines.append("**Alarm:** \(regressions.count + comparison.failures.count) numbers are worse than the baseline allows "
        + "(\(Int(thresholds.slower * 100)) % slower, \(Int(thresholds.memory * 100)) % more memory), or didn't finish.")
    } else {
      lines.append("Nothing is more than \(Int(thresholds.slower * 100)) % slower or uses more than \(Int(thresholds.memory * 100)) % more memory every time.")
    }
    for failure in comparison.failures {
      lines.append("")
      lines.append("- Didn't finish: \(failure)")
    }
    let order: [Comparison.Verdict] = [.regression, .missing, .unconfirmed, .improvement, .new, .unchanged, .informational]
    let shown = comparison.findings.sorted { a, b in
      let ra = order.firstIndex(of: a.verdict) ?? 0, rb = order.firstIndex(of: b.verdict) ?? 0
      return ra != rb ? ra < rb : a.key < b.key
    }
    lines.append("")
    lines.append("| Scenario | Number | Baseline | Now | Change | |")
    lines.append("| --- | --- | ---: | ---: | ---: | --- |")
    for finding in shown {
      let scenario = finding.key.scenario + (finding.key.variant.isEmpty ? "" : " (\(finding.key.variant))")
      let change = finding.change.map { $0.isFinite ? String(format: "%+.1f %%", $0 * 100) : "∞" } ?? ""
      let mark: String =
        switch finding.verdict {
        case .regression: "worse"
        case .missing: "missing"
        case .unconfirmed: "not every time"
        case .improvement: "better"
        case .new: "new"
        case .unchanged, .informational: ""
        }
      lines.append(
        "| \(scenario) | \(finding.key.metric) | \(finding.baseline.map { format($0, unit: finding.unit) } ?? "–") | "
          + "\(finding.current.map { format($0, unit: finding.unit) } ?? "–") | \(change) | \(mark) |")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// Swirl first, then the others in the order they were measured.
  private static func orderedClients(_ names: [String]) -> [String] {
    var result: [String] = []
    for name in ["swirl"] + names where !result.contains(name) && names.contains(name) { result.append(name) }
    return result
  }
}
