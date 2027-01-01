import SwiftUI
import TorrentEngine

/// One rule: the category it chooses and the conditions that have to fit, with the transfers there are that it would
/// take. Changes apply at once to what's added from then on; transfers that are there already stay where they are.
struct RuleEditor: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var rule: CategoryRule
  @State private var previews: [CategoryPreview]?

  init(rule: CategoryRule) { _rule = State(initialValue: rule) }

  var body: some View {
    let categories = store.shownCategories
    SettingsForm {
      Section {
        TextField("Name", text: $rule.name, prompt: Text(categories.category(rule.category)?.name ?? ""))
        Toggle("Use this rule", isOn: $rule.isEnabled)
        Picker("Category", selection: $rule.category) {
          ForEach(categories.categories) { CategoryName(category: $0).tag($0.id) }
        }
      }
      conditions
      preview
      Section {
        Button("Remove Rule", role: .destructive) {
          categories.removeRule(rule.id)
          dismiss()
        }
      }
    }
    .navigationTitle(rule.name.isEmpty ? String(localized: "Rule") : rule.name)
    .navigationBarTitleDisplayMode(.inline)
    .onChange(of: rule) { _, new in
      // Not one that was removed meanwhile.
      if categories.rules.contains(where: { $0.id == new.id }) { categories.save(new) }
    }
    .task(id: rule) { await refresh() }
  }

  private var conditions: some View {
    Section {
      if rule.conditions.count > 1 {
        Picker("Fits When", selection: $rule.needsAll) {
          Text("All conditions fit").tag(true)
          Text("One condition fits").tag(false)
        }
      }
      ForEach(Array(rule.conditions.indices), id: \.self) { index in
        ConditionEditor(condition: condition(at: index), feeds: feeds.feeds, folders: app.watched.folders)
      }
      .onDelete { rule.conditions.remove(atOffsets: $0) }
      Menu {
        ForEach(ConditionKind.allCases) { kind in
          Button(kind.title, systemImage: kind.symbol) {
            Haptics.play(.tick)
            rule.conditions.append(kind.start)
          }
        }
      } label: {
        Label("Add Condition", systemImage: "plus")
      }
      .disabled(rule.conditions.count >= CategoryRule.maximumConditions)
    } header: {
      Text("Conditions")
    } footer: {
      Text("Capital letters and accents don’t count. In a pattern, * stands for any text and ? for one character. Swipe a condition to remove it.")
    }
  }

  /// A condition that may have been removed a moment ago, while its row still shows.
  private func condition(at index: Int) -> Binding<CategoryCondition> {
    Binding {
      rule.conditions.indices.contains(index) ? rule.conditions[index] : .tracker("")
    } set: { new in
      if rule.conditions.indices.contains(index) { rule.conditions[index] = new }
    }
  }

  @ViewBuilder private var preview: some View {
    Section {
      if let previews {
        let taken = previews.filter(\.isByTriedRule)
        if !rule.isEnabled {
          Text("It’s turned off, so it takes nothing.").foregroundStyle(.secondary)
        } else if taken.isEmpty {
          Text("None of the transfers there are now.").foregroundStyle(.secondary)
        }
        ForEach(taken.prefix(50)) { item in
          VStack(alignment: .leading, spacing: 2) {
            Text(item.name).lineLimit(2)
            Text(whereItIs(item)).font(.footnote).foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
        if taken.count > 50 { Text("And \(taken.count - 50) more").foregroundStyle(.secondary) }
        let waiting = previews.filter(\.isUndecided).count
        if waiting > 0 {
          Text("Links whose files aren’t known yet: \(waiting). They’re sorted once they are.").font(.footnote).foregroundStyle(.secondary)
        }
      } else {
        ProgressView().frame(maxWidth: .infinity)
      }
    } header: {
      Text("It Would Take")
    } footer: {
      Text("Of the transfers there are now. Rules above it go first, so it only takes what they leave.")
    }
  }

  private func whereItIs(_ item: CategoryPreview) -> String {
    let categories = store.shownCategories
    if item.current == rule.category { return String(localized: "In it already") }
    if let current = categories.category(item.current) { return String(localized: "Now in “\(current.name)”") }
    return String(localized: "Now without a category")
  }

  private func refresh() async {
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    var draft = store.shownCategories.all
    if let index = draft.rules.firstIndex(where: { $0.id == rule.id }) { draft.rules[index] = rule } else { draft.rules.append(rule) }
    let found = await store.shownCategories.preview(draft, trying: rule.id)
    guard !Task.isCancelled else { return }
    previews = found
  }
}

/// What one condition asks, with the fields for its kind.
private struct ConditionEditor: View {
  @Binding var condition: CategoryCondition
  let feeds: [Feed]
  let folders: [WatchedFolder]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Picker(selection: kind) {
        ForEach(ConditionKind.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
      } label: {
        Text("Condition")
      }
      fields
    }
    .padding(.vertical, 4)
  }

  private var kind: Binding<ConditionKind> {
    Binding { ConditionKind(condition) } set: { new in if new != ConditionKind(condition) { condition = new.start } }
  }

  @ViewBuilder private var fields: some View {
    switch condition {
    case .tracker(let host):
      TextField(
        "Tracker", text: Binding { host } set: { condition = .tracker(String($0.prefix(253))) }, prompt: Text(verbatim: "tracker.example.org")
      )
      .keyboardType(.URL)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
    case .name(let match):
      Picker("Name", selection: Binding { match.kind } set: { condition = .name(TextMatch($0, match.text)) }) {
        ForEach(TextMatch.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      TextField(
        "Text", text: Binding { match.text } set: { condition = .name(TextMatch(match.kind, String($0.prefix(1_024)))) },
        prompt: Text(verbatim: match.kind == .wildcard ? "*.1080p.*" : match.kind == .containsAnyWord ? "x264, x265" : "1080p")
      )
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
    case .size(let least, let most):
      SizeField(title: "At least", bytes: Binding { least } set: { condition = .size(atLeast: $0, atMost: most) })
      SizeField(title: "At most", bytes: Binding { most } set: { condition = .size(atLeast: least, atMost: $0) })
    case .kind(let files):
      Picker("Mostly", selection: Binding { files } set: { condition = .kind($0) }) {
        ForEach(FileKind.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
      }
    case .feed(let id):
      Picker("Feed", selection: Binding { id } set: { condition = .feed($0) }) {
        Text("Choose…").tag("")
        ForEach(feeds) { Text($0.title).tag($0.id.uuidString) }
      }
      if feeds.isEmpty { Text("There are no feeds yet.").font(.footnote).foregroundStyle(.secondary) }
    case .watchedFolder(let id):
      Picker("Watched Folder", selection: Binding { id } set: { condition = .watchedFolder($0) }) {
        Text("Choose…").tag("")
        ForEach(folders) { Text($0.name).tag($0.id) }
      }
      if folders.isEmpty { Text("There are no watched folders yet.").font(.footnote).foregroundStyle(.secondary) }
    case .isPrivate(let isPrivate):
      Picker("Private or Public", selection: Binding { isPrivate } set: { condition = .isPrivate($0) }) {
        Text("Private").tag(true)
        Text("Public").tag(false)
      }
      .pickerStyle(.segmented)
    }
  }
}

/// A size in gigabytes, or none.
private struct SizeField: View {
  let title: LocalizedStringKey
  @Binding var bytes: Int64?

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 4) {
        TextField(title, value: gigabytes, format: .number.precision(.fractionLength(0...2)), prompt: Text("Any"))
          .keyboardType(.decimalPad)
          .multilineTextAlignment(.trailing)
          .frame(maxWidth: 120)
        Text(verbatim: Self.unit).foregroundStyle(.secondary)
      }
    }
  }

  /// Up to a petabyte, which no torrent comes near, so that nothing a person types can overflow.
  private var gigabytes: Binding<Double?> {
    Binding { bytes.map { Double($0) / 1_000_000_000 } } set: { value in
      bytes = value.flatMap { $0.isFinite ? Int64((min(max($0, 0), 1_000_000) * 1_000_000_000).rounded()) : nil }
    }
  }

  /// "GB" in the person's language.
  private static let unit: String = {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = .useGB
    formatter.countStyle = .file
    formatter.includesCount = false
    return formatter.string(fromByteCount: 1_000_000_000)
  }()
}
