import Foundation

public enum Verdict: String, Sendable, Codable, CaseIterable {
  case passed
  case failed
  /// Not run, for a written reason (`Skip`).
  case skipped
  /// A run with a deliberate error failed, as it must.
  case caught
  /// A run with a deliberate error passed: the harness doesn't notice errors.
  case missed

  /// Whether the whole run fails because of it.
  public var failsRun: Bool { self == .failed || self == .missed }
}

public struct CellResult: Sendable, Codable, Hashable {
  public var cell: Cell
  public var id: String
  public var verdict: Verdict
  /// Why it failed, why it was skipped, or what a canary's failure was.
  public var reason: String?
  public var skip: Skip?
  public var notes: [String]
  public var seconds: Double
  public var bytes: Int64

  public init(cell: Cell, verdict: Verdict, reason: String? = nil, skip: Skip? = nil, notes: [String] = [], seconds: Double = 0, bytes: Int64 = 0) {
    self.cell = cell
    id = cell.id
    self.verdict = verdict
    self.reason = reason
    self.skip = skip
    self.notes = notes
    self.seconds = seconds
    self.bytes = bytes
  }
}

public struct RunResult: Sendable, Codable {
  public var started: Date
  public var finished: Date
  public var set: TestSet
  public var placement: Placement
  /// Swirl's commit, and whether the tree had changes.
  public var swirl: String
  /// Whether Swirl on the Mac could only reach the loopback.
  public var sandboxed: Bool
  public var versions: [String: String]
  public var images: [String: String]
  public var warnings: [String]
  public var cells: [CellResult]

  public init(
    started: Date, finished: Date, set: TestSet, placement: Placement, swirl: String, sandboxed: Bool, versions: [String: String],
    images: [String: String], warnings: [String], cells: [CellResult]
  ) {
    self.started = started
    self.finished = finished
    self.set = set
    self.placement = placement
    self.swirl = swirl
    self.sandboxed = sandboxed
    self.versions = versions
    self.images = images
    self.warnings = warnings
    self.cells = cells
  }

  public var failed: Bool { cells.contains { $0.verdict.failsRun } }

  public func count(_ verdict: Verdict) -> Int { cells.count { $0.verdict == verdict } }

  public static func load(from url: URL) throws -> RunResult {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(RunResult.self, from: Data(contentsOf: url))
  }

  public func save(to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(self).write(to: url, options: .atomic)
  }
}

/// Tables for people: a run's own page, and the part of Docs/COMPATIBILITY.md that's made from a run.
public enum Report {
  public static let begin = "<!-- interop: generated from a run; `interop report --docs` replaces everything until the end mark -->"
  public static let end = "<!-- interop: end -->"

  static func word(_ result: CellResult?) -> String {
    guard let result else { return "–" }
    switch result.verdict {
    case .passed: return "pass"
    case .failed: return "**fail**"
    case .caught: return "caught"
    case .missed: return "**missed**"
    case .skipped:
      switch result.skip?.kind {
      case .unsupported: return "unsupported"
      case .notYet: return "not yet (\(result.skip?.item ?? "?"))"
      case .placement: return "needs R1"
      case .network: return "no copy there"
      case nil: return "skipped"
      }
    }
  }

