import CloudStorage
import SwiftUI
import TorrentEngine

/// The pages that the Feeds tab leads to.
enum FeedPage: Hashable {
  case rules
  /// What was downloaded from feeds, by every rule or by some.
  case history(FeedHistoryFilter)
}

/// Whose downloads the history shows.
enum FeedHistoryFilter: Hashable {
  case everything
  /// What the person downloaded.
  case byHand
  case rule(UUID)
}

extension View {
  /// The pages of the Feeds tab, for its navigation stack.
  func feedPages() -> some View {
    navigationDestination(for: FeedPage.self) { page in
      switch page {
      case .rules: FeedRulesPage()
      case .history(let filter): FeedHistoryPage(filter: filter)
      }
    }
  }
}

extension FeedRule {
  /// A rule that's about to be made, with a first condition to type into.
  static func draft(reading feed: UUID?) -> FeedRule {
    FeedRule(name: "", feeds: feed.map { [$0] } ?? [], conditions: [.containsAll("")])
  }
}

/// At the top of the feeds' items: what downloads by itself, which leads to the rules.
struct FeedRulesCard: View {
  @Environment(FeedStore.self) private var feeds
  /// The feed that's chosen above, if one is. Then only the rules that read it count.
  let feed: Feed?

  var body: some View {
    let store = feeds.rules
    let rules = store.rules.filter { rule in feed.map { rule.reads($0.id) } ?? true }
    let on = rules.filter(\.isEnabled)
    let waiting = store.waiting.filter { entry in rules.contains { $0.id == entry.rule } }.count
    let problem = rules.lazy.compactMap { rule in store.problems[rule.id].map { CategoryWords.pair(rule.name, $0) } }.first
    NavigationLink(value: FeedPage.rules) {
      HStack(spacing: 12) {
        Image(systemName: on.isEmpty ? "bolt.slash" : "bolt.fill")
          .font(.title3)
          .foregroundStyle(on.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
          .frame(width: 30)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(rules.isEmpty ? String(localized: "Choose what downloads automatically") : String(localized: "Automatic Downloads"))
            .font(.subheadline.weight(.semibold))
          if !rules.isEmpty {
            Text(FeedRuleWords.summary(on: on.count, of: rules.count, waiting: waiting)).font(.caption).foregroundStyle(.secondary)
          }
          if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
        }
        .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
      }
      .padding(16)
      .frame(maxWidth: .infinity, alignment: .leading)
      .card(radius: 18)
      .contentShape(.rect(cornerRadius: 18))
    }
    .buttonStyle(.press)
    .foregroundStyle(.primary)
    .accessibilityHint("Shows the rules")
  }
}

