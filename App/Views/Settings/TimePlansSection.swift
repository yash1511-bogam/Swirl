import SwiftUI
import TorrentEngine

/// Time plans in place of the one schedule: several, each on some days from a time to a time, with the alternative limits,
/// limits of its own or a pause, for every transfer or some categories. The schedule from before is the first of them.
/// The list is what's edited, also with the keyboard; the week below shows when each one applies.
struct TimePlansSection: View {
  @Environment(TorrentStore.self) private var store
  /// The shown device's settings: this Mac's, or the copy of a shown server's, whose plans they are then.
  @Environment(AppSettings.self) private var settings
  @State private var editing: PlanEditing?
  @State private var removing: TimePlan?

  struct PlanEditing: Identifiable {
    var plan: TimePlan
    var isNew: Bool
    var id: String { plan.id }
  }

  var body: some View {
    let plans = settings.queue.plans
    // The statistics are the shown device's too, so what applies now and next is what its engine says.
    let statistics = store.statistics
    let active = Set(statistics.activePlans)
    let next = statistics.nextPlanChange
    CardSection {
      if plans.isEmpty {
        Text("No time plans yet.").foregroundStyle(.secondary)
      }
      ForEach(Array(plans.enumerated()), id: \.element.id) { index, plan in
        TimePlanRow(
          plan: plan, title: PlanWords.title(plan, categories: categoryNames, settings: settings), detail: PlanWords.detail(plan, categories: categoryNames),
          isActive: active.contains(plan.id), isFirst: index == 0, isLast: index == plans.count - 1,
          setEnabled: { isOn in
            change(plan.id) { $0.isEnabled = isOn }
            settle()
          },
          edit: { editing = PlanEditing(plan: plan, isNew: false) },
          move: { move(plan.id, by: $0) },
          duplicate: { duplicate(plan) },
          remove: { removing = plan })
      }
      HStack {
        Button("Add Time Plan…", systemImage: "plus") {
          editing = PlanEditing(plan: TimePlan(days: [2, 3, 4, 5, 6], start: 9 * 60, end: 17 * 60, action: .alternativeSpeeds), isNew: true)
        }
        .disabled(plans.count >= QueueRules.maximumPlans)
        Spacer()
      }
      // On one row: modifiers of a whole section would run for each of its rows.
      .appSheet(item: $editing) { item in
        TimePlanEditor(plan: item.plan, isNew: item.isNew) { saved in save(saved) } remove: { removePlan(item.plan.id) }
      }
      .confirmationDialog(
        "Remove “\(removing.map { PlanWords.title($0, categories: categoryNames, settings: settings) } ?? "")”?",
        isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
      ) { plan in
        Button("Remove Time Plan", role: .destructive) { removePlan(plan.id) }
        Button("Cancel", role: .cancel) {}
      }
      if plans.contains(where: { $0.isEnabled && !$0.days.isEmpty }) {
        TimePlanWeek(plans: plans)
          .padding(.vertical, 4)
      }
      if let next {
        LabeledContent("Next change") {
          Text(next.formatted(.dateTime.weekday(.wide).hour().minute()))
        }
      }
    } header: {
      Text("Time Plans")
    } footer: {
      if let remote = store.remote {
        Text("Each plan applies on its days from its start to its end, also past midnight, by the clock of “\(remote.name)” and its changes for summer time. When several apply at once, the strictest of each counts. A plan that pauses leaves what was force-started running.")
          .foregroundStyle(.secondary)
      } else {
        Text("Each plan applies on its days from its start to its end, also past midnight, by this Mac’s clock and its changes for summer time. When several apply at once, the strictest of each counts. A plan that pauses leaves what you force-started running.")
          .foregroundStyle(.secondary)
      }
    }
  }

