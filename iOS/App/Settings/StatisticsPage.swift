import Charts
import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// How far back the statistics look.
enum StatisticsPeriod: String, CaseIterable, Identifiable {
  case week, month, year

  var id: String { rawValue }

  var title: String {
    switch self {
    case .week: String(localized: "Last 7 Days")
    case .month: String(localized: "Last 30 Days")
    case .year: String(localized: "Last 12 Months")
    }
  }

  var days: Int {
    switch self {
    case .week: 7
    case .month: 30
    case .year: 365
    }
  }

  /// A year has a bar for each month, the others one for each day.
  var isMonthly: Bool { self == .year }
}

/// What moved in a period, added up for the chart and the lists. Made away from the main thread, since a year can have
/// many thousands of rows.
struct HistorySummary: Sendable {
  struct Bar: Sendable, Identifiable {
    var id: Date { date }
    let date: Date
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var finished = 0
  }

  struct Share: Sendable, Identifiable {
    /// A category's ID or a tracker's host. "" is none, and a tracker "*" is everything else of a day.
    let id: String
    var downloaded: Int64 = 0
    var uploaded: Int64 = 0
    var finished = 0
    var total: Int64 { HistorySummary.adding(downloaded, uploaded) }
  }

  var bars: [Bar] = []
  var categories: [Share] = []
  var trackers: [Share] = []
  var downloaded: Int64 = 0
  var uploaded: Int64 = 0
  var finished = 0

  var isEmpty: Bool { downloaded == 0 && uploaded == 0 && finished == 0 }
  var largest: Int64 { bars.map { HistorySummary.adding($0.downloaded, $0.uploaded) }.max() ?? 0 }

  init(_ entries: [HistoryEntry], period: StatisticsPeriod, from first: Date, calendar: Calendar) {
    // A bar for every day or month, also those when nothing moved, so that the chart shows the whole period.
    var bars: [Date: Bar] = [:]
    var order: [Date] = []
    let today = calendar.startOfDay(for: .now)
    var day = first
    while day <= today, order.count < 400 {
      let key = period.isMonthly ? Self.month(of: day, calendar: calendar) : day
      if bars[key] == nil {
        bars[key] = Bar(date: key)
        order.append(key)
      }
      guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
      day = next
    }
    var categories: [String: Share] = [:]
    var trackers: [String: Share] = [:]
    for entry in entries {
      guard let date = Self.date(of: entry.day, calendar: calendar), date >= first, date <= today else { continue }
      let key = period.isMonthly ? Self.month(of: date, calendar: calendar) : date
      if var bar = bars[key] {
        bar.downloaded = Self.adding(bar.downloaded, entry.downloaded)
        bar.uploaded = Self.adding(bar.uploaded, entry.uploaded)
        bar.finished += max(entry.finished, 0)
        bars[key] = bar
      }
      categories[entry.category, default: Share(id: entry.category)].add(entry)
      trackers[entry.tracker, default: Share(id: entry.tracker)].add(entry)
      downloaded = Self.adding(downloaded, entry.downloaded)
      uploaded = Self.adding(uploaded, entry.uploaded)
      finished += max(entry.finished, 0)
    }
    self.bars = order.compactMap { bars[$0] }
    self.categories = categories.values.filter { $0.total > 0 || $0.finished > 0 }.sorted { $0.total > $1.total }
    self.trackers = trackers.values.filter { $0.total > 0 || $0.finished > 0 }.sorted { $0.total > $1.total }
  }

  /// The bar a moment in the chart belongs to.
  func bar(at date: Date, isMonthly: Bool, calendar: Calendar) -> Bar? {
    let key = isMonthly ? Self.month(of: date, calendar: calendar) : calendar.startOfDay(for: date)
    return bars.first { $0.date == key }
  }

  /// "2026-03-29" as the start of that day, in the calendar the engine counts days with.
  static func date(of day: String, calendar: Calendar) -> Date? {
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3 else { return nil }
    return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])).map { calendar.startOfDay(for: $0) }
  }

  /// The day as the engine writes it.
  static func day(of date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func month(of date: Date, calendar: Calendar) -> Date {
    calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
  }

  /// Without overflowing: a damaged history can't make the numbers wrap around.
  static func adding(_ a: Int64, _ b: Int64) -> Int64 {
    let (sum, overflow) = a.addingReportingOverflow(max(b, 0))
    return overflow ? .max : sum
  }
}

extension HistorySummary.Share {
  mutating func add(_ entry: HistoryEntry) {
    downloaded = HistorySummary.adding(downloaded, entry.downloaded)
    uploaded = HistorySummary.adding(uploaded, entry.uploaded)
    finished += max(entry.finished, 0)
  }
}

/// The whole history as a file for a spreadsheet, made only when it's shared.
struct HistoryTableFile: Transferable {
  let make: @Sendable () async throws -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .commaSeparatedText) { file in try await file.make() }
      .suggestedFileName("Swirl History.csv")
  }
}

