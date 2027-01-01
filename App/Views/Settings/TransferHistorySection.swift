import Charts
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// What moved over time, by day, category or tracker, as a chart and in numbers, with the whole history to export or delete
///. It's kept on this Mac only (`TransferHistory`).
struct TransferHistorySection: View {
  @Environment(TorrentStore.self) private var store
  @State private var period: Period = .month
  @State private var grouping: Grouping = .day
  @State private var entries: [HistoryEntry] = []
  @State private var isLoading = true
  @State private var isDeleting = false
  @State private var problem: String?

  enum Period: Int, CaseIterable, Identifiable {
    case week = 7, month = 30, year = 365

    var id: Int { rawValue }

    var title: String {
      switch self {
      case .week: String(localized: "Last 7 Days")
      case .month: String(localized: "Last 30 Days")
      case .year: String(localized: "Last 12 Months")
      }
    }
  }

  enum Grouping: String, CaseIterable, Identifiable {
    case day, category, tracker

    var id: String { rawValue }

    var title: String {
      switch self {
      case .day: String(localized: "By Day")
      case .category: String(localized: "By Category")
      case .tracker: String(localized: "By Tracker")
      }
    }
  }

  /// What moved in one part: a day or month, a category, or a tracker.
  struct Row: Identifiable, Hashable {
    var id: String
    var name: String
    var date: Date?
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var finished = 0
  }

  var body: some View {
    let rows = Self.rows(entries, grouping: grouping, period: period, names: categoryNames)
    CardSection {
      // While a server is shown, its history, which it sends (TorrentStore+Queue.swift).
      if let remote = store.remote {
        ServerOnlyNote(text: String(localized: "What moved on “\(remote.name)”, as it keeps it."))
      }
      Picker("Period", selection: $period) {
        ForEach(Period.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .task(id: "\(period.rawValue) \(store.remote?.id ?? "")") { await load() }
      Picker("Show", selection: $grouping) {
        ForEach(Grouping.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      if isLoading {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Reading the history…").foregroundStyle(.secondary)
        }
      } else if rows.isEmpty {
        Text("Nothing moved in this time.").foregroundStyle(.secondary)
      } else {
        HistoryChart(rows: rows, grouping: grouping, period: period)
          .frame(height: grouping == .day ? 180 : CGFloat(min(rows.count, Self.shownNames)) * 26 + 30)
        let downloaded = rows.reduce(Int64(0)) { $0.addingReportingOverflow($1.downloaded).partialValue }
        let uploaded = rows.reduce(Int64(0)) { $0.addingReportingOverflow($1.uploaded).partialValue }
        LabeledContent("Downloaded", value: Format.bytes(downloaded))
        LabeledContent("Uploaded", value: Format.bytes(uploaded))
        LabeledContent("Finished downloads", value: rows.reduce(0) { $0 + $1.finished }.formatted())
        if grouping != .day {
          ForEach(rows.prefix(Self.shownNames)) { row in
            LabeledContent {
              Text(verbatim: "↓ \(Format.bytes(row.downloaded))   ↑ \(Format.bytes(row.uploaded))").monospacedDigit()
            } label: {
              Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
            }
          }
        }
      }
      if let problem { ProblemLabel(text: problem) }
      HStack {
        Menu("Export") {
          Button("For a Spreadsheet (CSV)…") { export(.csv) }
          Button("As JSON…") { export(.json) }
        }
        .fixedSize()
        Spacer()
        Button("Delete History…", role: .destructive) { isDeleting = true }
          .disabled(!store.allowsShown("history.delete"))
          .confirmationDialog("Delete the History?", isPresented: $isDeleting) {
            Button("Delete History", role: .destructive) {
              store.deleteHistory()
              entries = []
            }
            Button("Cancel", role: .cancel) {}
          } message: {
            if let remote = store.remote {
              Text("What moved each day is deleted from “\(remote.name)”. The totals for all time stay.")
            } else {
              Text("What moved each day is deleted from this Mac. The totals for all time stay.")
            }
          }
      }
    } header: {
      Text("Over Time")
    } footer: {
      if let remote = store.remote {
        Text("Kept on “\(remote.name)” only, for the last 400 days. An export is made on this Mac from what the server sends.").foregroundStyle(.secondary)
      } else {
        Text("Kept on this Mac only, for the last 400 days, and it goes nowhere unless you export it.").foregroundStyle(.secondary)
      }
    }
  }

  /// The most categories or trackers shown, the busiest first.
  static let shownNames = 10

  private var categoryNames: [String: String] { Dictionary(store.shownCategories.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }

  private func load() async {
    isLoading = entries.isEmpty
    let calendar = TimePlans.calendar
    let since = calendar.date(byAdding: .day, value: -(period.rawValue - 1), to: calendar.startOfDay(for: Date())) ?? Date()
    let loaded = await store.history(since: Self.day(since, calendar: calendar))
    guard !Task.isCancelled else { return }
    entries = loaded
    isLoading = false
  }

  private func export(_ format: HistoryFormat) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = String(localized: "Swirl History") + (format == .csv ? ".csv" : ".json")
    panel.allowedContentTypes = [format == .csv ? .commaSeparatedText : .json]
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let url = panel.url else { return }
    problem = nil
    Task {
      do {
        let data = try await store.exportHistory(as: format)
        // Written as it is: the sandbox opens the chosen file only, not a temporary one next to it.
        try await Task.detached(priority: .userInitiated) { try data.write(to: url) }.value
      } catch {
        problem = error.localizedDescription
      }
    }
  }

  // MARK: Adding up

  static func day(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  /// "2026-03-29" as the start of that day, or of its month.
  static func date(_ day: String, monthOnly: Bool) -> Date? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return TimePlans.calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: monthOnly ? 1 : parts[2]))
  }

  static func rows(_ entries: [HistoryEntry], grouping: Grouping, period: Period, names: [String: String]) -> [Row] {
    var rows: [String: Row] = [:]
    let byMonth = period == .year
    for entry in entries {
      let key: String
      var row: Row
      switch grouping {
      case .day:
        key = byMonth ? String(entry.day.prefix(7)) : entry.day
        row = rows[key] ?? Row(id: key, name: key, date: date(entry.day, monthOnly: byMonth))
      case .category:
        key = entry.category
        let name = entry.category.isEmpty ? String(localized: "No Category") : names[entry.category] ?? String(localized: "A category that was removed")
        row = rows[key] ?? Row(id: key, name: name)
      case .tracker:
        key = entry.tracker
        let name: String =
          switch entry.tracker {
          case "": String(localized: "No Tracker")
          case "*": String(localized: "Everything Else")
          default: entry.tracker
          }
        row = rows[key] ?? Row(id: key, name: name)
      }
      row.downloaded = row.downloaded.addingReportingOverflow(max(entry.downloaded, 0)).partialValue
      row.uploaded = row.uploaded.addingReportingOverflow(max(entry.uploaded, 0)).partialValue
      row.finished = row.finished.addingReportingOverflow(max(entry.finished, 0)).partialValue
      rows[key] = row
    }
    let all = Array(rows.values)
    if grouping == .day { return all.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) } }
    // In Double, since the sum of two counts near the largest one can't be an Int64.
    return all.sorted { (Double($0.downloaded) + Double($0.uploaded) / 2) > (Double($1.downloaded) + Double($1.uploaded) / 2) }
  }
}

