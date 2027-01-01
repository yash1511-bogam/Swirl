import SwiftUI
import TorrentEngine

/// Time plans on the Bandwidth page, in place of the one schedule: several a day, each with the alternative limits,
/// limits of its own or a pause, for every transfer or only for some categories. The schedule from before is the first of
/// them. A week strip shows them all at a glance, and each day leads to its own list.
struct TimePlansSection: View {
  /// The shown device's settings: this device's, or the copy of a shown server's, whose plans they are then.
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @State private var editing: TimePlan?

  var body: some View {
    let plans = settings.queue.plans
    Section {
      if !plans.isEmpty { WeekStrip(plans: plans) }
      ForEach(plans) { plan in
        TimePlanRow(plan: plan) { editing = plan }
      }
      .onDelete { offsets in Motion.run { settings.queue.plans.remove(atOffsets: offsets) } }
      Button("Add Time Plan…", systemImage: "plus") { editing = TimePlanWords.newPlan(on: [2, 3, 4, 5, 6]) }
        .disabled(plans.count >= QueueRules.maximumPlans)
        .sheet(item: $editing) { plan in TimePlanEditor(plan: plan, isNew: !settings.queue.plans.contains { $0.id == plan.id }) }
    } header: {
      Text("Time Plans")
    } footer: {
      VStack(alignment: .leading, spacing: 8) {
        if plans.isEmpty { Text("No time plans yet.") }
        PlansNow(plans: plans)
        if let remote = store.remote {
          Text("When several apply, the strictest of each counts. Times are those of “\(remote.name)”, also when the clocks change.")
        } else {
          Text("When several apply, the strictest of each counts. Times are this device’s own, also when the clocks change.")
        }
      }
    }
  }
}

/// One plan: what it does, when, and for which transfers, with its switch.
private struct TimePlanRow: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  let plan: TimePlan
  let open: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Button(action: open) {
        HStack(spacing: 12) {
          Image(systemName: TimePlanWords.symbol(plan.action))
            .font(.title3)
            .foregroundStyle(TimePlanWords.tint(plan.action))
            .frame(width: 30)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(TimePlanWords.title(of: plan)).foregroundStyle(Color.primary)
            Text(TimePlanWords.when(plan)).font(.subheadline).foregroundStyle(.secondary)
            if let detail = TimePlanWords.detail(of: plan, categories: store.shownCategories) {
              Text(detail).font(.caption).foregroundStyle(.secondary)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .accessibilityElement(children: .combine)
      .accessibilityHint("Changes the time plan")
      Toggle(
        TimePlanWords.title(of: plan),
        isOn: Binding(
          get: { plan.isEnabled },
          set: { isOn in
            guard let index = settings.queue.plans.firstIndex(where: { $0.id == plan.id }) else { return }
            settings.queue.plans[index].isEnabled = isOn
          })
      )
      .labelsHidden()
    }
  }
}

/// What the plans do now, and when that changes, from the engine.
private struct PlansNow: View {
  @Environment(TorrentStore.self) private var store
  let plans: [TimePlan]

  var body: some View {
    // The plans are the shown device's, and so are the numbers that say what they do now.
    let statistics = store.statistics
    let active = statistics.activePlans
    let names = plans.filter { active.contains($0.id) }.map(TimePlanWords.title(of:))
    let next = statistics.nextPlanChange
    if !names.isEmpty {
      Text(next.map { String(localized: "Now: \(names.joined(separator: ", ")), until \(TimePlanWords.moment($0)).") } ?? String(localized: "Now: \(names.joined(separator: ", ")).")).fontWeight(.medium)
    } else if plans.contains(where: \.isEnabled) {
      Text(next.map { String(localized: "No plan applies now. The next starts \(TimePlanWords.moment($0)).") } ?? String(localized: "No plan applies now."))
    }
  }
}

/// The week from the day it starts with here: a bar of 24 hours for each day, coloured by what applies, which leads to the
/// plans of that day.
private struct WeekStrip: View {
  let plans: [TimePlan]