  private var categoryNames: [String: String] { Dictionary(store.shownCategories.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }

  private func change(_ id: String, _ edit: (inout TimePlan) -> Void) {
    guard let index = settings.queue.plans.firstIndex(where: { $0.id == id }) else { return }
    edit(&settings.queue.plans[index])
  }

  private func save(_ plan: TimePlan) {
    if let index = settings.queue.plans.firstIndex(where: { $0.id == plan.id }) {
      settings.queue.plans[index] = plan
    } else if settings.queue.plans.count < QueueRules.maximumPlans {
      settings.queue.plans.append(plan)
    }
    settle()
  }

  private func duplicate(_ plan: TimePlan) {
    guard settings.queue.plans.count < QueueRules.maximumPlans, let index = settings.queue.plans.firstIndex(where: { $0.id == plan.id }) else { return }
    var copy = plan
    copy.id = UUID().uuidString
    settings.queue.plans.insert(copy, at: index + 1)
  }

  private func move(_ id: String, by offset: Int) {
    var plans = settings.queue.plans
    guard let index = plans.firstIndex(where: { $0.id == id }), plans.indices.contains(index + offset) else { return }
    plans.swapAt(index, index + offset)
    settings.queue.plans = plans
  }

  private func removePlan(_ id: String) {
    settings.queue.plans.removeAll { $0.id == id }
    settle()
  }

  /// Alternative limits that a plan turned on go off with the last plan that could, as they did with the schedule.
  private func settle() {
    if !settings.scheduleEnabled, settings.alternativeSpeedsFromSchedule { settings.alternativeSpeedsEnabled = false }
  }
}

private struct TimePlanRow: View {
  let plan: TimePlan
  let title: String
  let detail: String
  let isActive: Bool
  let isFirst: Bool
  let isLast: Bool
  let setEnabled: (Bool) -> Void
  let edit: () -> Void
  let move: (Int) -> Void
  let duplicate: () -> Void
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Toggle("Use “\(title)”", isOn: Binding(get: { plan.isEnabled }, set: { setEnabled($0) }))
        .labelsHidden()
        .toggleStyle(.checkbox)
      Circle()
        .fill(PlanWords.tint(plan.action))
        .frame(width: 9, height: 9)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 6) {
          Text(verbatim: title).lineLimit(1)
            .foregroundStyle(plan.isEnabled ? .primary : .secondary)
          if isActive {
            Text("Now")
              .font(.caption2.weight(.semibold))
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(.tint.opacity(0.15), in: .capsule)
              .foregroundStyle(.tint)
          }
        }
        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
      }
      .accessibilityElement(children: .combine)
      .accessibilityValue(plan.isEnabled ? Text("On") : Text("Off"))
      Spacer()
      Button("Edit…", action: edit)
        .accessibilityLabel("Edit “\(title)”…")
      Menu {
        Button("Move Up") { move(-1) }.disabled(isFirst)
        Button("Move Down") { move(1) }.disabled(isLast)
        Button("Duplicate", action: duplicate)
        Divider()
        Button("Remove…", role: .destructive, action: remove)
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .accessibilityLabel("More for “\(title)”")
      .help("Move or remove")
    }
    .contentShape(.rect)
    .onTapGesture(count: 2, perform: edit)
    .accessibilityAction(named: "Move Up") { if !isFirst { move(-1) } }
    .accessibilityAction(named: "Move Down") { if !isLast { move(1) } }
  }
}

/// The week from the first weekday on, a bar for each day with the times each plan applies, and a line for now.
private struct TimePlanWeek: View {
  let plans: [TimePlan]
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    let calendar = Calendar.current
    let days = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
    TimelineView(.everyMinute) { context in
      let now = TimePlans.calendar.dateComponents([.weekday, .hour, .minute], from: context.date)
      VStack(alignment: .leading, spacing: 5) {
        ForEach(days, id: \.self) { day in
          HStack(spacing: 8) {
            Text(calendar.shortWeekdaySymbols[day - 1])
              .font(.caption)
              .foregroundStyle(.secondary)
              .frame(width: 34, alignment: .leading)
            DayBar(spans: PlanWords.spans(plans, on: day), now: now.weekday == day ? (now.hour ?? 0) * 60 + (now.minute ?? 0) : nil, contrast: contrast)
              .frame(height: 12)
          }
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(calendar.weekdaySymbols[day - 1])
          .accessibilityValue(PlanWords.spoken(plans, on: day))
        }
        HStack(spacing: 8) {
          Color.clear.frame(width: 34, height: 1)
          HourMarks()
        }
        .accessibilityHidden(true)
        HStack(spacing: 14) {
          legend(.alternativeSpeeds)
          legend(.limits(download: nil, upload: nil))
          legend(.pause)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.top, 2)
        .accessibilityHidden(true)
      }
    }
  }

  private func legend(_ action: TimePlan.Action) -> some View {
    HStack(spacing: 4) {
      RoundedRectangle(cornerRadius: 2).fill(PlanWords.tint(action)).frame(width: 10, height: 10)
      Text(PlanWords.kind(action))
    }
  }
}

private struct DayBar: View {
  let spans: [(start: Int, end: Int, action: TimePlan.Action)]
  let now: Int?
  let contrast: ColorSchemeContrast

