import CloudStorage
import SwiftUI
import TorrentEngine

/// One feed rule in a sheet: what it reads, what it asks of a title, the series it follows, what happens with what it takes,
/// and, while it's edited, what it would do with every item its feeds have now, and why.
struct FeedRuleEditor: View {
  /// What the sheet edits, and whether it's new and only saved with Done.
  struct Editing: Identifiable {
    var rule: FeedRule
    var isNew: Bool
    var id: UUID { rule.id }
  }

  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dismiss) private var dismiss
  @State private var rule: FeedRule
  @State private var drafts: [FeedConditionDraft]
  @State private var readsAll: Bool
  @State private var followsSeries: Bool
  @State private var series: SeriesDraft
  @State private var hasPlace: Bool
  @State private var place: SaveLocation
  @State private var limitsDownload: Bool
  @State private var limitsUpload: Bool
  @State private var downloadKB: Int
  @State private var uploadKB: Int
  @State private var entries: [FeedPreviewEntry] = []
  @State private var isLoading = true
  @State private var showsAll = false
  @State private var problem: String?
  @State private var isRemoving = false
  @State private var isResetting = false
  private let isNew: Bool

  /// The most items the preview lists. Feeds keep up to 300 each.
  private static let shownEntries = 150

  init(editing: Editing, downloads: URL) {
    let rule = editing.rule
    _rule = State(initialValue: rule)
    _drafts = State(initialValue: rule.conditions.map(FeedConditionDraft.init))
    _readsAll = State(initialValue: rule.feeds.isEmpty)
    _followsSeries = State(initialValue: rule.series != nil)
    _series = State(initialValue: SeriesDraft(rule.series))
    let location: SaveLocation? =
      switch rule.action.place {
      case .folder(let path)?: .folder(URL(filePath: path, directoryHint: .isDirectory))
      case .cloud(let account, let path)?: .cloud(CloudLocation(account: account, path: path))
      case nil: nil
      }
    _hasPlace = State(initialValue: location != nil)
    _place = State(initialValue: location ?? .folder(downloads))
    _limitsDownload = State(initialValue: rule.action.downloadLimit != nil)
    _limitsUpload = State(initialValue: rule.action.uploadLimit != nil)
    _downloadKB = State(initialValue: max((rule.action.downloadLimit ?? 1_024_000) / 1024, 1))
    _uploadKB = State(initialValue: max((rule.action.uploadLimit ?? 102_400) / 1024, 1))
    isNew = editing.isNew
  }

  /// The rule as it would be saved: conditions that aren't filled in yet are left out.
  private var current: FeedRule {
    var result = rule
    result.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    result.conditions = drafts.compactMap(\.condition)
    result.feeds = readsAll ? [] : rule.feeds
    result.series = followsSeries ? series.options : nil
    switch place {
    case .folder(let url): result.action.place = hasPlace ? .folder(url.path) : nil
    case .cloud(let location): result.action.place = hasPlace ? .cloud(account: location.account, path: location.path) : nil
    }
    result.action.downloadLimit = limitsDownload ? max(downloadKB, 1) * 1024 : nil
    result.action.uploadLimit = limitsUpload ? max(uploadKB, 1) * 1024 : nil
    return result
  }

  /// Why it can't be saved as it is.
  private var blocker: String? {
    if !readsAll, rule.feeds.isEmpty { return String(localized: "Choose at least one feed.") }
    if let problem = drafts.lazy.compactMap(\.problem).first { return problem }
    if followsSeries, series.startProblem { return String(localized: "Swirl doesn’t recognize this episode. Write it like S03E01, 3x01 or 2024-03-01.") }
    return nil
  }

  private var downloadCount: Int { entries.filter { $0.decision == .download }.count }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        // A server's rule that this Mac may only look at shows as it is, with what it would take.
        Group {
          generalSection
          conditionsSection
          seriesSection
          actionSection
        }
        .disabled(!feeds.canChange)
        previewSection
      }
      .formStyle(.grouped)
      Divider()
      HStack(spacing: 10) {
        if !isNew, feeds.canChange {
          Button("Remove Rule…", role: .destructive) { isRemoving = true }
        }
        if let text = problem ?? blocker {
          ProblemLabel(text: text, isWarning: problem == nil)
            .font(.callout)
            .lineLimit(2)
        }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        if current.isEnabled, downloadCount > 0, feeds.canChange {
          Button("Save and Download") { save(applyingNow: true) }
            .disabled(blocker != nil)
            .help("Saves the rule and downloads what it fits among the items there are now")
        }
        Button("Done") { save(applyingNow: false) }
          .keyboardShortcut(.defaultAction)
          .disabled(blocker != nil || !feeds.canChange)
      }
      .padding()
    }
    .frame(minWidth: 620, idealWidth: 680, minHeight: 560, idealHeight: 760)
    .confirmationDialog("Remove This Rule?", isPresented: $isRemoving) {
      Button("Remove Rule", role: .destructive) {
        feeds.removeRule(rule.id)
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("What it downloaded stays. Its history stays too, under its name.")
    }
    .confirmationDialog("Reset the Episodes of This Rule?", isPresented: $isResetting) {
      Button("Reset Episodes", role: .destructive) { feeds.rules.resetEpisodes(rule.id) }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The rule forgets which episodes it took and what waits for a better quality, and takes episodes again as they come.")
    }
    .task(id: PreviewKey(rule: current, items: feeds.items.values.reduce(0) { $0 + $1.count }, blocked: blocker != nil)) { await refreshPreview() }
  }

  // MARK: Sections

  private var generalSection: some View {
    Section {
      TextField("Name", text: $rule.name, prompt: Text(current.suggestedName))
      Toggle("Use this rule", isOn: $rule.isEnabled)
      Picker("Feeds", selection: $readsAll) {
        Text("All Feeds").tag(true)
        Text("Only Those Chosen").tag(false)
      }
      if !readsAll {
        ForEach(feeds.feeds) { feed in
          Toggle(isOn: chosen(feed.id)) { Text(verbatim: feed.title).lineLimit(1) }
            .toggleStyle(.checkbox)
        }
        let removed = rule.feeds.filter { id in !feeds.feeds.contains { $0.id == id } }
        if !removed.isEmpty {
          Text("Feeds it read that were removed: \(removed.count)")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    } footer: {
      if readsAll {
        Text("It reads every feed, also those you add later.").foregroundStyle(.secondary)
      }
    }
  }

  private var conditionsSection: some View {
    Section {
      ForEach($drafts) { $draft in
        FeedConditionRow(draft: $draft) { drafts.removeAll { $0.id == draft.id } }
      }
      Menu("Add Condition", systemImage: "plus") {
        ForEach(FeedConditionDraft.Kind.allCases, id: \.self) { kind in
          Button(kind.title) { drafts.append(FeedConditionDraft(kind: kind)) }
        }
      }
      .fixedSize()
      .disabled(drafts.count >= FeedRule.maximumConditions)
    } header: {
      Text("Conditions")
    } footer: {
      VStack(alignment: .leading, spacing: 4) {
        if drafts.isEmpty {
          Text(followsSeries ? "Without conditions, it follows every series its feeds have." : "Without conditions, it downloads every new item of its feeds.")
        } else {
          Text("All of them have to fit. Conditions that aren’t filled in are left out.")
        }
        Text("Words are found whatever their capitals and accents, also between dots or underscores. Separate them with spaces or commas, and keep a phrase together with quotes.")
        if drafts.contains(where: { $0.kind == .matches || $0.kind == .doesNotMatch }) {
          Text("Patterns are regular expressions, without capitals counting. One that takes too long is stopped, and the rule says so.")
        }
      }
      .foregroundStyle(.secondary)
    }
  }

  private var seriesSection: some View {
    Section {
      Toggle("Follow a series", isOn: $followsSeries)
      if followsSeries {
        TextField("Series", text: $series.title, prompt: Text("Any series the conditions let through"))
        TextField("From episode", text: $series.startText, prompt: Text(verbatim: "S03E01"))
        Picker("Resolution", selection: $series.resolution) {
          Text("Any").tag(Int?.none)
          ForEach([2160, 1440, 1080, 720, 576, 480], id: \.self) { Text(verbatim: "\($0)p").tag(Int?.some($0)) }
        }
        Picker("Source", selection: $series.source) {
          Text("Any").tag(ReleaseSource?.none)
          ForEach(ReleaseSource.allCases.filter { !$0.isPoor }, id: \.self) { Text(verbatim: $0.title).tag(ReleaseSource?.some($0)) }
        }
        Picker("Codec", selection: $series.codec) {
          Text("Any").tag(ReleaseCodec?.none)
          ForEach(ReleaseCodec.allCases, id: \.self) { Text(verbatim: $0.title).tag(ReleaseCodec?.some($0)) }
        }
        if series.hasQuality {
          Picker("Waits for it", selection: $series.wait) {
            Text("Not at All").tag(TimeInterval(0))
            ForEach(SeriesDraft.waits(including: series.wait), id: \.self) { Text(FeedRuleWords.duration($0)).tag($0) }
          }
        }
        Toggle("Never take copies filmed in a cinema or meant for critics", isOn: $series.avoidsPoorCopies)
        Toggle("Take a PROPER or REPACK of an episode it has", isOn: $series.takesCorrections)
        Toggle("Take whole seasons", isOn: $series.takesSeasonPacks)
        if !isNew {
          LabeledContent {
            Button("Reset Episodes…") { isResetting = true }
          } label: {
            // A server keeps which episodes its rules took to itself, so a copy of its rules can't count them.
            if feeds.server == nil { Text("Episodes it took: \(feeds.rules.ledger.taken[rule.id.uuidString]?.count ?? 0)") }
          }
        }
      }
    } header: {
      Text("Series")
    } footer: {
      if followsSeries {
        VStack(alignment: .leading, spacing: 4) {
          Text("Each episode is downloaded once, also when several feeds or releases have it. Swirl reads seasons and episodes, dates and parts in titles.")
          if series.hasQuality {
            Text(
              series.wait > 0
                ? "After the first release of an episode, it waits this long for one in the quality you chose, and then takes the best that came."
                : "It takes the first release that comes in the quality you chose, and others only once none of that quality comes.")
          }
          Text("A season it begins with: an episode like S03E01, or a date like 2024-03-01. Without one, it takes every episode.")
        }
        .foregroundStyle(.secondary)
      }
    }
  }

  private var actionSection: some View {
    Section {
      Picker("Category", selection: $rule.action.category) {
        Text("Chosen by the rules").tag(String?.none)
        ForEach(store.shownCategories.categories) { category in
          Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }.tag(String?.some(category.id))
        }
        if let id = rule.action.category, store.shownCategories.category(id) == nil {
          Text("A category that was removed").tag(String?.some(id))
        }
      }
      Toggle("Its own place", isOn: $hasPlace)
      if hasPlace { DestinationPicker(location: $place) }
      Toggle("Add paused", isOn: $rule.action.startsPaused)
      Picker("Priority", selection: Binding(get: { rule.action.priority ?? .normal }, set: { rule.action.priority = $0 == .normal ? nil : $0 })) {
        ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
      }
      Toggle("Limit download speed", isOn: $limitsDownload)
      if limitsDownload { SpeedField(title: "Download", value: $downloadKB) }
      Toggle("Limit upload speed", isOn: $limitsUpload)
      if limitsUpload { SpeedField(title: "Upload", value: $uploadKB) }
      ListField(title: "Labels", prompt: Text("Films, Linux"), values: $rule.action.labels)
    } header: {
      Text("What Happens")
    } footer: {
      Text("Without a category of its own, the categories’ rules choose one, and they can ask which feed an item came from. Without a place of its own, it goes where its category or the Downloads settings say.")
        .foregroundStyle(.secondary)
    }
  }

  private var previewSection: some View {
    let fitting = entries.filter { $0.decision != .noMatch }
    let shown = showsAll ? entries : fitting
    return Section {
      if blocker != nil {
        Text("The preview starts once the rule can be saved.").foregroundStyle(.secondary)
      } else if isLoading {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Looking at the feeds’ items…").foregroundStyle(.secondary)
        }
      } else if entries.isEmpty {
        Text(feeds.feeds.isEmpty ? "There are no feeds yet." : "Its feeds have no items yet.").foregroundStyle(.secondary)
      } else {
        Text("It would download \(downloadCount) of these \(entries.count) items now.")
        let waits = entries.filter { $0.decision == .wait }.count
        if waits > 0 { Text("Waiting for a better quality: \(waits)").foregroundStyle(.secondary) }
        Picker("Show", selection: $showsAll) {
          Text("Those It Fits").tag(false)
          Text("All Items").tag(true)
        }
        .pickerStyle(.segmented)
        if shown.isEmpty {
          Text("It fits none of them.").foregroundStyle(.secondary)
        }
        ForEach(shown.prefix(Self.shownEntries)) { entry in
          FeedPreviewRow(entry: entry, otherRule: entry.otherRule.flatMap { feeds.rules.rule($0)?.name })
        }
        if shown.count > Self.shownEntries {
          Text("And \(shown.count - Self.shownEntries) more.").font(.caption).foregroundStyle(.secondary)
        }
      }
    } header: {
      Text("Of the Feeds’ Items")
    } footer: {
      Text("Rules download what’s new from now on. Earlier rules in the list come first, and the preview says when one of them takes an item. “Save and Download” also downloads what it fits now.")
        .foregroundStyle(.secondary)
    }
  }

  // MARK: Doing

  private func chosen(_ id: UUID) -> Binding<Bool> {
    Binding {
      rule.feeds.contains(id)
    } set: { isOn in
      if isOn {
        if !rule.feeds.contains(id) { rule.feeds.append(id) }
      } else {
        rule.feeds.removeAll { $0 == id }
      }
    }
  }

  private func save(applyingNow: Bool) {
    do {
      try feeds.saveRule(current, applyingNow: applyingNow)
      dismiss()
    } catch {
      problem = error.localizedDescription
    }
  }

  /// What the rule as it's typed would do, a moment after the last change.
  private func refreshPreview() async {
    problem = nil
    guard blocker == nil else { return }
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    let result = await feeds.preview(current)
    guard !Task.isCancelled else { return }
    entries = result
    isLoading = false
  }

  private struct PreviewKey: Hashable {
    var rule: FeedRule
    var items: Int
    var blocked: Bool
  }
}