  var body: some View {
    let days = TimePlanWords.week(of: plans)
    ForEach(days) { day in
      NavigationLink {
        DayPlansPage(weekday: day.weekday, date: day.date)
      } label: {
        DayRow(day: day, plans: plans)
      }
    }
    let kinds = TimePlanWords.kinds(in: plans)
    if !kinds.isEmpty {
      FlowLayout(spacing: 12) {
        ForEach(kinds, id: \.self) { kind in
          Label {
            Text(TimePlanWords.legend(kind))
          } icon: {
            Circle().fill(TimePlanWords.tint(kind)).frame(width: 10, height: 10)
          }
          .labelStyle(TightLabelStyle())
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 4)
      .accessibilityElement(children: .combine)
    }
  }
}

private struct DayRow: View {
  let day: TimePlanWords.Day
  let plans: [TimePlan]

  var body: some View {
    HStack(spacing: 12) {
      Text(Calendar.current.shortStandaloneWeekdaySymbols[day.weekday - 1])
        .font(.subheadline.weight(day.isToday ? .bold : .regular))
        .foregroundStyle(day.isToday ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        .frame(minWidth: 40, alignment: .leading)
      TimelineView(.everyMinute) { context in
        DayBar(parts: day.parts, plans: plans, now: day.isToday ? TimePlanWords.fraction(of: context.date, from: day.date, to: day.end) : nil)
      }
    }
    .frame(minHeight: Metrics.touch)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(Calendar.current.standaloneWeekdaySymbols[day.weekday - 1]))
    .accessibilityValue(Text(TimePlanWords.spoken(day, plans: plans)))
  }
}

/// A day of 24 hours with what applies in it, and where the time is now, for today.
private struct DayBar: View {
  let parts: [TimePlanWords.Part]
  let plans: [TimePlan]
  var height: CGFloat = 14
  var now: Double?

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      ZStack(alignment: .leading) {
        Capsule().fill(Color.well)
        ForEach(parts) { part in
          let look = TimePlanWords.look(of: part.active, in: plans)
          RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(look.tint.opacity(look.isPartial ? 0.45 : 1))
            .frame(width: max(CGFloat(part.end - part.start) * width, 3))
            .offset(x: CGFloat(part.start) * width)
        }
        if let now {
          Capsule().fill(Color.primary).frame(width: 2, height: height + 6).offset(x: min(max(CGFloat(now) * width - 1, 0), width - 2))
        }
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}

/// The plans of one weekday, with the day as a large bar, and a way to add one just for it.
private struct DayPlansPage: View {
  @Environment(AppSettings.self) private var settings
  let weekday: Int
  let date: Date
  @State private var editing: TimePlan?

  var body: some View {
    let plans = settings.queue.plans
    let touching = plans.filter { TimePlanWords.touches($0, weekday: weekday) }
    let end = TimePlans.calendar.date(byAdding: .day, value: 1, to: date) ?? date.addingTimeInterval(86_400)
    SettingsForm {
      Section {
        VStack(spacing: 8) {
          DayBar(parts: TimePlanWords.parts(of: plans, from: date, to: end), plans: plans, height: 28)
          HStack {
            ForEach([0, 6, 12, 18], id: \.self) { hour in
              Text(TimePlanWords.time(hour * 60)).font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Calendar.current.standaloneWeekdaySymbols[weekday - 1]))
        .accessibilityValue(Text(TimePlanWords.spoken(TimePlanWords.Day(date: date, end: end, weekday: weekday, parts: TimePlanWords.parts(of: plans, from: date, to: end)), plans: plans)))
      }
      Section {
        ForEach(touching) { plan in
          TimePlanRow(plan: plan) { editing = plan }
        }
        Button("Add Time Plan…", systemImage: "plus") { editing = TimePlanWords.newPlan(on: [weekday]) }
          .disabled(plans.count >= QueueRules.maximumPlans)
          .sheet(item: $editing) { plan in TimePlanEditor(plan: plan, isNew: !settings.queue.plans.contains { $0.id == plan.id }) }
      } footer: {
        if touching.isEmpty { Text("No plan applies on this day.") }
      }
    }
    .navigationTitle(Calendar.current.standaloneWeekdaySymbols[weekday - 1])
  }
}

/// Makes or changes a time plan: its days and hours, what it does, and for which transfers.
struct TimePlanEditor: View {
  @Environment(AppModel.self) private var app
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var plan: TimePlan
  let isNew: Bool
  @State private var isDeleting = false