/// The whole history as JSON, made only when it's shared.
struct HistoryDataFile: Transferable {
  let make: @Sendable () async throws -> Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .json) { file in try await file.make() }
      .suggestedFileName("Swirl History.json")
  }
}

/// What moved over time, by day, category and tracker. It's kept on this device only, for up to 400 days, and goes
/// nowhere unless it's exported.
struct StatisticsPage: View {
  @Environment(TorrentStore.self) private var store
  @State private var period = StatisticsPeriod.month
  @State private var summary: HistorySummary?
  @State private var chosen: Date?
  @State private var isDeleting = false
  @State private var showsAllTrackers = false
  @State private var reload = 0

  private struct Load: Equatable {
    var period: StatisticsPeriod
    var reload: Int
    /// The server whose history it is, or nil for this device's.
    var shown: String?
  }

  var body: some View {
    SettingsForm {
      Section {
        if let remote = store.remote { ServerOnlyNote(text: String(localized: "What moved on “\(remote.name)”, as it keeps it.")) }
        Picker("Period", selection: $period.felt) {
          ForEach(StatisticsPeriod.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
      }
      if let summary {
        if summary.isEmpty {
          Section {
            ContentUnavailableView("No History", systemImage: "chart.bar", description: Text("What’s downloaded and uploaded each day appears here."))
          }
        } else {
          overview(summary)
          categories(summary)
          trackers(summary)
        }
      } else {
        Section {
          HStack(spacing: 12) {
            ProgressView()
            Text("Reading the history…").foregroundStyle(.secondary)
          }
        }
      }
      Section {
        let transfers = store
        ShareLink(item: HistoryTableFile { try await transfers.exportHistory(as: .csv) }, preview: SharePreview(String(localized: "Swirl History"))) {
          Label("Export for a Spreadsheet…", systemImage: "tablecells")
        }
        ShareLink(item: HistoryDataFile { try await transfers.exportHistory(as: .json) }, preview: SharePreview(String(localized: "Swirl History"))) {
          Label("Export as JSON…", systemImage: "curlybraces")
        }
        Button("Delete History…", role: .destructive) {
          Haptics.play(.warning)
          isDeleting = true
        }
        .disabled(!store.allowsShown("history.delete"))
        .confirmationDialog("Delete the History?", isPresented: $isDeleting, titleVisibility: .visible) {
          Button("Delete History", role: .destructive, action: delete)
        } message: {
          Text("The totals on the first page of Settings stay.")
        }
      } footer: {
        // While a server is shown, its history, which it sends (TorrentStore+Queue.swift).
        if let remote = store.remote {
          Text("Kept on “\(remote.name)” only, for the last 400 days. An export is made on this device from what the server sends.")
        } else {
          Text("Kept on this device only, for the last 400 days, and it goes nowhere unless you export it.")
        }
      }
    }
    .refreshable { await load() }
    .task(id: Load(period: period, reload: reload, shown: store.remote?.id)) { await load() }
  }

  // MARK: Parts

  private func overview(_ summary: HistorySummary) -> some View {
    let selected = chosen.flatMap { summary.bar(at: $0, isMonthly: period.isMonthly, calendar: TimePlans.calendar) }
    return Section("By Day") {
      StatGrid {
        Stat(title: "Downloaded", value: Format.bytes(selected?.downloaded ?? summary.downloaded), symbol: "arrow.down", tint: .download)
        Stat(title: "Uploaded", value: Format.bytes(selected?.uploaded ?? summary.uploaded), symbol: "arrow.up", tint: .upload)
        Stat(title: "Finished", value: (selected?.finished ?? summary.finished).formatted())
      }
      .padding(.vertical, 4)
      Text(selected.map { label(of: $0.date) } ?? period.title)
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.secondary)
        .contentTransition(.numericText())
      chart(summary, selected: selected)
    }
  }

  private func chart(_ summary: HistorySummary, selected: HistorySummary.Bar?) -> some View {
    let down = String(localized: "Downloaded"), up = String(localized: "Uploaded")
    let unit: Calendar.Component = period.isMonthly ? .month : .day
    let format: Date.FormatStyle =
      period.isMonthly ? .dateTime.month(.abbreviated) : period == .week ? .dateTime.weekday(.abbreviated) : .dateTime.day().month(.abbreviated)
    return Chart {
      ForEach(summary.bars) { bar in
        BarMark(x: .value("Day", bar.date, unit: unit), y: .value("Amount", Double(bar.downloaded)))
          .foregroundStyle(by: .value("Direction", down))
          .accessibilityLabel(Text(label(of: bar.date)))
          .accessibilityValue(Text(verbatim: "\(down): \(Format.bytes(bar.downloaded))"))
        BarMark(x: .value("Day", bar.date, unit: unit), y: .value("Amount", Double(bar.uploaded)))
          .foregroundStyle(by: .value("Direction", up))
          .accessibilityLabel(Text(label(of: bar.date)))
          .accessibilityValue(Text(verbatim: "\(up): \(Format.bytes(bar.uploaded))"))
      }
      if let selected {
        RuleMark(x: .value("Day", selected.date, unit: unit)).foregroundStyle(Color.secondary.opacity(0.35))
      }
    }
    .chartForegroundStyleScale([down: Color.download, up: Color.upload])
    .chartLegend(position: .bottom, alignment: .leading)
    .chartXSelection(value: $chosen)
    .chartYAxis {
      AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
        AxisGridLine().foregroundStyle(.quaternary)
        AxisValueLabel { if let bytes = value.as(Double.self) { Text(Format.bytes(Int64(max(bytes, 0)))) } }
      }
    }
    .chartXAxis {
      AxisMarks(values: .automatic(desiredCount: period == .week ? 7 : 6)) { _ in
        AxisValueLabel(format: format)
      }
    }
    .frame(height: 220)
    .padding(.vertical, 8)
    .animation(Motion.considerate(Motion.regular), value: period)
    .onChange(of: selected?.date) { _, new in if new != nil { Haptics.play(.tick) } }
  }