/// One item of the preview: what the rule would do with it, and every reason.
private struct FeedPreviewRow: View {
  let entry: FeedPreviewEntry
  let otherRule: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Label(Self.title(entry.decision), systemImage: Self.symbol(entry.decision))
          .font(.caption.weight(.semibold))
          .foregroundStyle(Self.tint(entry.decision))
          .frame(minWidth: 110, alignment: .leading)
        Text(verbatim: entry.title)
          .lineLimit(2)
          .textSelection(.enabled)
      }
      Text(verbatim: details)
        .font(.caption)
        .foregroundStyle(.secondary)
      ForEach(Array(entry.reasons.enumerated()), id: \.offset) { _, reason in
        Label {
          Text(verbatim: reason.text)
        } icon: {
          Image(systemName: reason.fits ? "checkmark" : "xmark")
            .foregroundStyle(reason.fits ? Color.green : Color.secondary)
            .accessibilityLabel(reason.fits ? Text("Fits") : Text("Doesn’t fit"))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      if let until = entry.waitsUntil {
        Text("Waits until \(until.formatted(date: .abbreviated, time: .shortened)).")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }

  private var details: String {
    var parts = [entry.feedTitle]
    if let date = entry.published { parts.append(date.formatted(.relative(presentation: .named))) }
    if let episode = entry.episode { parts.append(episode) }
    if let quality = entry.quality { parts.append(quality) }
    if let otherRule { parts.append(otherRule) }
    return parts.filter { !$0.isEmpty }.joined(separator: " · ")
  }

  static func title(_ decision: FeedVerdict.Decision) -> String {
    switch decision {
    case .download: String(localized: "Downloads")
    case .wait: String(localized: "Waits")
    case .skip: String(localized: "Skips")
    case .noMatch: String(localized: "Doesn’t fit")
    case .downloaded: String(localized: "Downloaded")
    case .otherRule: String(localized: "Another rule")
    }
  }

  static func symbol(_ decision: FeedVerdict.Decision) -> String {
    switch decision {
    case .download: "arrow.down.circle.fill"
    case .wait: "clock.fill"
    case .skip: "forward.fill"
    case .noMatch: "minus.circle"
    case .downloaded: "checkmark.circle.fill"
    case .otherRule: "arrow.triangle.branch"
    }
  }

  static func tint(_ decision: FeedVerdict.Decision) -> Color {
    switch decision {
    case .download: .green
    case .wait: .orange
    case .skip, .noMatch, .downloaded, .otherRule: .secondary
    }
  }
}

/// A condition while it's edited, with a place for what every kind needs, so that switching kinds keeps what was typed.
struct FeedConditionDraft: Identifiable, Hashable {
  enum Kind: String, CaseIterable {
    case containsAll, containsAny, containsNone, matches, doesNotMatch, size, age, category, seeds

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
  }

  /// Sizes are typed in gigabytes, the way the Finder counts them.
  static let gigabyte = 1_000_000_000.0
  /// The ages to choose from, in seconds.
  static let ages: [TimeInterval] = [3_600, 6 * 3_600, 12 * 3_600, 86_400, 2 * 86_400, 3 * 86_400, 7 * 86_400, 14 * 86_400, 30 * 86_400, 90 * 86_400, 365 * 86_400]

  var id = UUID()
  var kind: Kind
  var text = ""
  var hasMinimum = true
  var minimum = 1.0
  var hasMaximum = false
  var maximum = 10.0
  var age: TimeInterval = 7 * 86_400
  var seeds = 5

  init(kind: Kind) { self.kind = kind }

  init(_ condition: FeedCondition) {
    switch condition {
    case .containsAll(let text): self.init(kind: .containsAll, text: text)
    case .containsAny(let text): self.init(kind: .containsAny, text: text)
    case .containsNone(let text): self.init(kind: .containsNone, text: text)
    case .matches(let text): self.init(kind: .matches, text: text)
    case .doesNotMatch(let text): self.init(kind: .doesNotMatch, text: text)
    case .category(let text): self.init(kind: .category, text: text)
    case .size(let least, let most):
      self.init(kind: .size)
      hasMinimum = least != nil
      minimum = least.map { Double($0) / Self.gigabyte } ?? 1
      hasMaximum = most != nil
      maximum = most.map { Double($0) / Self.gigabyte } ?? 10
    case .age(let most):
      self.init(kind: .age)
      age = most
    case .seeds(let least):
      self.init(kind: .seeds)
      seeds = least
    }
  }

  private init(kind: Kind, text: String) {
    self.kind = kind
    self.text = text
  }

  /// Nil while it isn't filled in.
  var condition: FeedCondition? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    switch kind {
    case .containsAll: return trimmed.isEmpty ? nil : .containsAll(trimmed)
    case .containsAny: return trimmed.isEmpty ? nil : .containsAny(trimmed)
    case .containsNone: return trimmed.isEmpty ? nil : .containsNone(trimmed)
    case .matches: return trimmed.isEmpty ? nil : .matches(trimmed)
    case .doesNotMatch: return trimmed.isEmpty ? nil : .doesNotMatch(trimmed)
    case .category: return trimmed.isEmpty ? nil : .category(trimmed)
    case .size:
      guard hasMinimum || hasMaximum else { return nil }
      func bytes(_ value: Double) -> Int64 { Int64(min(max(value, 0), 1_000_000) * Self.gigabyte) }
      return .size(atLeast: hasMinimum ? bytes(minimum) : nil, atMost: hasMaximum ? bytes(maximum) : nil)
    case .age: return .age(atMost: age)
    case .seeds: return .seeds(atLeast: seeds)
    }
  }

  /// Why its pattern can't be used, for the two kinds that have one.
  var problem: String? {
    guard kind == .matches || kind == .doesNotMatch, let condition else { return nil }
    return FeedRule(name: "", conditions: [condition]).problems.first
  }
}