/// Downloaded and uploaded side by side: over the days or months, or for the busiest categories or trackers.
private struct HistoryChart: View {
  let rows: [TransferHistorySection.Row]
  let grouping: TransferHistorySection.Grouping
  let period: TransferHistorySection.Period

  var body: some View {
    let downloaded = String(localized: "Downloaded"), uploaded = String(localized: "Uploaded")
    Chart {
      if grouping == .day {
        ForEach(rows) { row in
          if let date = row.date {
            BarMark(x: .value("Day", date, unit: period == .year ? .month : .day), y: .value("Bytes", Double(row.downloaded)))
              .foregroundStyle(by: .value("Direction", downloaded))
              .position(by: .value("Direction", downloaded))
              .accessibilityLabel(date.formatted(period == .year ? .dateTime.month(.wide).year() : .dateTime.day().month(.wide)))
              .accessibilityValue(Text(verbatim: "\(downloaded): \(Format.bytes(row.downloaded))"))
            BarMark(x: .value("Day", date, unit: period == .year ? .month : .day), y: .value("Bytes", Double(row.uploaded)))
              .foregroundStyle(by: .value("Direction", uploaded))
              .position(by: .value("Direction", uploaded))
              .accessibilityLabel(date.formatted(period == .year ? .dateTime.month(.wide).year() : .dateTime.day().month(.wide)))
              .accessibilityValue(Text(verbatim: "\(uploaded): \(Format.bytes(row.uploaded))"))
          }
        }
      } else {
        ForEach(rows.prefix(TransferHistorySection.shownNames)) { row in
          BarMark(x: .value("Bytes", Double(row.downloaded)), y: .value("Name", row.name))
            .foregroundStyle(by: .value("Direction", downloaded))
            .position(by: .value("Direction", downloaded))
            .accessibilityLabel(row.name)
            .accessibilityValue(Text(verbatim: "\(downloaded): \(Format.bytes(row.downloaded))"))
          BarMark(x: .value("Bytes", Double(row.uploaded)), y: .value("Name", row.name))
            .foregroundStyle(by: .value("Direction", uploaded))
            .position(by: .value("Direction", uploaded))
            .accessibilityLabel(row.name)
            .accessibilityValue(Text(verbatim: "\(uploaded): \(Format.bytes(row.uploaded))"))
        }
      }
    }
    .chartForegroundStyleScale([downloaded: Color.accentColor, uploaded: Color.upload])
    .chartLegend(position: .top, alignment: .leading)
    .chartXAxis {
      AxisMarks(values: .automatic(desiredCount: grouping != .day ? 4 : period == .week ? 7 : 6)) { value in
        AxisGridLine()
        AxisValueLabel { Self.label(value, byMonth: period == .year) }
      }
    }
    .chartYAxis {
      AxisMarks { value in
        AxisGridLine()
        AxisValueLabel { Self.label(value, byMonth: period == .year) }
      }
    }
  }

  /// Bytes, a day or month, or a name, whichever the axis has.
  static func label(_ value: AxisValue, byMonth: Bool) -> Text {
    if let bytes = value.as(Double.self) { return Text(verbatim: Format.bytes(bytes)) }
    if let date = value.as(Date.self) {
      // Named once, since a ternary of two implicit members leaves the generic format without a type to start from.
      return Text(date, format: byMonth ? Date.FormatStyle.dateTime.month(.abbreviated) : Date.FormatStyle.dateTime.day().month(.abbreviated))
    }
    return Text(verbatim: value.as(String.self) ?? "")
  }
}
