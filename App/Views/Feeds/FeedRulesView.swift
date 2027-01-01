import SwiftUI
import TorrentEngine

/// The parts of the Feeds view: what the feeds have, the rules that download from them, and what those downloaded.
enum FeedsTab: String, CaseIterable, Identifiable {
  case items, rules, history

  static let storageKey = "feedsTab"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .items: String(localized: "Items")
    case .rules: String(localized: "Rules")
    case .history: String(localized: "History")
    }
  }

  /// For the View menu.
  var menuTitle: String {
    switch self {
    case .items: String(localized: "Feed Items")
    case .rules: String(localized: "Feed Rules")
    case .history: String(localized: "Feed History")
    }
  }
}

/// The rules in their order: which are on, what they read and do, how they did, and the episodes that wait for a better
/// quality. Rules are kept apart from feeds, so the list is the same whichever feed is chosen in the sidebar; a new rule
/// reads the chosen one.
struct FeedRulesView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(AppSettings.self) private var settings
  let feedID: UUID?
  @State private var selection: UUID?
  @State private var editing: FeedRuleEditor.Editing?
  @State private var removing: FeedRule?
  @State private var resetting: FeedRule?

  var body: some View {
    let rules = feeds.rules.rules
    let isSearching = !store.searchText.isEmpty
    let shown = rules.filter { !isSearching || $0.name.localizedStandardContains(store.searchText) }
    Group {
      if rules.isEmpty {
        ContentUnavailableView {
          Label("No Rules", systemImage: "bolt")
        } description: {
          Text("A rule downloads new items of your feeds by itself: by words, size or age, or each episode of a series once.")
        } actions: {
          Button("New Rule…") { newRule() }
            .controlSize(.large)
            .disabled(!feeds.canChange)
          Button("Import Rules…") { FeedFiles.importRules(feeds: feeds, store: store) }
            .disabled(!feeds.canChange)
        }
      } else if shown.isEmpty {
        ContentUnavailableView.search(text: store.searchText)
      } else {
        List(selection: $selection) {
          Section {
            ForEach(shown) { rule in
              let number = (rules.firstIndex { $0.id == rule.id } ?? 0) + 1
              FeedRuleRow(
                rule: rule, number: number, isFirst: number == 1, isLast: number == rules.count, feedTitles: feedTitles,
                categoryName: rule.action.category.flatMap { store.shownCategories.category($0)?.name }, stats: feeds.rules.stats[rule.id],
                problem: feeds.rules.problems[rule.id], waiting: feeds.rules.waiting.filter { $0.rule == rule.id }.count,
                setEnabled: { feeds.rules.setEnabled(rule.id, $0) }, edit: { edit(rule.id) }, move: { move(rule.id, by: $0) })
                .tag(rule.id)
            }
            .onMove { from, to in move(from, to: to) }
            .moveDisabled(isSearching || !feeds.canChange)
          } footer: {
            Text("Rules are tried from the top. The first one that fits an item decides what happens with it. Drag a rule to change the order.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          if !feeds.rules.waiting.isEmpty {
            Section("Waiting for a Better Quality") {
              ForEach(feeds.rules.waiting) { WaitingRow(waiting: $0, ruleName: feeds.rules.rule($0.rule)?.name ?? "") }
            }
          }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: UUID.self) { ids in
          if let id = ids.first, let rule = feeds.rules.rule(id) { menu(for: rule) }
        } primaryAction: { ids in
          if let id = ids.first { edit(id) }
        }
        .onDeleteCommand {
          if let id = selection, feeds.canChange { removing = feeds.rules.rule(id) }
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      FeedRulesBar(newRule: newRule)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
    .appSheet(item: $editing) { item in
      // A server's rule has its places there.
      FeedRuleEditor(editing: item, downloads: store.servers?.mirror?.settings.downloadFolder ?? settings.downloadFolder).serverCategoryPlaces()
    }
    .confirmationDialog(
      "Remove “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
    ) { rule in
      Button("Remove Rule", role: .destructive) { feeds.removeRule(rule.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("What it downloaded stays. Its history stays too, under its name.")
    }
    .confirmationDialog(
      "Reset the Episodes of “\(resetting?.name ?? "")”?", isPresented: Binding(get: { resetting != nil }, set: { if !$0 { resetting = nil } }),
      presenting: resetting
    ) { rule in
      Button("Reset Episodes", role: .destructive) { feeds.rules.resetEpisodes(rule.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("The rule forgets which episodes it took and what waits for a better quality, and takes episodes again as they come.")
    }
  }

  private var feedTitles: [UUID: String] { Dictionary(feeds.feeds.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first }) }

  @ViewBuilder private func menu(for rule: FeedRule) -> some View {
    let index = feeds.rules.rules.firstIndex { $0.id == rule.id } ?? 0
    // A server that doesn't let this Mac change its rules still shows them, and they can be exported.
    let canChange = feeds.canChange
    Button("Edit…") { edit(rule.id) }
    Button("Duplicate") { duplicate(rule) }
      .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !canChange)
    Divider()
    Button("Move Up") { move(rule.id, by: -1) }.disabled(index == 0 || !canChange)
    Button("Move Down") { move(rule.id, by: 1) }.disabled(index >= feeds.rules.rules.count - 1 || !canChange)
    Divider()
    Button("Export Rule…") { FeedFiles.exportRules(feeds: feeds, store: store, only: rule) }
    if rule.series != nil {
      Button("Reset Episodes…") { resetting = rule }.disabled(!canChange)
    }
    Button("Clear Its History") { feeds.rules.clearHistory(rule: rule.id) }
      .disabled(!feeds.rules.history.contains { $0.rule == rule.id } || !canChange)
    Divider()
    Button("Remove…", role: .destructive) { removing = rule }.disabled(!canChange)
  }

  private func newRule() {
    editing = FeedRuleEditor.Editing(rule: FeedRule(name: "", feeds: feedID.map { [$0] } ?? []), isNew: true)
  }

  private func edit(_ id: UUID) {
    guard let rule = feeds.rules.rule(id) else { return }
    editing = FeedRuleEditor.Editing(rule: rule, isNew: false)
  }

  private func duplicate(_ rule: FeedRule) {
    var copy = rule
    copy.id = UUID()
    copy.name = String(localized: "\(rule.name) Copy")
    copy.origin = nil
    copy.created = nil
    do {
      let saved = try feeds.saveRule(copy)
      selection = saved.id
    } catch {
      store.presentedError = PresentedError(title: String(localized: "Couldn’t Save the Rule"), message: error.localizedDescription)
    }
  }

  private func move(_ id: UUID, by offset: Int) {
    guard let index = feeds.rules.rules.firstIndex(where: { $0.id == id }) else { return }
    feeds.rules.move(id, to: index + offset)
  }

  /// A rule dragged to another place. The list is only reordered while it shows every rule.
  private func move(_ offsets: IndexSet, to destination: Int) {
    var ids = feeds.rules.rules.map(\.id)
    ids.move(fromOffsets: offsets, toOffset: destination)
    for (position, id) in ids.enumerated() where feeds.rules.rules.firstIndex(where: { $0.id == id }) != position {
      feeds.rules.move(id, to: position)
    }
  }
}

private struct FeedRuleRow: View {
  @Environment(FeedStore.self) private var feeds
  let rule: FeedRule
  let number: Int
  let isFirst: Bool
  let isLast: Bool
  let feedTitles: [UUID: String]
  let categoryName: String?
  let stats: FeedRuleStats?
  let problem: String?
  let waiting: Int
  let setEnabled: (Bool) -> Void
  let edit: () -> Void
  let move: (Int) -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(number.formatted())
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .frame(minWidth: 18, alignment: .trailing)
        .accessibilityHidden(true)
      Toggle("Use “\(rule.name)”", isOn: Binding(get: { rule.isEnabled }, set: { setEnabled($0) }))
        .labelsHidden()
        .toggleStyle(.checkbox)
        .disabled(!feeds.canChange)
      VStack(alignment: .leading, spacing: 3) {
        Text(rule.name)
          .fontWeight(.medium)
          .foregroundStyle(rule.isEnabled ? .primary : .secondary)
          .lineLimit(1)
        Text(FeedRuleWords.what(rule, feedTitles: feedTitles))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
        Text(FeedRuleWords.action(rule.action, categoryName: categoryName))
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        let facts = FeedRuleWords.facts(stats, waiting: waiting)
        if !facts.isEmpty {
          Text(facts)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .lineLimit(1)
        }
        if let problem {
          ProblemLabel(text: problem, isWarning: true)
            .font(.caption)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityValue(rule.isEnabled ? Text("On") : Text("Off"))
      Spacer(minLength: 8)
      Button("Edit…", action: edit)
        .accessibilityLabel("Edit “\(rule.name)”…")
    }
    .padding(.vertical, 3)
    .accessibilityAction(named: "Move Up") { if !isFirst, feeds.canChange { move(-1) } }
    .accessibilityAction(named: "Move Down") { if !isLast, feeds.canChange { move(1) } }
  }
}

/// An episode that a series rule holds back for a while, in case a release in the quality it prefers comes.
private struct WaitingRow: View {
  let waiting: FeedWaiting
  let ruleName: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: "clock")
        .foregroundStyle(.orange)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: [waiting.show, waiting.episode].filter { !$0.isEmpty }.joined(separator: " "))
          .fontWeight(.medium)
        Text("Best so far: \(waiting.best)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(ruleName)
          .font(.caption)
          .foregroundStyle(.tertiary)
      }
      Spacer()
      Text("Until \(waiting.until.formatted(date: .abbreviated, time: .shortened))")
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }
    .accessibilityElement(children: .combine)
  }
}

/// New rules, and rules from and to files.
private struct FeedRulesBar: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  let newRule: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Button("New Rule…", systemImage: "plus", action: newRule)
        .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !feeds.canChange)
      Spacer()
      Button("Import Rules…", systemImage: "square.and.arrow.down") { FeedFiles.importRules(feeds: feeds, store: store) }
        .disabled(!feeds.canChange)
      Button("Export Rules…", systemImage: "square.and.arrow.up") { FeedFiles.exportRules(feeds: feeds, store: store, only: nil) }
        .disabled(feeds.rules.rules.isEmpty)
    }
    .buttonStyle(.borderless)
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .raisedGlass(in: .capsule)
  }
}