private struct FeedConditionRow: View {
  @Binding var draft: FeedConditionDraft
  let remove: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Picker("Condition", selection: $draft.kind) {
          ForEach(FeedConditionDraft.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .fixedSize()
        value
        Spacer(minLength: 0)
        Button("Remove Condition", systemImage: "minus.circle", action: remove)
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .help("Remove Condition")
      }
      if let problem = draft.problem {
        ProblemLabel(text: problem).font(.caption)
      }
    }
  }

  @ViewBuilder private var value: some View {
    switch draft.kind {
    case .containsAll, .containsAny, .containsNone:
      TextField(draft.kind.title, text: $draft.text, prompt: Text(verbatim: prompt)).labelsHidden()
    case .matches, .doesNotMatch:
      TextField(draft.kind.title, text: $draft.text, prompt: Text(verbatim: #"S\d{2}E\d{2}"#))
        .labelsHidden()
        .font(.body.monospaced())
        .autocorrectionDisabled()
    case .category:
      TextField(draft.kind.title, text: $draft.text, prompt: Text("TV, Films")).labelsHidden()
    case .size:
      VStack(alignment: .leading, spacing: 6) {
        GigabyteBound(title: "At least", isOn: $draft.hasMinimum, value: $draft.minimum)
        GigabyteBound(title: "At most", isOn: $draft.hasMaximum, value: $draft.maximum)
      }
    case .age:
      Picker("Not older than", selection: $draft.age) {
        ForEach(Self.ages(including: draft.age), id: \.self) { Text("Not older than \(FeedRuleWords.duration($0))").tag($0) }
      }
      .labelsHidden()
      .fixedSize()
    case .seeds:
      Stepper(value: Binding(get: { draft.seeds }, set: { draft.seeds = min(max($0, 0), 1_000_000) }), in: 0...1_000_000) {
        Text("At least \(draft.seeds)").monospacedDigit()
      }
      .fixedSize()
    }
  }

  /// Examples, which aren't translated.
  private var prompt: String {
    switch draft.kind {
    case .containsAny: "2160p, 4K"
    case .containsNone: "cam, sample"
    default: "ubuntu lts"
    }
  }

  private static func ages(including value: TimeInterval) -> [TimeInterval] {
    FeedConditionDraft.ages.contains(value) ? FeedConditionDraft.ages : (FeedConditionDraft.ages + [value]).sorted()
  }
}

private struct GigabyteBound: View {
  let title: LocalizedStringKey
  @Binding var isOn: Bool
  @Binding var value: Double

  var body: some View {
    HStack(spacing: 4) {
      Toggle(title, isOn: $isOn).toggleStyle(.checkbox)
      TextField(title, value: Binding(get: { value }, set: { value = min(max($0, 0), 1_000_000) }), format: .number.precision(.fractionLength(0...2)))
        .labelsHidden()
        .multilineTextAlignment(.trailing)
        .frame(width: 70)
        .disabled(!isOn)
      Text("GB").foregroundStyle(.secondary)
    }
  }
}

/// A series rule's options while they're edited, with the first episode as it's typed.
struct SeriesDraft: Hashable {
  var title = ""
  var startText = ""
  var resolution: Int?
  var source: ReleaseSource?
  var codec: ReleaseCodec?
  var avoidsPoorCopies = true
  var wait: TimeInterval = 0
  var takesCorrections = true
  var takesSeasonPacks = false

  /// How long it may wait for the preferred quality, up to the week the engine allows.
  static let waitChoices: [TimeInterval] = [3_600, 2 * 3_600, 6 * 3_600, 12 * 3_600, 86_400, 2 * 86_400, 3 * 86_400, 7 * 86_400]

  static func waits(including value: TimeInterval) -> [TimeInterval] {
    value <= 0 || waitChoices.contains(value) ? waitChoices : (waitChoices + [value]).sorted()
  }

  init(_ options: SeriesOptions?) {
    guard let options else { return }
    title = options.title
    startText = options.start?.title ?? ""
    resolution = options.quality?.resolution
    source = options.quality?.source
    codec = options.quality?.codec
    avoidsPoorCopies = options.quality?.avoidsPoorCopies ?? true
    wait = options.wait
    takesCorrections = options.takesCorrections
    takesSeasonPacks = options.takesSeasonPacks
  }

  var hasQuality: Bool { resolution != nil || source != nil || codec != nil }

  private var trimmedStart: String { startText.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// A first episode was typed that Swirl can't read.
  var startProblem: Bool { !trimmedStart.isEmpty && SeriesStart(trimmedStart) == nil }

  var options: SeriesOptions {
    // Without a quality, copies from a cinema are left out anyway; only turning that off needs a preference.
    let quality: QualityPreference? =
      hasQuality || !avoidsPoorCopies ? QualityPreference(resolution: resolution, source: source, codec: codec, avoidsPoorCopies: avoidsPoorCopies) : nil
    return SeriesOptions(
      title: title.trimmingCharacters(in: .whitespacesAndNewlines), start: trimmedStart.isEmpty ? nil : SeriesStart(trimmedStart), quality: quality,
      wait: hasQuality ? wait : 0, takesCorrections: takesCorrections, takesSeasonPacks: takesSeasonPacks)
  }
}