  static func date(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withFullDate]
    return formatter.string(from: date)
  }

  /// The generated part of Docs/COMPATIBILITY.md.
  public static func compatibility(_ run: RunResult) -> String {
    var out = "\(begin)\n\n"
    out += "Last run: \(date(run.finished)), the \(run.set.rawValue) set, Swirl \(run.swirl), "
    out += run.placement == .host ? "on the Mac beside the network\(run.sandboxed ? ", kept to the loopback" : "")." : "inside the network."
    out += " \(run.count(.passed)) passed, \(run.count(.failed)) failed, \(run.count(.caught)) deliberate errors caught,"
    out += " \(run.count(.missed)) missed, \(run.count(.skipped)) not run.\n\n"
    out += "| Client | Version | Swirl sends | Swirl receives |\n| --- | --- | --- | --- |\n"
    for client in ClientKind.allCases {
      let cells = run.cells.filter { $0.cell.client == client }
      guard !cells.isEmpty else { continue }
      func summary(_ direction: Direction) -> String {
        let mine = cells.filter { $0.cell.direction == direction && $0.cell.corruption == .none }
        let passed = mine.count { $0.verdict == .passed }
        let failed = mine.count { $0.verdict == .failed }
        let ran = passed + failed
        return ran == 0 ? "–" : failed == 0 ? "\(passed) of \(ran) pass" : "\(passed) of \(ran) pass, **\(failed) fail**"
      }
      out += "| \(client.displayName) | \(run.versions[client.rawValue] ?? "?") | \(summary(.swirlSends)) | \(summary(.swirlReceives)) |\n"
    }
    out += "\n"
    for client in ClientKind.allCases {
      let cells = run.cells.filter { $0.cell.client == client }
      guard !cells.isEmpty else { continue }
      out += "### \(client.displayName)\n\n| Combination | Swirl sends | Swirl receives |\n| --- | --- | --- |\n"
      var rows: [String] = []
      for cell in cells where !rows.contains(cell.cell.variation) { rows.append(cell.cell.variation) }
      for row in rows {
        let sends = cells.first { $0.cell.variation == row && $0.cell.direction == .swirlSends }
        let receives = cells.first { $0.cell.variation == row && $0.cell.direction == .swirlReceives }
        out += "| \(row) | \(word(sends)) | \(word(receives)) |\n"
      }
      out += "\n"
    }
    let reasons = Set(run.cells.compactMap { $0.verdict == .skipped ? $0.reason : nil }).sorted()
    if !reasons.isEmpty {
      out += "**Why some aren't run**\n\n" + reasons.map { "- \($0)" }.joined(separator: "\n") + "\n\n"
    }
    let failures = run.cells.filter { $0.verdict.failsRun }
    if !failures.isEmpty {
      out += "**What failed**\n\n" + failures.map { "- `\($0.id)`: \(escape($0.reason ?? "?"))" }.joined(separator: "\n") + "\n\n"
    }
    if !run.images.isEmpty {
      out += "**Images**\n\n" + run.images.sorted { $0.key < $1.key }.map { "- \($0.key): `\($0.value)`" }.joined(separator: "\n") + "\n\n"
    }
    if !run.warnings.isEmpty { out += "**Warnings**\n\n" + run.warnings.map { "- \(escape($0))" }.joined(separator: "\n") + "\n\n" }
    return out + end + "\n"
  }

  /// A run's own page, with every cell.
  public static func markdown(_ run: RunResult) -> String {
    var out = "# Interop run \(date(run.started))\n\n"
    out += compatibility(run).replacingOccurrences(of: begin + "\n\n", with: "").replacingOccurrences(of: end + "\n", with: "")
    out += "## Every cell\n\n| Cell | Result | Seconds | Reason or notes |\n| --- | --- | --- | --- |\n"
    for result in run.cells {
      let detail = ([result.reason].compactMap { $0 } + result.notes).joined(separator: "; ")
      out += "| `\(result.id)` | \(word(result)) | \(String(format: "%.1f", result.seconds)) | \(escape(detail)) |\n"
    }
    return out
  }

  /// Replaces the generated part of a document, and leaves what people wrote around it.
  public static func replaceGenerated(in document: String, with generated: String) throws -> String {
    guard let start = document.range(of: begin), let stop = document.range(of: end, range: start.upperBound..<document.endIndex) else {
      throw InteropError.io("The document has no generated part between \(begin) and \(end)")
    }
    var lineEnd = stop.upperBound
    if lineEnd < document.endIndex, document[lineEnd] == "\n" { lineEnd = document.index(after: lineEnd) }
    return String(document[..<start.lowerBound]) + generated + String(document[lineEnd...])
  }

  /// Table cells can't hold line breaks or bars.
  static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
  }
}