/// The feeds' rules, in the order they're tried: the first whose conditions fit an item decides what happens with it.
/// Each can be turned on and off, moved by its handle, and opened to change it.
struct FeedRulesPage: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(Navigator.self) private var navigator
  @State private var editing: FeedRule?
  @State private var deleting: FeedRule?
  @State private var isImporting = false
  @State private var openRow: UUID?
  @State private var order: [UUID] = []
  @State private var held: UUID?
  @State private var heights: [UUID: CGFloat] = [:]
  /// Where the finger is compared to where it took the rule, and how far the rule's place has moved since.
  @State private var drag: CGFloat = 0
  @State private var shifted: CGFloat = 0
  private let spacing = Metrics.cardSpacing

  /// In the order on screen, which runs ahead of the store's while a rule is carried.
  private var shown: [FeedRule] {
    let rules = feeds.rules.rules
    let known = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let placed = order.compactMap { known[$0] }
    return placed + rules.filter { rule in !order.contains(rule.id) }
  }

  var body: some View {
    Group {
      if feeds.rules.rules.isEmpty { empty } else { list }
    }
    .onCanvas()
    .pageTitle(String(localized: "Feed Rules"))
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu("More", systemImage: "ellipsis") { FeedFileItems(isImporting: $isImporting) }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("New Rule", systemImage: "plus") { editing = .draft(reading: nil) }
          .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !feeds.canChange)
      }
    }
    .sheet(item: $editing) { rule in FeedRuleEditor(rule: rule, isNew: feeds.rules.rule(rule.id) == nil) }
    .confirmationDialog(
      "Remove This Rule?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting
    ) { rule in
      Button("Remove", role: .destructive) { Motion.run { feeds.removeRule(rule.id) } }
    } message: { rule in
      FeedRuleWords.removal(of: rule)
    }
    .feedFileImporter(isPresented: $isImporting)
    .onChange(of: feeds.rules.rules.map(\.id), initial: true) { _, new in
      // The store's order comes back at once, but a rule that's carried stays under the finger until it's put down.
      if held == nil { order = new }
    }
  }

  private var empty: some View {
    ScrollView {
      ContentUnavailableView {
        Label("No Rules", systemImage: "bolt.badge.automatic")
      } description: {
        Text("A rule downloads new items of your feeds by itself: by words, size or age, or each episode of a series once.")
      } actions: {
        Button("New Rule…") { editing = .draft(reading: nil) }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
          .disabled(!feeds.canChange)
        Button("Import Rules…") { isImporting = true }.buttonBorderShape(.capsule)
          .disabled(!feeds.canChange)
      }
      .centredInFreeSpace()
    }
    .scrollBounceBehavior(.basedOnSize)
  }

  private var list: some View {
    ScrollView {
      VStack(spacing: spacing) {
        Text("Rules are tried from the top. The first one whose conditions fit an item decides what happens with it.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .besideCards()
        if !feeds.rules.waiting.isEmpty { FeedWaitingCard(waiting: feeds.rules.waiting) }
        let rules = shown
        ForEach(Array(rules.enumerated()), id: \.element.id) { index, rule in
          row(rule, at: index, of: rules.count)
        }
        NavigationLink(value: FeedPage.history(.everything)) {
          HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").font(.title3).foregroundStyle(.tint).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
              Text("History").font(.subheadline.weight(.semibold))
              Text(FeedRuleWords.lastDownload(feeds.rules.history.first)).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
          }
          .padding(16)
          .frame(maxWidth: .infinity, alignment: .leading)
          .card(radius: 18)
          .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.press)
        .foregroundStyle(.primary)
        .padding(.top, 12)
      }
      .padding(.horizontal, Metrics.margin)
      .padding(.bottom, 24)
      .frame(maxWidth: Metrics.readable)
      .frame(maxWidth: .infinity)
    }
    .softBottomEdge()
    .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
  }

  private func row(_ rule: FeedRule, at index: Int, of count: Int) -> some View {
    let isHeld = held == rule.id
    // A server that doesn't let this device change its rules still shows them, and they can be exported.
    let canChange = feeds.canChange
    return SwipeRow(
      id: rule.id, openRow: $openRow, isEnabled: held == nil && canChange, radius: 20,
      leading: [
        SwipeAction(
          id: "toggle", title: rule.isEnabled ? String(localized: "Turn Off") : String(localized: "Turn On"),
          symbol: rule.isEnabled ? "bolt.slash" : "bolt", tint: .indigo
        ) { Motion.run { feeds.rules.setEnabled(rule.id, !rule.isEnabled) } }
      ],
      trailing: [
        SwipeAction(id: "remove", title: String(localized: "Remove"), symbol: "trash", tint: .red) {
          Haptics.play(.warning)
          deleting = rule
        }
      ]
    ) {
      FeedRuleCard(rule: rule, position: index + 1, isLifted: isHeld)
        .overlay(alignment: .topTrailing) { if count > 1, canChange { handle(rule.id) } }
        .contentShape(.rect(cornerRadius: 20))
        .onTapGesture { if openRow != nil { openRow = nil } else { editing = rule } }
        .contextMenu {
          Button("Edit…", systemImage: "pencil") { editing = rule }
          Button(rule.isEnabled ? "Turn Off" : "Turn On", systemImage: rule.isEnabled ? "bolt.slash" : "bolt") { feeds.rules.setEnabled(rule.id, !rule.isEnabled) }
            .disabled(!canChange)
          Button("Duplicate", systemImage: "plus.square.on.square") { duplicate(rule, after: index) }
            .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !canChange)
          let store = feeds
          let id = rule.id
          ShareLink(item: FeedRulesFile { await store.exportRules([id]) }, preview: SharePreview(rule.name)) {
            Label("Export…", systemImage: "square.and.arrow.up")
          }
          Button("History", systemImage: "clock.arrow.circlepath") { navigator.feeds.append(.history(.rule(rule.id))) }
          Divider()
          Button("Remove Rule…", systemImage: "trash", role: .destructive) { deleting = rule }
            .disabled(!canChange)
        }
        .accessibilityAction(named: "Edit") { editing = rule }
        .accessibilityActions {
          if index > 0, canChange {
            Button("Move Up") { place(rule.id, at: index - 1) }
            Button("Move to Top") { place(rule.id, at: 0) }
          }
          if index < count - 1, canChange {
            Button("Move Down") { place(rule.id, at: index + 1) }
            Button("Move to Bottom") { place(rule.id, at: count - 1) }
          }
        }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights[rule.id] = $0 }
    .scaleEffect(isHeld && !Motion.isReduced ? 1.03 : 1)
    .offset(y: isHeld ? drag - shifted : 0)
    .zIndex(isHeld ? 1 : 0)
  }

  // MARK: Carrying a rule

  private func handle(_ id: UUID) -> some View {
    Image(systemName: "line.3.horizontal")
      .font(.body.weight(.semibold))
      .foregroundStyle(held == id ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
      .frame(width: 52, height: 58)
      .contentShape(.rect)
      .gesture(
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
          .onChanged { move(id, by: $0.translation.height) }
          .onEnded { drop(id, velocity: $0.velocity.height) }
      )
      .accessibilityHidden(true)
  }

  private func move(_ id: UUID, by distance: CGFloat) {
    if held != id {
      Haptics.prepare()
      Haptics.play(.lift)
      openRow = nil
      drag = 0
      shifted = 0
      withAnimation(Motion.considerate(Motion.light)) { held = id }
    }
    drag = distance
    guard let index = order.firstIndex(of: id) else { return }
    let ahead = drag - shifted
    if ahead > 0, index + 1 < order.count {
      let step = (heights[order[index + 1]] ?? 120) + spacing
      if ahead > step * 0.55 { swap(index, index + 1, shift: step) }
    } else if ahead < 0, index > 0 {
      let step = (heights[order[index - 1]] ?? 120) + spacing
      if -ahead > step * 0.55 { swap(index, index - 1, shift: -step) }
    }
  }

  private func swap(_ a: Int, _ b: Int, shift: CGFloat) {
    Haptics.play(.shift)
    // The carried rule's place jumps while the rule itself stays under the finger, so both change together.
    withAnimation(Motion.considerate(Motion.light)) {
      order.swapAt(a, b)
      shifted += shift
    }
  }

  private func drop(_ id: UUID, velocity: CGFloat) {
    guard held == id else { return }
    Haptics.play(.land)
    if let index = order.firstIndex(of: id) { feeds.rules.move(id, to: index) }
    withAnimation(Motion.release(velocity: velocity, distance: shifted - drag, duration: 0.38, bounce: 0.24)) {
      held = nil
      drag = 0
      shifted = 0
    }
  }

  private func place(_ id: UUID, at index: Int) {
    guard let old = order.firstIndex(of: id), order.indices.contains(index) else { return }
    Haptics.play(.shift)
    Motion.run(Motion.light) { order.move(fromOffsets: [old], toOffset: index > old ? index + 1 : index) }
    feeds.rules.move(id, to: index)
  }

  /// A copy right after it, switched off, so that the two never take the same items.
  private func duplicate(_ rule: FeedRule, after index: Int) {
    var copy = rule
    copy.id = UUID()
    copy.name = String(localized: "\(rule.name) (Copy)")
    copy.isEnabled = false
    copy.origin = nil
    copy.created = nil
    do {
      let saved = try feeds.saveRule(copy)
      feeds.rules.move(saved.id, to: index + 1)
      Haptics.play(.success)
      editing = saved
    } catch {
      Haptics.play(.failure)
      navigator.say(error.localizedDescription, symbol: "exclamationmark.triangle")
    }
  }
}