  private enum Kind: Hashable { case alternative, limits, pause }

  init(plan: TimePlan, isNew: Bool) {
    _plan = State(initialValue: plan)
    self.isNew = isNew
  }

  var body: some View {
    NavigationStack {
      Form {
        Group {
          Section {
            TextField("Name", text: $plan.name, prompt: Text(TimePlanWords.action(plan.action)))
            Toggle("On", isOn: $plan.isEnabled)
          }
          Section {
            DayPicker(days: $plan.days)
            DatePicker("From", selection: minutes(\.start), displayedComponents: .hourAndMinute)
            DatePicker("To", selection: minutes(\.end), displayedComponents: .hourAndMinute)
          } header: {
            Text("When")
          } footer: {
            Text(spanNote)
          }
          actionSection
          categoriesSection
          if !isNew {
            Section {
              Button("Remove Time Plan…", role: .destructive) {
                Haptics.play(.warning)
                isDeleting = true
              }
            }
          }
        }
        .listRowBackground(Color.cardFill)
      }
      .canvasForm()
      .navigationTitle(isNew ? String(localized: "New Time Plan") : TimePlanWords.title(of: plan))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        BigButton(title: isNew ? "Add Time Plan" : "Save", action: save).disabled(plan.days.isEmpty)
      }
    }
    .presentationDetents([.large])
    .confirmationDialog("Remove This Time Plan?", isPresented: $isDeleting, titleVisibility: .visible) {
      Button("Remove Time Plan", role: .destructive) {
        settings.queue.plans.removeAll { $0.id == plan.id }
        dismiss()
      }
    }
  }

  // MARK: What it does

  private var kind: Binding<Kind> {
    Binding {
      switch plan.action {
      case .alternativeSpeeds: .alternative
      case .limits: .limits
      case .pause: .pause
      }
    } set: { kind in
      switch kind {
      case .alternative: plan.action = .alternativeSpeeds
      case .pause: plan.action = .pause
      case .limits:
        if case .limits = plan.action { return }
        plan.action = .limits(download: 1_024 * 1_024, upload: 100 * 1_024)
      }
    }
  }

  private var limits: (download: Int?, upload: Int?) {
    if case .limits(let download, let upload) = plan.action { return (download, upload) }
    return (nil, nil)
  }

  private func limit(isDownload: Bool) -> Binding<Int?> {
    Binding {
      isDownload ? limits.download : limits.upload
    } set: { value in
      plan.action = isDownload ? .limits(download: value, upload: limits.upload) : .limits(download: limits.download, upload: value)
    }
  }

  private func isLimited(_ limit: Binding<Int?>, startingAt value: Int) -> Binding<Bool> {
    Binding { limit.wrappedValue != nil } set: { limit.wrappedValue = $0 ? value : nil }
  }

  private func kilobytes(_ limit: Binding<Int?>) -> Binding<Int> {
    // At most 10 GB/s, so that what's typed can always become bytes.
    Binding { (limit.wrappedValue ?? 0) / 1_024 } set: { limit.wrappedValue = min(max($0, 1), 10_000_000) * 1_024 }
  }

  private var actionSection: some View {
    Section {
      Picker("What It Does", selection: kind.felt) {
        Label("Alternative Speed Limits", systemImage: TimePlanWords.symbol(.alternativeSpeeds)).tag(Kind.alternative)
        Label("Limits of Its Own", systemImage: TimePlanWords.symbol(.limits(download: nil, upload: nil))).tag(Kind.limits)
        Label("Pause Transfers", systemImage: TimePlanWords.symbol(.pause)).tag(Kind.pause)
      }
      switch plan.action {
      case .alternativeSpeeds:
        // This device's alternative limits, which its plans use, also while a server's are on the page.
        LabeledContent("Now", value: TimePlanWords.alternative(app.settings))
      case .limits:
        let download = limit(isDownload: true)
        let upload = limit(isDownload: false)
        Toggle("Limit download speed", isOn: isLimited(download, startingAt: 1_024 * 1_024).animation(Motion.considerate(Motion.regular)))
        if download.wrappedValue != nil { KilobyteRow(title: "Download", value: kilobytes(download)) }
        Toggle("Limit upload speed", isOn: isLimited(upload, startingAt: 100 * 1_024).animation(Motion.considerate(Motion.regular)))
        if upload.wrappedValue != nil { KilobyteRow(title: "Upload", value: kilobytes(upload)) }
        if download.wrappedValue == nil, upload.wrappedValue == nil {
          NoticeLabel(text: String(localized: "Choose a limit, or let the plan pause transfers."))
        }
      case .pause:
        EmptyView()
      }
    } header: {
      Text("What It Does")
    } footer: {
      switch plan.action {
      case .alternativeSpeeds: Text("The alternative limits are set above, under Alternative Speed Limits.")
      case .limits: Text("A limit below 1 KB/s counts as 1 KB/s. To stop everything, choose Pause Transfers.")
      case .pause: Text("Nothing moves while it applies, except transfers you force-started.")
      }
    }
  }