/// What a rule reads, looks for and does, in short words for its row.
enum FeedRuleWords {
  static func feeds(_ rule: FeedRule, feedTitles: [UUID: String]) -> String {
    guard !rule.feeds.isEmpty else { return String(localized: "All Feeds") }
    let names = rule.feeds.map { feedTitles[$0] ?? String(localized: "A feed that was removed") }
    if names.count <= 2 { return names.formatted(.list(type: .and)) }
    return String(localized: "\(names[0]) and \(names.count - 1) more")
  }

  /// The feeds, the series and the conditions.
  static func what(_ rule: FeedRule, feedTitles: [UUID: String]) -> String {
    var parts = [feeds(rule, feedTitles: feedTitles)]
    if let series = rule.series { parts.append(self.series(series)) }
    parts += rule.conditions.map(condition)
    if rule.conditions.isEmpty, rule.series == nil { parts.append(String(localized: "Every new item")) }
    return parts.joined(separator: " · ")
  }

  static func series(_ options: SeriesOptions) -> String {
    var parts = [options.title.isEmpty ? String(localized: "Each episode once") : String(localized: "Each episode of “\(options.title)” once")]
    if let start = options.start { parts.append(String(localized: "From \(start.title)")) }
    if let quality = options.quality, !quality.isEmpty { parts.append(Self.quality(quality)) }
    if options.wait > 0, options.quality?.isEmpty == false { parts.append(String(localized: "Waits up to \(duration(options.wait))")) }
    return parts.joined(separator: ", ")
  }