/// One rule in the list: what it asks, which feeds it reads, how it's doing, and its switch.
private struct FeedRuleCard: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(TorrentStore.self) private var transfers
  /// The shown server's connections while one is, which its rules name.
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dynamicTypeSize) private var typeSize
  let rule: FeedRule
  let position: Int
  var isLifted = false

  var body: some View {
    let store = feeds.rules
    HStack(alignment: .top, spacing: 12) {
      Text(position.formatted())
        .font(.system(.subheadline, design: .rounded).weight(.bold))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .frame(minWidth: 30, minHeight: 30)
        .background(Color.well, in: .circle)
        .accessibilityLabel(Text("Place \(position)"))
      VStack(alignment: .leading, spacing: 4) {
        HStack(alignment: .top, spacing: 8) {
          Text(rule.name)
            .font(.headline)
            .lineLimit(typeSize.isAccessibilitySize ? 5 : 2)
            .frame(maxWidth: .infinity, alignment: .leading)
          Toggle(rule.name, isOn: Binding(get: { rule.isEnabled }, set: { isOn in Motion.run(Motion.light) { store.setEnabled(rule.id, isOn) } }))
            .labelsHidden()
            .disabled(!feeds.canChange)
        }
        Text(FeedRuleWords.conditions(of: rule))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(typeSize.isAccessibilitySize ? 6 : 3)
        if let series = rule.series {
          Label(FeedRuleWords.series(series), systemImage: "tv").labelStyle(TightLabelStyle()).font(.footnote).foregroundStyle(.secondary)
        }
        Label(FeedRuleWords.feeds(of: rule, in: feeds.feeds), systemImage: "dot.radiowaves.left.and.right")
          .labelStyle(TightLabelStyle())
          .font(.footnote)
          .foregroundStyle(.secondary)
          .lineLimit(2)
        if let action = FeedRuleWords.action(rule.action, store: transfers, cloud: cloud) {
          Label(action, systemImage: "arrow.down.circle").labelStyle(TightLabelStyle()).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
        }
        if let line = FeedRuleWords.stats(store.stats[rule.id]) { Text(line).font(.caption).foregroundStyle(.tertiary) }
        if let problem = store.problems[rule.id] {
          Label { Text(problem).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(.footnote)
            .foregroundStyle(.orange)
        }
      }
      // Room for the handle.
      .padding(.trailing, 36)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .card(radius: 20, isLifted: isLifted)
    // One element, like a transfer's card, so that its actions (Edit, Turn Off, Remove, Move Up…) are where VoiceOver is.
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(rule.name)
    .accessibilityValue(spoken)
    .accessibilityAddTraits(.isButton)
  }

  /// Everything the card says, in its order.
  private var spoken: String {
    let store = feeds.rules
    let parts: [String?] = [
      String(localized: "Place \(position)"), rule.isEnabled ? String(localized: "On") : String(localized: "Off"), FeedRuleWords.conditions(of: rule),
      rule.series.map { FeedRuleWords.series($0) }, FeedRuleWords.feeds(of: rule, in: feeds.feeds),
      FeedRuleWords.action(rule.action, store: transfers, cloud: cloud), FeedRuleWords.stats(store.stats[rule.id]), store.problems[rule.id],
    ]
    return parts.compactMap { $0 }.joined(separator: ", ")
  }
}

/// Episodes that wait for a better quality, the one that's due first first.
struct FeedWaitingCard: View {
  @Environment(FeedStore.self) private var feeds
  let waiting: [FeedWaiting]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      GroupTitle("Waiting for a Better Quality")
      VStack(spacing: 0) {
        let shown = Array(waiting.prefix(20))
        ForEach(shown) { entry in
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(entry.show) \(entry.episode)").font(.subheadline.weight(.semibold))
            Text("Best so far: \(entry.best)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Text("Takes the best that came at \(FeedRuleWords.moment(entry.until))").font(.caption).foregroundStyle(.secondary)
            if let rule = feeds.rules.rule(entry.rule) { Text(verbatim: rule.name).font(.caption2).foregroundStyle(.tertiary) }
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 12)
          .frame(maxWidth: .infinity, minHeight: Metrics.touch, alignment: .leading)
          .accessibilityElement(children: .combine)
          if entry.id != shown.last?.id { Divider().padding(.leading, 16) }
        }
        if waiting.count > shown.count {
          Text("And \(waiting.count - shown.count) more").font(.caption).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
      }
      .card(radius: 20)
    }
  }
}

