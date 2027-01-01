import CloudStorage
import SwiftUI
import TorrentEngine

/// Makes or changes a feed rule: the feeds it reads, its conditions, how it follows a series and what happens with what it
/// takes, beside a preview over the items there are now that says for each whether and why it fits. Nothing is saved until
/// Save, and the preview changes nothing.
struct FeedRuleEditor: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  let isNew: Bool
  private let original: FeedRule
  @State private var rule: FeedRule
  @State private var conditions: [ConditionItem]
  @State private var labels: String
  @State private var preview: [FeedPreviewEntry]?
  @State private var appliesNow = false
  @State private var problem: String?
  @State private var isDiscarding = false
  @State private var isDeleting = false
  @State private var isResetting = false
  @State private var width: CGFloat = 0

  init(rule: FeedRule, isNew: Bool) {
    self.isNew = isNew
    original = rule
    _rule = State(initialValue: rule)
    _conditions = State(initialValue: rule.conditions.map { ConditionItem(condition: $0) })
    _labels = State(initialValue: rule.action.labels.joined(separator: ", "))
  }

  /// The rule as it would be saved: words that were left empty ask nothing.
  private var draft: FeedRule {
    var draft = rule
    draft.conditions = conditions.map(\.condition).filter { !$0.asksNothing }
    draft.action.labels = Self.labels(in: labels)
    return draft
  }

  private var hasChanges: Bool {
    var before = original
    before.conditions = before.conditions.filter { !$0.asksNothing }
    return draft != before
  }

  private var downloadsNow: Int { preview?.filter { $0.decision == .download }.count ?? 0 }

  var body: some View {
    NavigationStack {
      Group {
        // Where there's room, the preview stays in sight beside the rule.
        if width >= 760 {
          HStack(spacing: 0) {
            form(showsPreview: false)
            Divider().ignoresSafeArea(edges: .bottom)
            FeedRulePreviewList(entries: preview, isOn: rule.isEnabled, appliesNow: $appliesNow).frame(width: min(max(width * 0.42, 320), 440))
          }
        } else {
          form(showsPreview: true)
        }
      }
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .navigationTitle(isNew ? String(localized: "New Rule") : draft.name.isEmpty ? draft.suggestedName : draft.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark", action: cancel) } }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) { BigButton(title: isNew ? "Add Rule" : "Save", detail: saveDetail, action: save).disabled(!feeds.canChange) }
    }
    .presentationSizing(.page)
    .interactiveDismissDisabled(hasChanges)
    .task(id: draft) { await refreshPreview() }
    .alert("Couldn’t Save the Rule", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") { problem = nil }
    } message: {
      Text(problem ?? "")
    }
    .confirmationDialog("Discard your changes to this rule?", isPresented: $isDiscarding, titleVisibility: .visible) {
      Button("Discard Changes", role: .destructive) { dismiss() }
    }
    .confirmationDialog("Remove This Rule?", isPresented: $isDeleting, titleVisibility: .visible) {
      Button("Remove", role: .destructive) {
        feeds.removeRule(rule.id)
        dismiss()
      }
    } message: {
      FeedRuleWords.removal(of: original)
    }
    .confirmationDialog("Reset the Episodes of This Rule?", isPresented: $isResetting, titleVisibility: .visible) {
      Button("Reset Episodes", role: .destructive) {
        feeds.rules.resetEpisodes(rule.id)
        Haptics.play(.success)
        navigator.say(String(localized: "Episodes reset"), symbol: "arrow.counterclockwise")
      }
    } message: {
      Text("It takes them again when they come, also ones it downloaded before.")
    }
  }

  private func form(showsPreview: Bool) -> some View {
    Form {
      Group {
        // A server's rule that this device may only look at shows as it is, with what it would take.
        Group {
          nameSection
          feedsSection
          conditionsSection
          seriesSection
          actionSection
        }
        .disabled(!feeds.canChange)
        if showsPreview { previewSection }
        if !isNew, feeds.canChange { manageSection }
      }
      .listRowBackground(Color.cardFill)
    }
    .canvasForm()
    .scrollDismissesKeyboard(.interactively)
  }

  // MARK: The parts of a rule

  private var nameSection: some View {
    Section {
      TextField("Name", text: $rule.name, prompt: Text(draft.suggestedName))
        .submitLabel(.done)
      Toggle("On", isOn: $rule.isEnabled)
    } footer: {
      if !rule.isEnabled { Text("While it’s off, it downloads nothing.") }
    }
  }

  private var feedsSection: some View {
    Section {
      NavigationLink {
        FeedChoicePage(chosen: $rule.feeds)
      } label: {
        LabeledContent("Feeds", value: FeedRuleWords.feeds(of: rule, in: feeds.feeds))
      }
    } footer: {
      if rule.feeds.isEmpty { Text("It reads every feed, also those you add later.") }
    }
  }

  private var conditionsSection: some View {
    Section {
      ForEach($conditions) { $item in FeedConditionRow(condition: $item.condition) }
        .onDelete { offsets in Motion.run { conditions.remove(atOffsets: offsets) } }
      Menu {
        ForEach(FeedConditionKind.allCases) { kind in
          Button(kind.title, systemImage: kind.symbol) {
            Haptics.play(.tick)
            Motion.run { conditions.append(ConditionItem(condition: kind.condition(from: .containsAll("")))) }
          }
        }
      } label: {
        Label("Add Condition", systemImage: "plus")
      }
      .disabled(conditions.count >= FeedRule.maximumConditions)
    } header: {
      Text("Conditions")
    } footer: {
      VStack(alignment: .leading, spacing: 8) {
        if draft.conditions.isEmpty, rule.series == nil {
          Label("Without conditions, it downloads every new item of its feeds.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        Text("All of them have to fit. Words are found without capital letters or accents, also where titles have dots or underscores between them. Separate words with spaces or commas; “quotes” keep a phrase together. Patterns are regular expressions.")
      }
    }
  }

  private var seriesSection: some View {
    Section {
      Toggle(
        "Follow a Series",
        isOn: Binding(get: { rule.series != nil }, set: { isOn in Motion.run { rule.series = isOn ? (rule.series ?? SeriesOptions()) : nil } }))
      if rule.series != nil {
        FeedSeriesFields(series: Binding(get: { rule.series ?? SeriesOptions() }, set: { rule.series = $0 }))
      }
    } header: {
      Text("Series")
    } footer: {
      Text(
        rule.series == nil
          ? "A rule for a series downloads each episode only once, also when several releases of it come."
          : "Episodes are recognized by numbers such as S01E02 or 1x02, by a date or by a part. Each comes once, also from different feeds. After the first release of an episode, Swirl waits as long as you choose for the quality you prefer, then takes the best that came.")
    }
  }

  private var actionSection: some View {
    Section {
      let categories = store.shownCategories.categories
      if !categories.isEmpty || rule.action.category != nil {
        Picker("Category", selection: $rule.action.category.felt) {
          Text("By the Categories’ Rules").tag(String?.none)
          ForEach(categories) { Text($0.name).tag(Optional($0.id)) }
          if let id = rule.action.category, store.shownCategories.category(id) == nil { Text("Removed Category").tag(Optional(id)) }
        }
      }
      FeedPlaceRow(place: $rule.action.place)
      Toggle("Add Paused", isOn: $rule.action.startsPaused)
      Picker("Priority", selection: $rule.action.priority.felt) {
        Text("Category’s or Normal").tag(TransferPriority?.none)
        ForEach(TransferPriority.ordered) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
      }
      Toggle("Limit Download Speed", isOn: limit(\.downloadLimit, startingAt: 1_024 * 1_024).animation(Motion.considerate(Motion.regular)))
      if rule.action.downloadLimit != nil { KilobyteRow(title: "Download Limit", value: kilobytes(\.downloadLimit)) }
      Toggle("Limit Upload Speed", isOn: limit(\.uploadLimit, startingAt: 100 * 1_024).animation(Motion.considerate(Motion.regular)))
      if rule.action.uploadLimit != nil { KilobyteRow(title: "Upload Limit", value: kilobytes(\.uploadLimit)) }
      LabeledContent("Labels") {
        TextField("Labels", text: $labels, prompt: Text("None"))
          .multilineTextAlignment(.trailing)
          .autocorrectionDisabled()
      }
    } header: {
      Text("What Happens")
    } footer: {
      Text("Without a category of its own, the categories’ rules choose one, and they can ask which feed it came from. A place chosen here comes before the category’s.")
    }
  }

  private var previewSection: some View {
    Section {
      FeedRulePreviewRows(entries: preview, isOn: rule.isEnabled, appliesNow: $appliesNow)
    } header: {
      Text("Preview")
    } footer: {
      Text("Over the items its feeds have now. Nothing is downloaded until you save.")
    }
  }

  private var manageSection: some View {
    Section {
      NavigationLink("History") { FeedHistoryPage(filter: .rule(rule.id), opensTransfers: false) }
      if original.series != nil {
        let taken = feeds.rules.ledger.taken[rule.id.uuidString]?.count ?? 0
        if taken > 0 { Text("Episodes it took: \(taken)").foregroundStyle(.secondary) }
        Button("Reset Episodes…") {
          Haptics.play(.warning)
          isResetting = true
        }
      }
      Button("Remove Rule…", role: .destructive) {
        Haptics.play(.warning)
        isDeleting = true
      }
    }
  }

  private func limit(_ path: WritableKeyPath<FeedAction, Int?>, startingAt value: Int) -> Binding<Bool> {
    Binding { rule.action[keyPath: path] != nil } set: { rule.action[keyPath: path] = $0 ? value : nil }
  }

  /// Up to 10 GB/s, as for categories, so that no typed number can overflow.
  private func kilobytes(_ path: WritableKeyPath<FeedAction, Int?>) -> Binding<Int> {
    Binding { (rule.action[keyPath: path] ?? 0) / 1_024 } set: { rule.action[keyPath: path] = min(max($0, 1), 10_000_000) * 1_024 }
  }

  /// "Films, Linux" is two labels.
  private static func labels(in text: String) -> [String] {
    var seen = Set<String>()
    return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  // MARK: Saving

  private var saveDetail: String? {
    guard appliesNow, rule.isEnabled, downloadsNow > 0 else { return nil }
    return String(localized: "Also downloads now: \(downloadsNow)")
  }

  private func refreshPreview() async {
    // The rule changes with every letter that's typed. The preview waits until it rests for a moment.
    if preview != nil {
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
    }
    let entries = await feeds.preview(draft)
    guard !Task.isCancelled else { return }
    preview = entries
  }

  private func save() {
    // A pattern that can't be used is said here, also for a server's rule, which goes there without being tried first.
    if let reason = draft.tidied.problems.first {
      Haptics.play(.failure)
      problem = reason
      return
    }
    do {
      try feeds.saveRule(draft, applyingNow: appliesNow && downloadsNow > 0)
      Haptics.play(.success)
      dismiss()
    } catch {
      Haptics.play(.failure)
      problem = error.localizedDescription
    }
  }

  private func cancel() {
    guard hasChanges else { return dismiss() }
    Haptics.play(.warning)
    isDiscarding = true
  }
}

/// A condition with an identity of its own while it's being changed, so that the right one is removed.
struct ConditionItem: Identifiable, Hashable {
  let id = UUID()
  var condition: FeedCondition
}

/// The kinds of conditions, as they're offered.
enum FeedConditionKind: String, CaseIterable, Identifiable {
  case containsAll, containsAny, containsNone, matches, doesNotMatch, size, age, category, seeds

  var id: String { rawValue }

  init(_ condition: FeedCondition) {
    switch condition {
    case .containsAll: self = .containsAll
    case .containsAny: self = .containsAny
    case .containsNone: self = .containsNone
    case .matches: self = .matches
    case .doesNotMatch: self = .doesNotMatch
    case .size: self = .size
    case .age: self = .age
    case .category: self = .category
    case .seeds: self = .seeds
    }
  }

  var title: String {
    switch self {
    case .containsAll: String(localized: "Contains all of")
    case .containsAny: String(localized: "Contains any of")
    case .containsNone: String(localized: "Contains none of")
    case .matches: String(localized: "Matches the pattern")
    case .doesNotMatch: String(localized: "Doesn’t match the pattern")
    case .size: String(localized: "Size")
    case .age: String(localized: "Age")
    case .category: String(localized: "Category in the feed")
    case .seeds: String(localized: "Seeds")
    }
  }

  var symbol: String {
    switch self {
    case .containsAll: "text.badge.checkmark"
    case .containsAny: "text.badge.plus"
    case .containsNone: "text.badge.xmark"
    case .matches: "chevron.left.forwardslash.chevron.right"
    case .doesNotMatch: "chevron.left.slash.chevron.right"
    case .size: "internaldrive"
    case .age: "calendar"
    case .category: "tag"
    case .seeds: "person.2"
    }
  }

  /// A condition of this kind, with the words of `old` where both kinds have words.
  func condition(from old: FeedCondition) -> FeedCondition {
    let text = old.ruleText ?? ""
    switch self {
    case .containsAll: return .containsAll(text)
    case .containsAny: return .containsAny(text)
    case .containsNone: return .containsNone(text)
    case .matches: return .matches(text)
    case .doesNotMatch: return .doesNotMatch(text)
    case .category: return .category(text)
    case .size: return .size(atLeast: nil, atMost: nil)
    case .age: return .age(atMost: 7 * 86_400)
    case .seeds: return .seeds(atLeast: 1)
    }
  }
}

/// One condition: its kind, which can be changed, and what it asks.
private struct FeedConditionRow: View {
  @Binding var condition: FeedCondition

  private var kind: FeedConditionKind { FeedConditionKind(condition) }
  private var size: (least: Int64?, most: Int64?) {
    if case .size(let least, let most) = condition { return (least, most) }
    return (nil, nil)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Menu {
        Picker(
          "Condition",
          selection: Binding(
            get: { kind },
            set: { new in
              guard new != kind else { return }
              Haptics.play(.tick)
              condition = new.condition(from: condition)
            })
        ) {
          ForEach(FeedConditionKind.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
        }
      } label: {
        HStack(spacing: 4) {
          Label(kind.title, systemImage: kind.symbol)
          Image(systemName: "chevron.up.chevron.down").imageScale(.small)
        }
        .font(.subheadline.weight(.semibold))
        .frame(minHeight: Metrics.touch)
        .contentShape(.rect)
      }
      // Only its label opens it, so that the field below can be typed into.
      .buttonStyle(.borderless)
      .accessibilityLabel("Condition")
      .accessibilityValue(kind.title)
      field
    }
  }

  @ViewBuilder private var field: some View {
    switch condition {
    case .containsAll, .containsAny, .containsNone:
      TextField(kind.title, text: text, prompt: Text(verbatim: "ubuntu lts, “open movie”"), axis: .vertical)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    case .category:
      TextField(kind.title, text: text, prompt: Text(verbatim: "TV, Anime"), axis: .vertical)
        .autocorrectionDisabled()
    case .matches, .doesNotMatch:
      TextField(kind.title, text: text, prompt: Text(verbatim: "^Show[ .]S\\d+E\\d+"), axis: .vertical)
        .font(.body.monospaced())
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      // An empty one isn't saved, so it isn't a mistake either.
      if !condition.asksNothing, let problem = FeedRule(name: "", conditions: [condition]).problems.first { NoticeLabel(text: problem) }
    case .size:
      SizeLimitField(title: "At Least", bytes: Binding(get: { size.least }, set: { condition = .size(atLeast: $0, atMost: size.most) }))
      SizeLimitField(title: "At Most", bytes: Binding(get: { size.most }, set: { condition = .size(atLeast: size.least, atMost: $0) }))
      if let least = size.least, let most = size.most, least > most {
        NoticeLabel(text: String(localized: "The smallest size is larger than the largest, so nothing fits."))
      }
      Text("An item whose feed doesn’t give its size doesn’t fit.").font(.footnote).foregroundStyle(.secondary)
    case .age(let most):
      Picker("At Most", selection: Binding(get: { most }, set: { condition = .age(atMost: $0) }).felt) {
        ForEach(Self.ages(including: most), id: \.self) { Text(FeedRuleWords.duration($0)).tag($0) }
      }
    case .seeds(let least):
      Picker("At Least", selection: Binding(get: { least }, set: { condition = .seeds(atLeast: $0) }).felt) {
        ForEach(Self.seeds(including: least), id: \.self) { Text($0.formatted()).tag($0) }
      }
      Text("Only items whose feed says how many seeds they have can fit.").font(.footnote).foregroundStyle(.secondary)
    }
  }

  private var text: Binding<String> {
    Binding {
      condition.ruleText ?? ""
    } set: { typed in
      let new = String(typed.prefix(FeedCondition.maximumTextLength))
      switch condition {
      case .containsAll: condition = .containsAll(new)
      case .containsAny: condition = .containsAny(new)
      case .containsNone: condition = .containsNone(new)
      case .matches: condition = .matches(new)
      case .doesNotMatch: condition = .doesNotMatch(new)
      case .category: condition = .category(new)
      case .size, .age, .seeds: break
      }
    }
  }

  private static func ages(including current: TimeInterval) -> [TimeInterval] {
    let usual: [TimeInterval] = [3_600, 6 * 3_600, 12 * 3_600, 86_400, 2 * 86_400, 3 * 86_400, 7 * 86_400, 14 * 86_400, 30 * 86_400, 90 * 86_400]
    return usual.contains(current) ? usual : (usual + [current]).sorted()
  }

  private static func seeds(including current: Int) -> [Int] {
    let usual = [1, 2, 5, 10, 20, 50, 100, 250, 500, 1_000]
    return usual.contains(current) ? usual : (usual + [current]).sorted()
  }
}

/// A size in megabytes or gigabytes, or none.
private struct SizeLimitField: View {
  let title: LocalizedStringKey
  @Binding var bytes: Int64?
  @State private var amount: Double?
  @State private var unit: Int64 = 1_000_000_000
  @State private var hasLoaded = false

  var body: some View {
    HStack(spacing: 8) {
      Text(title)
      Spacer(minLength: 8)
      TextField(title, value: $amount, format: .number.precision(.fractionLength(0...2)), prompt: Text("Any"))
        .keyboardType(.decimalPad)
        .multilineTextAlignment(.trailing)
        .monospacedDigit()
        .frame(maxWidth: 120)
      Picker(title, selection: $unit.felt) {
        Text(Self.unitName(.useMB)).tag(Int64(1_000_000))
        Text(Self.unitName(.useGB)).tag(Int64(1_000_000_000))
      }
      .labelsHidden()
      .fixedSize()
    }
    .onAppear {
      guard !hasLoaded else { return }
      if let bytes {
        unit = bytes >= 1_000_000_000 ? 1_000_000_000 : 1_000_000
        amount = Double(bytes) / Double(unit)
      }
      hasLoaded = true
    }
    .onChange(of: amount) { write() }
    .onChange(of: unit) { write() }
  }

  private func write() {
    guard hasLoaded else { return }
    let new = amount.flatMap { $0.isFinite && $0 > 0 ? Int64(min(($0 * Double(unit)).rounded(), 1e15)) : nil }
    if new != bytes { bytes = new }
  }

  /// "MB" or "GB" in the words of the device's language, as sizes are written everywhere else.
  private static func unitName(_ unit: ByteCountFormatter.Units) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = unit
    formatter.countStyle = .file
    formatter.includesCount = false
    return formatter.string(fromByteCount: unit == .useGB ? 2_000_000_000 : 2_000_000)
  }
}

/// How a rule follows a series: its name, the first episode, the quality it waits for, and corrections and whole seasons.
private struct FeedSeriesFields: View {
  @Binding var series: SeriesOptions
  @State private var start = ""
  @State private var hasLoaded = false

  var body: some View {
    TextField("Series Name", text: $series.title, prompt: Text("Any series the conditions let through"))
      .autocorrectionDisabled()
    VStack(alignment: .leading, spacing: 4) {
      LabeledContent("Start From") {
        TextField("Start From", text: $start, prompt: Text("The first one"))
          .multilineTextAlignment(.trailing)
          .textInputAutocapitalization(.characters)
          .autocorrectionDisabled()
      }
      startNote
    }
    .onAppear {
      guard !hasLoaded else { return }
      start = series.start?.title ?? ""
      hasLoaded = true
    }
    .onChange(of: start) { _, text in
      guard hasLoaded else { return }
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty {
        series.start = nil
      } else if let parsed = SeriesStart(trimmed) {
        series.start = parsed
      }
    }
    Picker("Resolution", selection: quality(\.resolution).felt) {
      Text("Any").tag(Int?.none)
      ForEach([2160, 1440, 1080, 720, 576, 480], id: \.self) { Text(verbatim: "\($0)p").tag(Optional($0)) }
    }
    Picker("Source", selection: quality(\.source).felt) {
      Text("Any").tag(ReleaseSource?.none)
      ForEach(ReleaseSource.allCases, id: \.self) { Text(verbatim: $0.title).tag(Optional($0)) }
    }
    Picker("Codec", selection: quality(\.codec).felt) {
      Text("Any").tag(ReleaseCodec?.none)
      ForEach(ReleaseCodec.allCases, id: \.self) { Text(verbatim: $0.title).tag(Optional($0)) }
    }
    if !(series.quality?.isEmpty ?? true) {
      Picker("Wait for It", selection: $series.wait.felt) {
        ForEach(Self.waits(including: series.wait), id: \.self) { seconds in
          Text(seconds == 0 ? String(localized: "Don’t Wait") : FeedRuleWords.duration(seconds)).tag(seconds)
        }
      }
    }
    Toggle("Leave Out Cinema Copies", isOn: quality(\.avoidsPoorCopies))
    Toggle("Take a PROPER or REPACK of an episode it has", isOn: $series.takesCorrections)
    Toggle("Take whole seasons", isOn: $series.takesSeasonPacks)
  }

  @ViewBuilder private var startNote: some View {
    let trimmed = start.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
      if let parsed = SeriesStart(trimmed) {
        Text("Starts with \(parsed.title)").font(.footnote).foregroundStyle(.secondary)
      } else {
        NoticeLabel(text: String(localized: "Swirl doesn’t recognize this episode. Write it like S03E01, 3x01 or 2024-03-01."))
      }
    }
  }

  /// A part of the preferred quality. None at all, with cinema copies left out, is the same as no preference.
  private func quality<Value>(_ path: WritableKeyPath<QualityPreference, Value>) -> Binding<Value> {
    Binding {
      (series.quality ?? QualityPreference())[keyPath: path]
    } set: { value in
      var quality = series.quality ?? QualityPreference()
      quality[keyPath: path] = value
      series.quality = quality.isEmpty && quality.avoidsPoorCopies ? nil : quality
    }
  }

  private static func waits(including current: TimeInterval) -> [TimeInterval] {
    let usual: [TimeInterval] = [0, 3_600, 2 * 3_600, 6 * 3_600, 12 * 3_600, 86_400, 2 * 86_400, 3 * 86_400, 7 * 86_400]
    return usual.contains(current) ? usual : (usual + [current]).sorted()
  }
}

/// Where what a rule takes goes: the category's place or the usual one, a folder on this device, or a folder in the cloud.
private struct FeedPlaceRow: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(TorrentStore.self) private var store
  @Binding var place: FeedPlace?
  @State private var isPicking = false
  @State private var browsing: CloudAccount?

  var body: some View {
    // A shown server's rule takes a folder there, typed, because this device can't browse it (ServerFolders.swift).
    let serverFolders = store.serverFolders
    VStack(alignment: .leading, spacing: 8) {
      Menu {
        Section(serverFolders.map { String(localized: "On “\($0.name)”") } ?? String(localized: "On this \(UIDevice.current.model)")) {
          Button("Category’s or Usual Place", systemImage: place == nil ? "checkmark" : "tray") { place = nil }
          Button(serverFolders == nil ? "Choose Folder…" : "Type a Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
        }
        if !cloud.places.isEmpty {
          Section("In the Cloud") {
            ForEach(cloud.places) { account in
              Button { browsing = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
            }
          }
        }
      } label: {
        MenuRowLabel(title: "Save To", value: name)
      }
      if case .cloud(let account, _)? = place, cloud.account(account) == nil {
        NoticeLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
      }
    }
    .fileImporter(isPresented: Binding(get: { isPicking && serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      place = .folder(url.path)
    }
    .serverFolderPrompt(isPresented: Binding(get: { isPicking && serverFolders != nil }, set: { isPicking = $0 }), folders: serverFolders, start: folder) {
      place = .folder($0)
    }
    .sheet(item: $browsing) { account in
      CloudFolderPicker(account: account, start: start(in: account)) { place = .cloud(account: account.id, path: $0) }
    }
  }

  private var folder: String? {
    if case .folder(let path)? = place { return path }
    return nil
  }

  private var name: String {
    switch place {
    case .folder(let path)?: FilesApp.name(of: URL(filePath: path, directoryHint: .isDirectory))
    case .cloud(let account, let path)?: cloud.title(of: CloudLocation(account: account, path: path))
    case nil: String(localized: "Category’s or Usual Place")
    }
  }

  private func start(in account: CloudAccount) -> String {
    if case .cloud(let id, let path)? = place, id == account.id { return path }
    return ""
  }
}

/// Which feeds a rule reads: all of them, also those added later, or some.
private struct FeedChoicePage: View {
  @Environment(FeedStore.self) private var feeds
  @Binding var chosen: [UUID]
  @State private var search = ""

  var body: some View {
    let shown = feeds.feeds.filter { search.isEmpty || $0.title.localizedStandardContains(search) || $0.url.absoluteString.localizedStandardContains(search) }
    SettingsForm {
      Section {
        Toggle(
          "All Feeds",
          isOn: Binding(get: { chosen.isEmpty }, set: { isOn in Motion.run { chosen = isOn ? [] : feeds.feeds.prefix(1).map(\.id) } })
        )
        .disabled(feeds.feeds.isEmpty)
      } footer: {
        Text("It reads every feed, also those you add later.")
      }
      if !chosen.isEmpty {
        Section {
          ForEach(shown) { feed in
            let isOn = chosen.contains(feed.id)
            Button { toggle(feed.id) } label: {
              HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                  Text(feed.title).foregroundStyle(Color.primary)
                  Text(verbatim: feed.url.host ?? feed.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(.tint).opacity(isOn ? 1 : 0).accessibilityHidden(true)
              }
              .contentShape(.rect)
            }
            .accessibilityAddTraits(isOn ? .isSelected : [])
          }
        } footer: {
          Text("Chosen: \(chosen.count). At least one stays chosen; for every feed, turn on All Feeds.")
        }
      }
    }
    .searchable(text: $search, prompt: Text("Search Feeds"))
    .navigationTitle("Feeds")
  }

  private func toggle(_ id: UUID) {
    if let index = chosen.firstIndex(of: id) {
      // None would mean every feed.
      guard chosen.count > 1 else { return Haptics.play(.failure) }
      Haptics.play(.tick)
      chosen.remove(at: index)
    } else {
      Haptics.play(.tick)
      chosen.append(id)
    }
  }
}
