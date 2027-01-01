import Foundation
import Synchronization

/// The kinds of error that happened lately, for the diagnostics report. It keeps only what the log may show of an
/// error, its domain and code (`kindForLog`), where in Swirl it happened, how often and when: never its description, which
/// can name a file, a server or a link. It's only in memory, and nothing leaves the device unless the person shares a report.
public enum ProblemLog {
  /// Where it happened.
  public enum Area: String, Sendable, CaseIterable, Codable {
    case library, disk, tracker, cloud, network, blocklist, history, feeds, backup, route, media, web, app
  }

  public struct Entry: Sendable, Hashable {
    public var area: Area
    /// Its domain and code.
    public var kind: String
    public var count: Int
    public var first: Date
    public var last: Date
  }

  /// Kinds kept at once. The one that happened longest ago goes first.
  static let limit = 64
  private static let entries = Mutex<[String: Entry]>([:])

  public static func note(_ area: Area, _ error: any Error, at now: Date = Date()) { note(area, kind: error.kindForLog, at: now) }

  public static func note(_ area: Area, kind: String, at now: Date = Date()) {
    let kind = tidy(kind)
    let key = area.rawValue + " " + kind
    entries.withLock { entries in
      if var entry = entries[key] {
        entry.count = entry.count == .max ? .max : entry.count + 1
        entry.last = max(entry.last, now)
        entries[key] = entry
        return
      }
      if entries.count >= limit, let oldest = entries.min(by: { $0.value.last < $1.value.last })?.key { entries[oldest] = nil }
      entries[key] = Entry(area: area, kind: kind, count: 1, first: now, last: now)
    }
  }

  /// What happened within `period` before `now`, the most recent first. A clock that went back keeps what came later.
  public static func recent(within period: TimeInterval = 24 * 3600, now: Date = Date()) -> [Entry] {
    entries.withLock { Array($0.values) }.filter { now.timeIntervalSince($0.last) <= period }.sorted { $0.last > $1.last }
  }

  /// Forgets everything, for tests.
  static func clear() { entries.withLock { $0 = [:] } }

  /// Only what a kind is made of: letters and digits of ASCII, dots, dashes, underscores and spaces, and not too much. A kind
  /// never has more, but the report is shared, so it's made sure.
  static func tidy(_ kind: String) -> String {
    let allowed = kind.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._- ".unicodeScalars.contains($0)) }
    let text = String(allowed).prefix(80)
    return text.isEmpty ? "unknown" : String(text)
  }

  /// As plain lines for the diagnostics report, with how long ago rather than the time of day.
  public static func lines(now: Date = Date()) -> [String] {
    let recent = recent(now: now)
    guard !recent.isEmpty else { return ["None in the last 24 hours"] }
    return recent.prefix(40).map { "\($0.area.rawValue): \($0.kind), \($0.count) times, last \(ago(now.timeIntervalSince($0.last)))" }
  }

  static func ago(_ seconds: TimeInterval) -> String {
    let seconds = max(seconds, 0)
    if seconds < 120 { return "\(Int(seconds)) s ago" }
    if seconds < 7200 { return "\(Int(seconds / 60)) min ago" }
    return "\(Int(seconds / 3600)) h ago"
  }
}