/// What rules, their conditions and what they'd do are called, in short lines.
@MainActor
enum FeedRuleWords {
  static func summary(on: Int, of total: Int, waiting: Int) -> String {
    var parts = [on == 0 ? String(localized: "Every rule is off") : String(localized: "Rules on: \(on) of \(total)")]
    if waiting > 0 { parts.append(String(localized: "Waiting for a better quality: \(waiting)")) }
    return parts.joined(separator: " · ")
  }

  static func condition(_ condition: FeedCondition) -> String {
    func cut(_ text: String) -> String { text.count > 60 ? String(text.prefix(60)) + "…" : text }
    switch condition {
    case .containsAll(let text): return String(localized: "Contains “\(cut(text))”")
    case .containsAny(let text): return String(localized: "Contains any of “\(cut(text))”")
    case .containsNone(let text): return String(localized: "Contains none of “\(cut(text))”")
    case .matches(let text): return String(localized: "Matches “\(cut(text))”")
    case .doesNotMatch(let text): return String(localized: "Doesn’t match “\(cut(text))”")
    case .size(let least?, let most?): return String(localized: "Size from \(Format.bytes(least)) to \(Format.bytes(most))")
    case .size(let least?, nil): return String(localized: "Size at least \(Format.bytes(least))")
    case .size(nil, let most?): return String(localized: "Size at most \(Format.bytes(most))")
    case .size(nil, nil): return String(localized: "Any size")
    case .age(let most): return String(localized: "Published within \(duration(most))")
    case .category(let text): return String(localized: "Feed category “\(cut(text))”")
    case .seeds(let least): return String(localized: "Seeds: at least \(least)")
    }
  }

