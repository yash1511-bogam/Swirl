import Foundation

/// What moved on one day, for one category and one tracker. It's kept on this device only, in a table of the library
/// (ResumeDatabase+History.swift), and goes nowhere unless the person exports it.
public struct HistoryEntry: Sendable, Hashable, Codable {
  /// The day in the device's time zone, as "2026-03-29".
  public var day: String
  /// The ID of the transfers' category, or "" for none.
  public var category: String
  /// The host of the transfers' first tracker, or "" for none. "*" collects what didn't fit into the rows of that day.
  public var tracker: String
  public var downloaded: Int64
  public var uploaded: Int64
  /// How many transfers finished downloading.
  public var finished: Int

  public init(day: String, category: String, tracker: String, downloaded: Int64, uploaded: Int64, finished: Int) {
    self.day = day
    self.category = category
    self.tracker = tracker
    self.downloaded = downloaded
    self.uploaded = uploaded
    self.finished = finished
  }
}

/// How the history is exported.
public enum HistoryFormat: String, Sendable, Codable, CaseIterable {
  /// Comma-separated values, for a spreadsheet.
  case csv
  case json
}

/// Collects what moved until it's saved, about once a minute and when the session stops.
struct HistoryRecorder: Sendable {
  private struct Key: Sendable, Hashable {
    var day: String
    var category: String
    var tracker: String
  }

  private struct Amounts: Sendable {
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var finished = 0
  }

  private var pending: [Key: Amounts] = [:]

  /// More than this between two saves goes into the day's row for everything else.
  static let maximumPending = 2_000

  var isEmpty: Bool { pending.isEmpty }

  mutating func add(day: String, category: String?, tracker: String?, downloaded: Int64, uploaded: Int64, finished: Int) {
    var key = Key(day: day, category: TransferHistory.cleaned(category ?? "", length: 100), tracker: TransferHistory.cleaned(tracker ?? "", length: 255))
    if pending[key] == nil, pending.count >= Self.maximumPending { key = Key(day: day, category: "", tracker: TransferHistory.everythingElse) }
    var amounts = pending[key] ?? Amounts()
    func adding(_ total: Int64, _ more: Int64) -> Int64 {
      let (sum, overflow) = total.addingReportingOverflow(max(more, 0))
      return overflow ? .max : sum
    }
    amounts.downloaded = adding(amounts.downloaded, downloaded)
    amounts.uploaded = adding(amounts.uploaded, uploaded)
    amounts.finished += max(finished, 0)
    pending[key] = amounts
  }

  /// Everything since the last save, which is forgotten here.
  mutating func take() -> [HistoryEntry] {
    defer { pending = [:] }
    return pending.map { key, amounts in
      HistoryEntry(
        day: key.day, category: key.category, tracker: key.tracker, downloaded: amounts.downloaded, uploaded: amounts.uploaded,
        finished: amounts.finished)
    }
  }

  /// What couldn't be saved, for the next time.
  mutating func restore(_ entries: [HistoryEntry]) {
    for entry in entries {
      add(day: entry.day, category: entry.category, tracker: entry.tracker, downloaded: entry.downloaded, uploaded: entry.uploaded, finished: entry.finished)
    }
  }

  mutating func clear() { pending = [:] }
}

/// The history's limits, its days, and how it's exported.
enum TransferHistory {
  /// The most recent days that are kept: more than a year, so that a month can be compared with the same one before.
  static let keptDays = 400
  /// The most rows of one day. What comes after goes into one row for everything else.
  static let rowsPerDay = 500
  /// The tracker of the row for everything else.
  static let everythingElse = "*"
  /// The most rows an export or a look at the history has.
  static let maximumRows = keptDays * rowsPerDay

  /// The day of a moment in the device's time zone, as "2026-03-29".
  static func day(of date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  /// A name from a torrent file or the settings, without what only controls, and not longer than a row needs.
  static func cleaned(_ text: String, length: Int) -> String {
    String(text.unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(length).map(Character.init))
  }

  /// The history as a file.
  /// - Parameter names: The categories' names by their IDs. An ID without one is written as it is.
  static func export(_ entries: [HistoryEntry], as format: HistoryFormat, names: [String: String]) throws -> Data {
    switch format {
    case .csv:
      var lines = ["Day,Category,Tracker,Downloaded,Uploaded,Finished"]
      for entry in entries {
        let category = entry.category.isEmpty ? "" : names[entry.category] ?? entry.category
        lines.append([cell(entry.day), cell(category), cell(entry.tracker), "\(entry.downloaded)", "\(entry.uploaded)", "\(entry.finished)"].joined(separator: ","))
      }
      return Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
    case .json:
      struct Row: Encodable {
        var day: String
        var category: String
        var categoryName: String
        var tracker: String
        var downloaded: Int64
        var uploaded: Int64
        var finished: Int
      }
      let rows = entries.map { entry in
        Row(
          day: entry.day, category: entry.category, categoryName: entry.category.isEmpty ? "" : names[entry.category] ?? "", tracker: entry.tracker,
          downloaded: entry.downloaded, uploaded: entry.uploaded, finished: entry.finished)
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      return try encoder.encode(rows)
    }
  }

  /// One cell of a CSV file. Names come from torrent files and can be made to look like a formula, which a spreadsheet
  /// would run, so such a cell starts with an apostrophe instead.
  static func cell(_ text: String) -> String {
    var value = text
    if let first = value.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) { value = "'" + value }
    guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
  }
}
