import SwiftUI
import TorrentEngine

/// One rule that chooses a category for what's added, in a sheet, with what it would choose for the transfers there are
///. Rules are tried from the top, and the first one that fits chooses.
struct CategoryRuleEditor: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dismiss) private var dismiss
  @Environment(\.undoManager) private var undoManager
  @State private var rule: CategoryRule
  @State private var drafts: [ConditionDraft]
  private let isNew: Bool
  /// The transfers this rule would choose a category for, of those there are now.
  @State private var taken: [CategoryPreview] = []
  @State private var undecided = 0
  @State private var isLoading = true
  @State private var isRemoving = false

  init(rule: CategoryRule, isNew: Bool) {
    _rule = State(initialValue: rule)
    _drafts = State(initialValue: rule.conditions.map(ConditionDraft.init))
    self.isNew = isNew
  }

  /// The rule as it would be saved: conditions that aren't filled in yet are left out.
  private var current: CategoryRule {
    var result = rule
    result.name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
    result.conditions = drafts.compactMap(\.condition)
    return result
  }

  private var categoryName: String { store.shownCategories.category(rule.category)?.name ?? String(localized: "Category") }
  private var feedNames: [String: String] { Dictionary(feeds.feeds.map { ($0.id.uuidString, $0.title) }, uniquingKeysWith: { first, _ in first }) }
  private var folderNames: [String: String] {
    Dictionary(settings.watchedFolders.folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          Picker("Category", selection: $rule.category) {
            ForEach(store.shownCategories.categories) { category in
              Label { Text(category.name) } icon: { Image(nsImage: CategoryEditor.swatch(category.colour)) }.tag(category.id)
            }
          }
          TextField("Name", text: $rule.name, prompt: Text(categoryName))
          Toggle("Use this rule", isOn: $rule.isEnabled)
          Picker("It fits when", selection: $rule.needsAll) {
            Text("All conditions fit").tag(true)
            Text("Any condition fits").tag(false)
          }
        }
        Section {
          ForEach($drafts) { $draft in
            ConditionRow(draft: $draft, feeds: feeds.feeds, folders: settings.watchedFolders.folders) {
              drafts.removeAll { $0.id == draft.id }
            }
          }
          Menu("Add Condition", systemImage: "plus") {
            ForEach(ConditionDraft.Kind.allCases, id: \.self) { kind in
              Button(kind.title) { drafts.append(ConditionDraft(kind: kind, feeds: feeds.feeds, folders: settings.watchedFolders.folders)) }
                .disabled(kind == .feed && feeds.feeds.isEmpty || kind == .watchedFolder && settings.watchedFolders.folders.isEmpty)
            }
          }
          .fixedSize()
          .disabled(drafts.count >= CategoryRule.maximumConditions)
        } header: {
          Text("Conditions")
        } footer: {
          Group {
            if drafts.isEmpty {
              Text("A rule without conditions never fits.")
            } else if drafts.contains(where: { $0.condition == nil }) {
              Text("Conditions that aren’t filled in are left out.")
            } else {
              Text("A magnet link is decided once its files are known, if a condition asks about them.")
            }
          }
          .foregroundStyle(.secondary)
        }
        previewSection
      }
      .formStyle(.grouped)
      Divider()
      HStack {
        if !isNew {
          Button("Remove Rule…", role: .destructive) { isRemoving = true }
        }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Done") {
          store.shownCategories.save(current)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(store.shownCategories.category(rule.category) == nil)
      }
      .padding()
    }
    .frame(minWidth: 580, idealWidth: 620, minHeight: 520, idealHeight: 640)
    .confirmationDialog("Remove This Rule?", isPresented: $isRemoving) {
      Button("Remove Rule", role: .destructive) {
        store.shownCategories.removeRule(rule.id)
        dismiss()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Transfers it chose stay in their category.")
    }
    .task(id: current) { await preview() }
  }

  private var previewSection: some View {
    Section {
      if isLoading {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Looking at your transfers…").foregroundStyle(.secondary)
        }
      } else if taken.isEmpty {
        Text(store.torrents.isEmpty ? "There are no transfers yet." : "It wouldn’t choose a category for any of your transfers.")
          .foregroundStyle(.secondary)
      } else {
        Text("It would choose “\(categoryName)” for \(taken.count) of your transfers.")
        ForEach(taken.prefix(30)) { item in
          HStack {
            Text(item.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(item.current == rule.category ? String(localized: "In it already") : item.current.flatMap { store.shownCategories.category($0)?.name } ?? String(localized: "No Category"))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
        if taken.count > 30 { Text("And \(taken.count - 30) more.").font(.caption).foregroundStyle(.secondary) }
        let moving = taken.filter { $0.current != rule.category }.map(\.id)
        if !moving.isEmpty {
          Button("Put Them in “\(categoryName)” Now") {
            let category = rule.category
            CategoryBatches.run(String(localized: "Put in “\(categoryName)”"), undoManager, store.shownCategories) { await $0.assign(moving, to: category) }
          }
        }
      }
      if undecided > 0 {
        Text("For \(undecided) links, a rule waits until their files are known.").font(.caption).foregroundStyle(.secondary)
      }
    } header: {
      Text("Of Your Transfers")
    } footer: {
      Text("Rules choose for what’s added from now on. Earlier rules in the list come first, so this shows what this one would decide.")
        .foregroundStyle(.secondary)
    }
  }

  private func preview() async {
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    var draft = store.shownCategories.all
    let tried = current
    if let index = draft.rules.firstIndex(where: { $0.id == tried.id }) { draft.rules[index] = tried } else { draft.rules.append(tried) }
    let results = await store.shownCategories.preview(draft, trying: tried.id)
    guard !Task.isCancelled else { return }
    taken = results.filter(\.isByTriedRule)
    undecided = results.filter(\.isUndecided).count
    isLoading = false
  }
}

/// A condition while it's edited, with a place for what every kind needs, so that switching kinds keeps what was typed.
struct ConditionDraft: Identifiable, Hashable {
  enum Kind: String, CaseIterable {
    case tracker, name, size, kind, feed, watchedFolder, isPrivate

    var title: String {
      switch self {
      case .tracker: String(localized: "Tracker")
      case .name: String(localized: "Name")
      case .size: String(localized: "Size")
      case .kind: String(localized: "Kind of Files")
      case .feed: String(localized: "Feed")
      case .watchedFolder: String(localized: "Watched Folder")
      case .isPrivate: String(localized: "Private or Public")
      }
    }
  }

  /// Sizes are typed in gigabytes, the way the Finder counts them.
  static let gigabyte = 1_000_000_000.0

  var id = UUID()
  var kind: Kind
  var text = ""
  var match: TextMatch.Kind = .contains
  var hasMinimum = true
  var minimum = 1.0
  var hasMaximum = false
  var maximum = 10.0
  var fileKind: FileKind = .video
  var feed = ""
  var folder = ""
  var isPrivate = true

  init(kind: Kind, feeds: [Feed], folders: [WatchedFolder]) {
    self.kind = kind
    feed = feeds.first?.id.uuidString ?? ""
    folder = folders.first?.id ?? ""
  }

  init(_ condition: CategoryCondition) {
    switch condition {
    case .tracker(let host):
      kind = .tracker
      text = host
    case .name(let textMatch):
      kind = .name
      match = textMatch.kind
      text = textMatch.text
    case .size(let least, let most):
      kind = .size
      hasMinimum = least != nil
      minimum = least.map { Double($0) / Self.gigabyte } ?? 1
      hasMaximum = most != nil
      maximum = most.map { Double($0) / Self.gigabyte } ?? 10
    case .kind(let value):
      kind = .kind
      fileKind = value
    case .feed(let id):
      kind = .feed
      feed = id
    case .watchedFolder(let id):
      kind = .watchedFolder
      folder = id
    case .isPrivate(let value):
      kind = .isPrivate
      isPrivate = value
    }
  }

  /// Nil while it isn't filled in.
  var condition: CategoryCondition? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    switch kind {
    case .tracker: return trimmed.isEmpty ? nil : .tracker(trimmed)
    case .name: return trimmed.isEmpty ? nil : .name(TextMatch(match, trimmed))
    case .size:
      guard hasMinimum || hasMaximum else { return nil }
      func bytes(_ value: Double) -> Int64 { Int64(min(max(value, 0), 1_000_000) * Self.gigabyte) }
      return .size(atLeast: hasMinimum ? bytes(minimum) : nil, atMost: hasMaximum ? bytes(maximum) : nil)
    case .kind: return .kind(fileKind)
    case .feed: return feed.isEmpty ? nil : .feed(feed)
    case .watchedFolder: return folder.isEmpty ? nil : .watchedFolder(folder)
    case .isPrivate: return .isPrivate(isPrivate)
    }
  }
}