  var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      ZStack(alignment: .leading) {
        RoundedRectangle(cornerRadius: 3).fill(.quaternary)
        ForEach(Array(spans.enumerated()), id: \.offset) { _, span in
          RoundedRectangle(cornerRadius: 2)
            .fill(PlanWords.tint(span.action).opacity(contrast == .increased ? 1 : 0.85))
            .overlay {
              if contrast == .increased { RoundedRectangle(cornerRadius: 2).strokeBorder(.primary.opacity(0.6), lineWidth: 1) }
            }
            .frame(width: max(width * CGFloat(span.end - span.start) / 1_440, 2))
            .offset(x: width * CGFloat(span.start) / 1_440)
        }
        if let now {
          Rectangle()
            .fill(.primary)
            .frame(width: 1.5)
            .offset(x: width * CGFloat(now) / 1_440)
        }
      }
    }
  }
}

private struct HourMarks: View {
  var body: some View {
    GeometryReader { proxy in
      ForEach([0, 6, 12, 18], id: \.self) { hour in
        Text(PlanWords.time(hour * 60))
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .fixedSize()
          .offset(x: proxy.size.width * CGFloat(hour) / 24)
      }
    }
    .frame(height: 12)
  }
}

/// One time plan in a sheet.
struct TimePlanEditor: View {
  @Environment(TorrentStore.self) private var store
  /// The shown device's settings, whose alternative limits a plan uses.
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @State private var plan: TimePlan
  @State private var kind: Kind
  @State private var limitsDownload: Bool
  @State private var limitsUpload: Bool
  @State private var downloadKB: Int
  @State private var uploadKB: Int
  @State private var forSome: Bool
  @State private var isRemoving = false
  private let isNew: Bool
  private let save: (TimePlan) -> Void
  private let remove: () -> Void

  enum Kind: Hashable { case alternative, limits, pause }

  init(plan: TimePlan, isNew: Bool, save: @escaping (TimePlan) -> Void, remove: @escaping () -> Void) {
    _plan = State(initialValue: plan)
    var download: Int? = nil, upload: Int? = nil
    var isLimits = false
    switch plan.action {
    case .alternativeSpeeds: _kind = State(initialValue: .alternative)
    case .limits(let d, let u):
      _kind = State(initialValue: .limits)
      download = d
      upload = u
      isLimits = true
    case .pause: _kind = State(initialValue: .pause)
    }
    // A plan that becomes one of limits starts with one for downloads.
    _limitsDownload = State(initialValue: !isLimits || download != nil || upload == nil)
    _limitsUpload = State(initialValue: upload != nil)
    _downloadKB = State(initialValue: max((download ?? 512 * 1024) / 1024, 1))
    _uploadKB = State(initialValue: max((upload ?? 64 * 1024) / 1024, 1))
    _forSome = State(initialValue: !plan.categories.isEmpty)
    self.isNew = isNew
    self.save = save
    self.remove = remove
  }

  /// The plan as it would be saved.
  private var current: TimePlan {
    var result = plan
    result.name = plan.name.trimmingCharacters(in: .whitespacesAndNewlines)
    switch kind {
    case .alternative: result.action = .alternativeSpeeds
    case .pause: result.action = .pause
    case .limits: result.action = .limits(download: limitsDownload ? max(downloadKB, 1) * 1024 : nil, upload: limitsUpload ? max(uploadKB, 1) * 1024 : nil)
    }
    if !forSome { result.categories = [] }
    return result
  }

  private var blocker: String? {
    if plan.days.isEmpty { return String(localized: "Choose at least one day.") }
    if kind == .limits, !limitsDownload, !limitsUpload { return String(localized: "Choose a limit, or let the plan pause transfers.") }
    if forSome, plan.categories.isEmpty { return String(localized: "Choose at least one category.") }
    return nil
  }