  @ViewBuilder private var categoriesSection: some View {
    let categories = store.shownCategories.categories
    Section {
      Toggle(
        "Every transfer",
        isOn: Binding(get: { plan.categories.isEmpty }, set: { isOn in Motion.run { plan.categories = isOn ? [] : categories.prefix(1).map(\.id) } })
      )
      .disabled(categories.isEmpty && plan.categories.isEmpty)
      if !plan.categories.isEmpty {
        ForEach(categories) { category in
          Toggle(isOn: chosen(category.id)) { CategoryName(category: category) }
        }
        if plan.categories.contains(where: { store.shownCategories.category($0) == nil }) {
          NoticeLabel(text: String(localized: "A category of this plan was removed. The plan only applies to the others."))
        }
      }
    } header: {
      Text("For")
    } footer: {
      Text(
        categories.isEmpty
          ? "With categories, a plan can apply to only some of them."
          : "Limits of a plan for some categories are shared by all their transfers together.")
    }
  }

  /// Whether a category is one of the plan's. The last one stays: none would mean every transfer.
  private func chosen(_ id: String) -> Binding<Bool> {
    Binding {
      plan.categories.contains(id)
    } set: { isOn in
      if isOn {
        if !plan.categories.contains(id) { plan.categories.append(id) }
      } else if plan.categories.count > 1 {
        plan.categories.removeAll { $0 == id }
      } else {
        Haptics.play(.failure)
      }
    }
  }

  // MARK: When

  private func minutes(_ path: WritableKeyPath<TimePlan, Int>) -> Binding<Date> {
    Binding {
      let value = plan[keyPath: path] % 1_440
      return Calendar.current.date(bySettingHour: value / 60, minute: value % 60, second: 0, of: .now) ?? .now
    } set: { date in
      let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
      plan[keyPath: path] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }
  }

  private var spanNote: String {
    if plan.days.isEmpty { return String(localized: "Choose at least one day.") }
    if plan.start == plan.end % 1_440 { return String(localized: "The same start and end is a whole day, from that time on.") }
    if plan.end < plan.start { return String(localized: "It ends on the next day.") }
    return String(localized: "A finger can run over the days to choose several.")
  }

  private func save() {
    var plan = plan
    plan.name = plan.name.trimmingCharacters(in: .whitespacesAndNewlines)
    var queue = settings.queue
    if let index = queue.plans.firstIndex(where: { $0.id == plan.id }) {
      queue.plans[index] = plan
    } else {
      guard queue.plans.count < QueueRules.maximumPlans else { return Haptics.play(.failure) }
      queue.plans.append(plan)
    }
    settings.queue = queue
    Haptics.play(.success)
    dismiss()
  }
}

/// What time plans are called and how they look, and the week they make.
@MainActor
enum TimePlanWords {
  /// A day of the week as it's drawn: from its midnight to the next, with what applies when.
  struct Day: Identifiable {
    var id: Date { date }
    let date: Date
    let end: Date
    let weekday: Int
    let parts: [Part]
    var isToday: Bool { Calendar.current.isDateInToday(date) }
  }

  /// A stretch of a day in which the same plans apply, as fractions of the day.
  struct Part: Identifiable {
    var id: Double { start }
    let start: Double
    let end: Double
    let from: Date
    let to: Date
    let active: [String]
  }

  /// The kinds of what plans do, for the colours and the legend.
  enum Kind: Hashable {
    case alternative, limits, pause, partial
  }