  /// What a rule asks, in one line.
  static func conditions(of rule: FeedRule) -> String {
    let asked = rule.conditions.filter { !$0.asksNothing }
    guard !asked.isEmpty else {
      return rule.series == nil ? String(localized: "No conditions: takes every new item") : String(localized: "No conditions besides the series")
    }
    return asked.map(condition).joined(separator: " · ")
  }

  static func feeds(of rule: FeedRule, in all: [Feed]) -> String {
    guard !rule.feeds.isEmpty else { return String(localized: "All Feeds") }
    let names = rule.feeds.compactMap { id in all.first { $0.id == id }?.title }
    guard !names.isEmpty else { return String(localized: "A feed that was removed") }
    let first = names.prefix(2).joined(separator: ", ")
    return names.count > 2 ? String(localized: "\(first) and \(names.count - 2) more") : first
  }

  static func series(_ series: SeriesOptions) -> String {
    var parts = [series.title.isEmpty ? String(localized: "Each episode once") : String(localized: "Each episode of “\(series.title)” once")]
    if let start = series.start { parts.append(String(localized: "From \(start.title)")) }
    if let quality = series.quality, !quality.isEmpty { parts.append(Self.quality(quality)) }
    return parts.joined(separator: " · ")
  }

  static func quality(_ quality: QualityPreference) -> String {
    [quality.resolution.map { "\($0)p" }, quality.source?.title, quality.codec?.title].compactMap { $0 }.joined(separator: " ")
  }