  var body: some View {
    let calendar = Calendar.current
    let days = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
    VStack(spacing: 0) {
      Form {
        Section {
          TextField("Name", text: $plan.name, prompt: Text(verbatim: PlanWords.title(current, categories: [:], settings: settings, ignoringName: true)))
          Toggle("Use this plan", isOn: $plan.isEnabled)
        }
        Section {
          LabeledContent("Days") {
            HStack(spacing: 4) {
              ForEach(days, id: \.self) { day in
                Toggle(calendar.shortWeekdaySymbols[day - 1], isOn: dayBinding(day))
                  .toggleStyle(.button)
                  .controlSize(.small)
                  .accessibilityLabel(calendar.weekdaySymbols[day - 1])
              }
            }
          }
          HStack {
            Spacer()
            Button("Every Day") { plan.days = Set(1...7) }
            Button("Weekdays") { plan.days = [2, 3, 4, 5, 6] }
            Button("Weekend") { plan.days = [1, 7] }
          }
          .controlSize(.small)
          DatePicker("From", selection: minutes(\.start), displayedComponents: .hourAndMinute)
          DatePicker("To", selection: minutes(\.end), displayedComponents: .hourAndMinute)
        } header: {
          Text("When")
        } footer: {
          Group {
            if plan.start == plan.end % 1_440 {
              Text("The same start and end is a whole day, from that time on.")
            } else if plan.end % 1_440 < plan.start {
              Text("It ends on the next day.")
            }
          }
          .foregroundStyle(.secondary)
        }
        Section {
          Picker("What it does", selection: $kind) {
            Text("Alternative Limits").tag(Kind.alternative)
            Text("Limits of Its Own").tag(Kind.limits)
            Text("Pause").tag(Kind.pause)
          }
          .pickerStyle(.radioGroup)
          switch kind {
          case .alternative:
            LabeledContent("Alternative limits") {
              let limits = PlanWords.limits(
                download: settings.alternativeDownloadLimit > 0 ? min(settings.alternativeDownloadLimit, Int.max / 1024) * 1024 : nil,
                upload: settings.alternativeUploadLimit > 0 ? min(settings.alternativeUploadLimit, Int.max / 1024) * 1024 : nil)
              Group { if limits.isEmpty { Text("None") } else { Text(verbatim: limits) } }
                .foregroundStyle(.secondary)
            }
          case .limits:
            Toggle("Limit download speed", isOn: $limitsDownload)
            if limitsDownload { SpeedField(title: "Download", value: $downloadKB) }
            Toggle("Limit upload speed", isOn: $limitsUpload)
            if limitsUpload { SpeedField(title: "Upload", value: $uploadKB) }
          case .pause:
            Text("Nothing moves while it applies, except what you force-started.").foregroundStyle(.secondary)
          }
        } header: {
          Text("What It Does")
        } footer: {
          if kind == .alternative {
            Text("The alternative limits are set above, under Alternative Speed Limits.").foregroundStyle(.secondary)
          }
        }
        Section {
          Picker("For", selection: $forSome) {
            Text("Every Transfer").tag(false)
            Text("Only Some Categories").tag(true)
          }
          .disabled(store.shownCategories.categories.isEmpty && plan.categories.isEmpty)
          if forSome {
            ForEach(store.shownCategories.categories) { category in
              Toggle(isOn: categoryBinding(category.id)) {
                Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }
              }
              .toggleStyle(.checkbox)
            }
          }
        } header: {
          Text("Transfers")
        } footer: {
          Text(
            forSome
              ? "Limits of a plan for some categories are shared by all their transfers together."
              : store.shownCategories.categories.isEmpty ? "With categories, a plan can apply to only some of them." : "It applies to every transfer.")
            .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      Divider()
      HStack(spacing: 10) {
        if !isNew {
          Button("Remove Time Plan…", role: .destructive) { isRemoving = true }
        }
        if let blocker { ProblemLabel(text: blocker, isWarning: true).font(.callout).lineLimit(2) }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Done") {
          save(current)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(blocker != nil)
      }
      .padding()
    }
    .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
    .confirmationDialog("Remove This Time Plan?", isPresented: $isRemoving) {
      Button("Remove Time Plan", role: .destructive) {
        remove()
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    }
  }

  private func dayBinding(_ day: Int) -> Binding<Bool> {
    Binding {
      plan.days.contains(day)
    } set: { isOn in
      if isOn { plan.days.insert(day) } else { plan.days.remove(day) }
    }
  }

  private func categoryBinding(_ id: String) -> Binding<Bool> {
    Binding {
      plan.categories.contains(id)
    } set: { isOn in
      if isOn {
        if !plan.categories.contains(id) { plan.categories.append(id) }
      } else {
        plan.categories.removeAll { $0 == id }
      }
    }
  }

  /// Minutes after midnight as a time of day. The end at midnight is kept as 0, which a plan reads as the next midnight.
  private func minutes(_ keyPath: WritableKeyPath<TimePlan, Int>) -> Binding<Date> {
    Binding {
      PlanWords.moment(plan[keyPath: keyPath] % 1_440)
    } set: { date in
      let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
      plan[keyPath: keyPath] = min(max((parts.hour ?? 0) * 60 + (parts.minute ?? 0), 0), 1_439)
    }
  }
}

/// What time plans are called and do, in words and colours.
enum PlanWords {
  /// Its own name, or what it does and when.
  static func title(_ plan: TimePlan, categories: [String: String], settings: AppSettings, ignoringName: Bool = false) -> String {
    if !ignoringName, !plan.name.isEmpty { return plan.name }
    return "\(kind(plan.action)), \(days(plan.days))"
  }

  /// When, what and for whom.
  static func detail(_ plan: TimePlan, categories: [String: String]) -> String {
    var parts = [days(plan.days), times(plan)]
    if case .limits(let download, let upload) = plan.action { parts.append(limits(download: download, upload: upload)) } else { parts.append(kind(plan.action)) }
    if !plan.categories.isEmpty {
      let names = plan.categories.map { categories[$0] ?? String(localized: "A category that was removed") }
      parts.append(String(localized: "Only for \(names.formatted(.list(type: .and)))"))
    }
    return parts.joined(separator: " · ")
  }

  static func kind(_ action: TimePlan.Action) -> String {
    switch action {
    case .alternativeSpeeds: String(localized: "Alternative Limits")
    case .limits: String(localized: "Limits of Its Own")
    case .pause: String(localized: "Pause")
    }
  }

  static func days(_ days: Set<Int>) -> String {
    switch days {
    case Set(1...7): return String(localized: "Every Day")
    case [2, 3, 4, 5, 6]: return String(localized: "Weekdays")
    case [1, 7]: return String(localized: "Weekend")
    case []: return String(localized: "No days")
    default:
      let calendar = Calendar.current
      let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
      return order.filter { days.contains($0) }.map { calendar.shortWeekdaySymbols[$0 - 1] }.formatted(.list(type: .and, width: .narrow))
    }
  }

  static func times(_ plan: TimePlan) -> String {
    let start = plan.start, end = plan.end % 1_440
    if start == end { return String(localized: "All day from \(time(start))") }
    return "\(time(start))–\(time(end))"
  }

  static func time(_ minutes: Int) -> String {
    moment(minutes % 1_440).formatted(date: .omitted, time: .shortened)
  }

  /// A time of day as a moment today. It's set by its hour and minute, so it reads the same on a day when the clocks change,
  /// where adding minutes to midnight would be an hour off.
  static func moment(_ minutes: Int) -> Date {
    let calendar = Calendar.current, now = Date()
    let minutes = min(max(minutes, 0), 1_439)
    return calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: now)
      ?? calendar.startOfDay(for: now).addingTimeInterval(TimeInterval(minutes * 60))
  }

  static func limits(download: Int?, upload: Int?) -> String {
    [download.map { "↓ " + Format.rate(Double($0)) }, upload.map { "↑ " + Format.rate(Double($0)) }].compactMap { $0 }.joined(separator: " ")
  }

  static func tint(_ action: TimePlan.Action) -> Color {
    switch action {
    case .alternativeSpeeds: .teal
    case .limits: .blue
    case .pause: .orange
    }
  }

  /// The parts of a day that each plan covers, as minutes from midnight: the evening of the day a plan starts on, and the
  /// morning after for one that goes past midnight.
  static func spans(_ plans: [TimePlan], on day: Int) -> [(start: Int, end: Int, action: TimePlan.Action)] {
    let previous = (day + 5) % 7 + 1
    var spans: [(start: Int, end: Int, action: TimePlan.Action)] = []
    for plan in plans where plan.isEnabled {
      let start = min(max(plan.start, 0), 1_439), end = min(max(plan.end, 0), 1_440)
      if start < end {
        if plan.days.contains(day) { spans.append((start, end, plan.action)) }
      } else {
        if plan.days.contains(day) { spans.append((start, 1_440, plan.action)) }
        if plan.days.contains(previous), end > 0 { spans.append((0, end, plan.action)) }
      }
    }
    return spans
  }

  /// A day's plans for VoiceOver.
  static func spoken(_ plans: [TimePlan], on day: Int) -> String {
    let spans = spans(plans, on: day)
    if spans.isEmpty { return String(localized: "No plan") }
    return spans.map { "\(time($0.start))–\(time($0.end % 1_440)), \(kind($0.action))" }.joined(separator: "; ")
  }
}