  @ViewBuilder private func categories(_ summary: HistorySummary) -> some View {
    // Only worth a list once something is in a category.
    if summary.categories.contains(where: { !$0.id.isEmpty }) {
      let largest = summary.categories.first?.total ?? 1
      Section("By Category") {
        ForEach(summary.categories.prefix(30)) { share in
          let category = store.shownCategories.category(share.id.isEmpty ? nil : share.id)
          HistoryShareRow(
            title: share.id.isEmpty ? String(localized: "No Category") : category?.name ?? String(localized: "Removed Category"), colour: category?.colour,
            share: share, largest: largest)
        }
      }
    }
  }

  @ViewBuilder private func trackers(_ summary: HistorySummary) -> some View {
    if !summary.trackers.isEmpty {
      let largest = summary.trackers.first?.total ?? 1
      let shown = showsAllTrackers ? summary.trackers.prefix(500) : summary.trackers.prefix(8)
      Section("By Tracker") {
        ForEach(shown) { share in
          HistoryShareRow(title: trackerName(share.id), share: share, largest: largest)
        }
        if summary.trackers.count > 8 {
          Button(showsAllTrackers ? "Show Fewer" : "Show All") {
            Haptics.play(.tick)
            Motion.run { showsAllTrackers.toggle() }
          }
        }
      }
    }
  }

  private func trackerName(_ host: String) -> String {
    switch host {
    case "": String(localized: "No Tracker")
    case "*": String(localized: "Everything Else")
    default: host
    }
  }

  private func label(of date: Date) -> String {
    period.isMonthly ? date.formatted(.dateTime.month(.wide).year()) : date.formatted(.dateTime.weekday(.wide).day().month(.wide))
  }

  // MARK: Loading

  private func load() async {
    let calendar = TimePlans.calendar
    let today = calendar.startOfDay(for: .now)
    var first = calendar.date(byAdding: .day, value: -(period.days - 1), to: today) ?? today
    if period.isMonthly { first = HistorySummary.month(of: calendar.date(byAdding: .month, value: -11, to: today) ?? first, calendar: calendar) }
    let entries = await store.history(since: HistorySummary.day(of: first, calendar: calendar))
    let period = period, start = first
    let made = await Task.detached(priority: .userInitiated) { HistorySummary(entries, period: period, from: start, calendar: calendar) }.value
    guard !Task.isCancelled else { return }
    chosen = nil
    Motion.run { summary = made }
  }

  private func delete() {
    store.deleteHistory()
    Haptics.play(.success)
    summary = nil
    // The engine deletes it in a moment; then it's read again.
    Task {
      try? await Task.sleep(for: .milliseconds(500))
      reload += 1
    }
  }
}

/// A category or tracker with what it moved, and a bar next to the largest.
private struct HistoryShareRow: View {
  let title: String
  var colour: CategoryColour?
  let share: HistorySummary.Share
  let largest: Int64

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        if let colour { CategoryDot(colour: colour, size: 10) }
        Text(title).lineLimit(2)
        Spacer(minLength: 8)
        Text(Format.bytes(share.total)).monospacedDigit().foregroundStyle(.secondary)
      }
      ProgressBar(value: Double(share.total) / Double(max(largest, 1)), tint: .download, height: 4).accessibilityHidden(true)
      Text(details).font(.caption).monospacedDigit().foregroundStyle(.secondary)
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }

  private var details: String {
    var parts = ["↓ " + Format.bytes(share.downloaded), "↑ " + Format.bytes(share.uploaded)]
    if share.finished > 0 { parts.append(String(localized: "Finished: \(share.finished)")) }
    return parts.joined(separator: " · ")
  }
}