  /// Where what it takes goes, and how, when that's not just the usual. `cloud` has the connections of whoever has the rule.
  static func action(_ action: FeedAction, store: TorrentStore, cloud: CloudStore) -> String? {
    var parts: [String] = []
    if let category = action.category { parts.append(store.shownCategories.category(category)?.name ?? String(localized: "Removed Category")) }
    switch action.place {
    case .folder(let path)?: parts.append(FilesApp.name(of: URL(filePath: path, directoryHint: .isDirectory)))
    case .cloud(let account, let path)?: parts.append(cloud.title(of: CloudLocation(account: account, path: path)))
    case nil: break
    }
    if action.startsPaused { parts.append(String(localized: "Paused")) }
    if let priority = action.priority, priority != .normal { parts.append(priority.title) }
    if !action.labels.isEmpty { parts.append(action.labels.joined(separator: ", ")) }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  static func stats(_ stats: FeedRuleStats?) -> String? {
    guard let stats else { return nil }
    var parts: [String] = []
    if let date = stats.lastMatched { parts.append(String(localized: "Last match: \(date.formatted(.relative(presentation: .named)))")) }
    if let count = stats.downloads, count > 0 { parts.append(String(localized: "Downloaded: \(count)")) }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  static func lastDownload(_ entry: FeedHistoryEntry?) -> String {
    guard let entry else { return String(localized: "What rules download from your feeds, and what you download from them yourself, is listed here.") }
    return String(localized: "Last: \(entry.title), \(entry.date.formatted(.relative(presentation: .named)))")
  }

  /// What removing a rule keeps, and what a series rule forgets.
  static func removal(of rule: FeedRule) -> Text {
    let kept = String(localized: "What it downloaded stays. Its history stays too, under its name.")
    // One text of both, since joining Texts with + is deprecated from iOS 26 on.
    return Text(verbatim: rule.series == nil ? kept : kept + " " + String(localized: "It forgets which episodes it took."))
  }

  /// "3 days", "1 hour, 30 minutes".
  static func duration(_ seconds: TimeInterval) -> String {
    Duration.seconds(max(seconds, 0)).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
  }

  /// A time today, or a day with its time.
  static func moment(_ date: Date) -> String {
    Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday(.wide).hour().minute())
  }

  // MARK: What a rule would do

  static func decision(_ entry: FeedPreviewEntry, rules: FeedRuleStore) -> String {
    switch entry.decision {
    case .download: return String(localized: "Downloads now")
    case .wait:
      return entry.waitsUntil.map { String(localized: "Waits until \(moment($0)).") } ?? String(localized: "Waits for it")
    case .skip: return String(localized: "Fits, but isn’t taken")
    case .noMatch: return String(localized: "Doesn’t fit")
    case .downloaded: return String(localized: "Downloaded already")
    case .otherRule:
      if let name = entry.otherRule.flatMap({ rules.rule($0)?.name }) { return String(localized: "Taken by “\(name)”, which comes first") }
      return String(localized: "Taken by a rule that comes first")
    }
  }

  static func symbol(_ decision: FeedVerdict.Decision) -> String {
    switch decision {
    case .download: "arrow.down.circle.fill"
    case .wait: "clock.fill"
    case .skip: "arrow.uturn.forward.circle"
    case .noMatch: "minus.circle"
    case .downloaded: "checkmark.circle.fill"
    case .otherRule: "arrow.triangle.branch"
    }
  }

  static func tint(_ decision: FeedVerdict.Decision) -> Color {
    switch decision {
    case .download: .download
    case .wait: .orange
    case .skip, .otherRule: .indigo
    case .noMatch: .secondary
    case .downloaded: .upload
    }
  }
}

extension FeedCondition {
  /// Words or a pattern that were left empty ask nothing, and aren't saved.
  var asksNothing: Bool {
    switch self {
    case .containsAll(let text), .containsAny(let text), .containsNone(let text), .matches(let text), .doesNotMatch(let text), .category(let text):
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .size(let least, let most): least == nil && most == nil
    case .age, .seeds: false
    }
  }

  /// Its words or pattern, for the kinds that have them.
  var ruleText: String? {
    switch self {
    case .containsAll(let text), .containsAny(let text), .containsNone(let text), .matches(let text), .doesNotMatch(let text), .category(let text): text
    case .size, .age, .seeds: nil
    }
  }
}