private struct ConditionRow: View {
  @Binding var draft: ConditionDraft
  let feeds: [Feed]
  let folders: [WatchedFolder]
  let remove: () -> Void

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Picker("Condition", selection: $draft.kind) {
        ForEach(ConditionDraft.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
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
  }

  @ViewBuilder private var value: some View {
    switch draft.kind {
    case .tracker:
      TextField("Tracker", text: $draft.text, prompt: Text(verbatim: "tracker.example.org")).labelsHidden()
    case .name:
      Picker("How", selection: $draft.match) {
        ForEach(TextMatch.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .labelsHidden()
      .fixedSize()
      TextField("Text", text: $draft.text, prompt: Text(verbatim: draft.match == .wildcard ? "*.S01E??.*" : "1080p")).labelsHidden()
    case .size:
      VStack(alignment: .leading, spacing: 6) {
        SizeBound(title: "At least", isOn: $draft.hasMinimum, value: $draft.minimum)
        SizeBound(title: "At most", isOn: $draft.hasMaximum, value: $draft.maximum)
      }
    case .kind:
      Picker("Kind of Files", selection: $draft.fileKind) {
        ForEach(FileKind.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .labelsHidden()
      .fixedSize()
    case .feed:
      Picker("Feed", selection: $draft.feed) {
        if !feeds.contains(where: { $0.id.uuidString == draft.feed }) { Text("Removed").tag(draft.feed) }
        ForEach(feeds) { Text($0.title).tag($0.id.uuidString) }
      }
      .labelsHidden()
    case .watchedFolder:
      Picker("Watched Folder", selection: $draft.folder) {
        if !folders.contains(where: { $0.id == draft.folder }) { Text("Removed").tag(draft.folder) }
        ForEach(folders) { Text($0.name).tag($0.id) }
      }
      .labelsHidden()
    case .isPrivate:
      Picker("Private or Public", selection: $draft.isPrivate) {
        Text("Private torrent").tag(true)
        Text("Public torrent").tag(false)
      }
      .labelsHidden()
      .fixedSize()
    }
  }
}

private struct SizeBound: View {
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