  static func newPlan(on days: Set<Int>) -> TimePlan {
    TimePlan(days: days, start: 9 * 60, end: 17 * 60, action: .alternativeSpeeds)
  }

  /// What a plan is called: its own name, or what it does.
  static func title(of plan: TimePlan) -> String {
    let name = plan.name.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? action(plan.action) : name
  }

  static func action(_ action: TimePlan.Action) -> String {
    switch action {
    case .alternativeSpeeds: String(localized: "Alternative Speed Limits")
    case .limits(let download, let upload): limits(download, upload)
    case .pause: String(localized: "Pause Transfers")
    }
  }

  static func limits(_ download: Int?, _ upload: Int?) -> String {
    switch (download, upload) {
    case let (download?, upload?): "↓ \(Format.rate(Double(download))) · ↑ \(Format.rate(Double(upload)))"
    case let (download?, nil): "↓ \(Format.rate(Double(download)))"
    case let (nil, upload?): "↑ \(Format.rate(Double(upload)))"
    case (nil, nil): String(localized: "Limits of Its Own")
    }
  }

  /// The alternative limits as they're set now, in kilobytes per second with 0 for none.
  static func alternative(_ settings: AppSettings) -> String {
    let download = settings.alternativeDownloadLimit, upload = settings.alternativeUploadLimit
    guard download > 0 || upload > 0 else { return String(localized: "No Limits") }
    // Limits set from afar may be too large to multiply.
    return limits(download > 0 ? min(download, Int.max / 1_024) * 1_024 : nil, upload > 0 ? min(upload, Int.max / 1_024) * 1_024 : nil)
  }

  static func symbol(_ action: TimePlan.Action) -> String {
    switch action {
    case .alternativeSpeeds: "tortoise.fill"
    case .limits: "gauge.with.dots.needle.33percent"
    case .pause: "pause.circle.fill"
    }
  }

  static func kind(_ action: TimePlan.Action) -> Kind {
    switch action {
    case .alternativeSpeeds: .alternative
    case .limits: .limits
    case .pause: .pause
    }
  }

  static func tint(_ action: TimePlan.Action) -> Color { tint(kind(action)) }

  static func tint(_ kind: Kind) -> Color {
    switch kind {
    case .alternative: .teal
    case .limits: .indigo
    case .pause: .orange
    case .partial: .secondary
    }
  }

  static func legend(_ kind: Kind) -> String {
    switch kind {
    case .alternative: String(localized: "Alternative Speed Limits")
    case .limits: String(localized: "Limits of Its Own")
    case .pause: String(localized: "Pause Transfers")
    case .partial: String(localized: "Paler: only for some categories")
    }
  }

  /// The kinds that the plans that are on have, in the order of the legend.
  static func kinds(in plans: [TimePlan]) -> [Kind] {
    let on = plans.filter { $0.isEnabled && !$0.days.isEmpty }
    var kinds = [Kind.alternative, .limits, .pause].filter { kind in on.contains { Self.kind($0.action) == kind } }
    if on.contains(where: { !$0.categories.isEmpty }) { kinds.append(.partial) }
    return kinds
  }

  /// The strictest of what applies, and whether that's only for some categories.
  static func look(of active: [String], in plans: [TimePlan]) -> (tint: Color, isPartial: Bool) {
    let applying = plans.filter { active.contains($0.id) }
    func rank(_ plan: TimePlan) -> Int {
      switch plan.action {
      case .pause: 3
      case .limits: 2
      case .alternativeSpeeds: 1
      }
    }
    guard let strictest = applying.max(by: { rank($0) < rank($1) }) else { return (.clear, false) }
    let isPartial = applying.filter { rank($0) == rank(strictest) }.allSatisfy { !$0.categories.isEmpty }
    return (tint(strictest.action), isPartial)
  }

  /// "Weekdays · 09:00–17:00".
  static func when(_ plan: TimePlan) -> String { "\(days(plan.days)) · \(times(plan))" }

  static func days(_ days: Set<Int>) -> String {
    if days.count == 7 { return String(localized: "Every day") }
    if days == [2, 3, 4, 5, 6] { return String(localized: "Weekdays") }
    if days == [1, 7] { return String(localized: "Weekend") }
    if days.isEmpty { return String(localized: "No days") }
    let symbols = Calendar.current.shortStandaloneWeekdaySymbols
    return order.filter(days.contains).map { symbols[$0 - 1] }.joined(separator: ", ")
  }