  static func quality(_ preference: QualityPreference) -> String {
    [preference.resolution.map { "\($0)p" }, preference.source?.title, preference.codec?.title].compactMap { $0 }.joined(separator: " ")
  }

  static func condition(_ condition: FeedCondition) -> String {
    switch condition {
    case .containsAll(let text): String(localized: "Contains “\(text)”")
    case .containsAny(let text): String(localized: "Contains any of “\(text)”")
    case .containsNone(let text): String(localized: "Leaves out “\(text)”")
    case .matches(let text): String(localized: "Matches “\(text)”")
    case .doesNotMatch(let text): String(localized: "Doesn’t match “\(text)”")
    case .size(let least?, let most?): String(localized: "Between \(Format.bytes(least)) and \(Format.bytes(most))")
    case .size(let least?, nil): String(localized: "At least \(Format.bytes(least))")
    case .size(nil, let most?): String(localized: "At most \(Format.bytes(most))")
    case .size(nil, nil): String(localized: "Any size")
    case .age(let most): String(localized: "Not older than \(duration(most))")
    case .category(let text): String(localized: "Feed category “\(text)”")
    case .seeds(let least): String(localized: "Seeds: at least \(least)")
    }
  }

  /// Where it goes and how it's added.
  static func action(_ action: FeedAction, categoryName: String?) -> String {
    var parts: [String] = []
    if let categoryName { parts.append(categoryName) }
    switch action.place {
    case .folder(let path)?: parts.append(FileManager.default.displayName(atPath: path))
    case .cloud?: parts.append(String(localized: "To the cloud"))
    case nil: break
    }
    if action.startsPaused { parts.append(String(localized: "Paused")) }
    if let priority = action.priority, priority != .normal { parts.append(priority.title) }
    if let limit = action.downloadLimit { parts.append("↓ " + Format.rate(Double(limit))) }
    if let limit = action.uploadLimit { parts.append("↑ " + Format.rate(Double(limit))) }
    parts += action.labels
    return parts.isEmpty ? String(localized: "Added like any other transfer") : parts.joined(separator: " · ")
  }

  /// How it did.
  static func facts(_ stats: FeedRuleStats?, waiting: Int) -> String {
    var parts: [String] = []
    if let downloads = stats?.downloads, downloads > 0 { parts.append(String(localized: "Downloads: \(downloads)")) }
    if let date = stats?.lastMatched { parts.append(String(localized: "Last fit \(date.formatted(.relative(presentation: .named)))")) }
    if waiting > 0 { parts.append(String(localized: "Waiting for a better quality: \(waiting)")) }
    return parts.joined(separator: " · ")
  }

  /// "3 days", "6 hours", in the person's language.
  static func duration(_ seconds: TimeInterval) -> String {
    Duration.seconds(max(seconds, 0)).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
  }
}