  /// The weekdays from the one a week starts with here.
  static var order: [Int] { (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 } }

  static func times(_ plan: TimePlan) -> String {
    let start = min(max(plan.start, 0), 1_439), end = min(max(plan.end, 0), 1_440)
    if start == end % 1_440 { return start == 0 ? String(localized: "All day") : String(localized: "All day from \(time(start))") }
    if end < start { return String(localized: "\(time(start)) to \(time(end)) the next day") }
    return "\(time(start))–\(time(end))"
  }

  /// A time of day in the way the device writes it.
  static func time(_ minutes: Int) -> String {
    let value = minutes % 1_440
    let date = Calendar.current.date(bySettingHour: value / 60, minute: value % 60, second: 0, of: .now) ?? .now
    return date.formatted(date: .omitted, time: .shortened)
  }

  /// Which transfers it's for, if not every one.
  static func detail(of plan: TimePlan, categories: CategoryStore) -> String? {
    guard !plan.categories.isEmpty else { return nil }
    let names = plan.categories.map { categories.category($0)?.name ?? String(localized: "Removed Category") }
    return String(localized: "Only for \(names.joined(separator: ", "))")
  }

  /// A time today, or a day with its time.
  static func moment(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday(.wide).hour().minute())
  }

  /// Whether a plan applies on a weekday at all, also with the morning of one that began the evening before.
  static func touches(_ plan: TimePlan, weekday: Int) -> Bool {
    let previous = (weekday + 5) % 7 + 1
    return plan.days.contains(weekday) || (plan.end <= plan.start && plan.days.contains(previous))
  }

  /// This week, from the day it starts with here, as the engine reads the plans, with the change to summer time.
  static func week(of plans: [TimePlan]) -> [Day] {
    let calendar = TimePlans.calendar
    let today = calendar.startOfDay(for: .now)
    let offset = (calendar.component(.weekday, from: today) - Calendar.current.firstWeekday + 7) % 7
    guard let first = calendar.date(byAdding: .day, value: -offset, to: today), let last = calendar.date(byAdding: .day, value: 7, to: first) else { return [] }
    let spans = TimePlans.timeline(of: plans, from: first, to: last, calendar: calendar)
    return (0..<7).compactMap { index in
      guard let start = calendar.date(byAdding: .day, value: index, to: first), let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
      return Day(date: start, end: end, weekday: calendar.component(.weekday, from: start), parts: parts(of: spans, from: start, to: end))
    }
  }

  static func parts(of plans: [TimePlan], from start: Date, to end: Date) -> [Part] {
    parts(of: TimePlans.timeline(of: plans, from: start, to: end, calendar: TimePlans.calendar), from: start, to: end)
  }

  private static func parts(of spans: [PlanSpan], from start: Date, to end: Date) -> [Part] {
    let length = max(end.timeIntervalSince(start), 1)
    return spans.compactMap { span in
      let from = max(span.start, start), to = min(span.end, end)
      guard to > from, !span.active.isEmpty else { return nil }
      return Part(start: from.timeIntervalSince(start) / length, end: to.timeIntervalSince(start) / length, from: from, to: to, active: span.active)
    }
  }

  static func fraction(of date: Date, from start: Date, to end: Date) -> Double? {
    guard date >= start, date < end else { return nil }
    return date.timeIntervalSince(start) / max(end.timeIntervalSince(start), 1)
  }

  /// What a day has, for VoiceOver: "09:00 to 17:00, Alternative Speed Limits".
  static func spoken(_ day: Day, plans: [TimePlan]) -> String {
    guard !day.parts.isEmpty else { return String(localized: "No plan applies on this day.") }
    return day.parts.map { part in
      let names = plans.filter { part.active.contains($0.id) }.map(title(of:)).joined(separator: ", ")
      let from = part.from.formatted(date: .omitted, time: .shortened), to = part.to.formatted(date: .omitted, time: .shortened)
      return String(localized: "\(from) to \(to): \(names)")
    }
    .joined(separator: "; ")
  }
}
