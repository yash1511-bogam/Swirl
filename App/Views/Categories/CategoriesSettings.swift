import SwiftUI
import TorrentEngine

/// Settings › Categories: the categories in their order, the rules that choose them, the category for everything
/// else, and the files every transfer leaves out.
struct CategoriesSettings: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(CloudStore.self) private var cloud
  @Environment(FeedStore.self) private var feeds
  @State private var editing: Editing<TransferCategory>?
  @State private var editingRule: Editing<CategoryRule>?
  @State private var removing: TransferCategory?

  /// What a sheet edits, and whether it's new and only saved with Done.
  struct Editing<Value: Identifiable>: Identifiable {
    var value: Value
    var isNew: Bool
    var id: Value.ID { value.id }
  }

  var body: some View {
    let categories = store.shownCategories
    SettingsForm {
      CardSection {
        if categories.categories.isEmpty {
          Text("No categories yet.").foregroundStyle(.secondary)
        }
        ForEach(Array(categories.categories.enumerated()), id: \.element.id) { index, category in
          CategoryRow(
            category: category, summary: summary(of: category), isFirst: index == 0, isLast: index == categories.categories.count - 1,
            edit: { editing = Editing(value: category, isNew: false) },
            move: { categories.moveCategory(category.id, to: index + $0) },
            remove: { removing = category })
        }
        HStack {
          Button("Add Category…", systemImage: "plus") { addCategory() }
            .disabled(categories.categories.count >= CategorySettings.maximumCategories)
          Spacer()
        }
      } header: {
        Text("Categories")
      } footer: {
        Text("A category keeps together where transfers go, their limits and seeding goals, and what happens once they’re finished. A transfer is in one category at most; labels stay for sorting freely.")
          .foregroundStyle(.secondary)
      }
      .disabled(!canChange)

      CardSection {
        ForEach(Array(categories.rules.enumerated()), id: \.element.id) { index, rule in
          RuleRow(
            number: index + 1, rule: rule, categoryName: categories.category(rule.category)?.name ?? "",
            summary: rule.summary(feeds: feedNames, folders: folderNames), isFirst: index == 0, isLast: index == categories.rules.count - 1,
            setEnabled: { isOn in
              var changed = rule
              changed.isEnabled = isOn
              categories.save(changed)
            },
            edit: { editingRule = Editing(value: rule, isNew: false) },
            move: { categories.moveRule(rule.id, to: index + $0) },
            remove: { categories.removeRule(rule.id) })
        }
        HStack {
          Button("Add Rule…", systemImage: "plus") {
            if let first = categories.categories.first { editingRule = Editing(value: CategoryRule(category: first.id), isNew: true) }
          }
          .disabled(categories.categories.isEmpty || categories.rules.count >= CategorySettings.maximumRules)
          Spacer()
        }
        Picker(
          "Everything else",
          selection: Binding(get: { categories.all.fallback }, set: { categories.setFallback($0) })
        ) {
          Text("No Category").tag(String?.none)
          ForEach(categories.categories) { Text($0.name).tag(String?.some($0.id)) }
        }
        .disabled(categories.categories.isEmpty)
      } header: {
        Text("Rules")
      } footer: {
        Text("For what’s added, the rules are tried from the top, and the first that fits chooses the category. Everything else goes to the category below them. A category you choose when adding always wins.")
          .foregroundStyle(.secondary)
      }
      .disabled(!canChange)

      CardSection {
        SkipRulesFields(rules: Binding(get: { categories.all.skip }, set: { categories.setSkip($0) }))
      } header: {
        Text("Leaving Out Files")
      } footer: {
        Text("For every transfer whose category has no rules of its own. Such files are unchecked when a torrent is added, and you can still choose them.")
          .foregroundStyle(.secondary)
      }
      .disabled(!canChange)
    }
    .appSheet(item: $editing) { item in
      CategoryEditor(category: item.value, isNew: item.isNew, downloads: settings.downloadFolder)
    }
    .appSheet(item: $editingRule) { item in
      CategoryRuleEditor(rule: item.value, isNew: item.isNew)
    }
    .confirmationDialog(
      "Remove “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
    ) { category in
      Button("Remove Category", role: .destructive) {
        Task { await categories.remove(category.id) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Its transfers and their files stay where they are, without a category. The rules that choose it go too.")
    }
  }

  private var feedNames: [String: String] { Dictionary(feeds.feeds.map { ($0.id.uuidString, $0.title) }, uniquingKeysWith: { first, _ in first }) }
  /// A paired server's categories only change with the right to manage them there, on a version that takes changes from afar.
  private var canChange: Bool { store.servers?.mirror?.lists.canChangeCategories ?? true }
  private var folderNames: [String: String] {
    Dictionary(settings.watchedFolders.folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  /// Where it puts things, and how many transfers it has.
  private func summary(of category: TransferCategory) -> String {
    let place: String =
      switch category.place {
      case .folder(let path)?: FileManager.default.displayName(atPath: path)
      case .cloud(let text)?: CloudLocation(text: text).map { cloud.title(of: $0) } ?? String(localized: "A cloud connection that was removed")
      case nil: String(localized: "Where you choose")
      }
    let count = store.shownCategories.counts[category.id] ?? 0
    return [place, String(localized: "Transfers: \(count)")].joined(separator: " · ")
  }

  private func addCategory() {
    let wanted = String(localized: "New Category")
    let name = NamePattern.freeName(wanted, isFile: false) { store.shownCategories.category(named: $0) != nil } ?? wanted
    editing = Editing(value: TransferCategory(name: name), isNew: true)
  }
}

/// Moves an item of an ordered list up or down: with the menu, and with VoiceOver's actions.
private struct OrderMenu: View {
  let title: String
  let isFirst: Bool
  let isLast: Bool
  let move: (Int) -> Void
  let remove: () -> Void

  var body: some View {
    Menu {
      Button("Move Up") { move(-1) }.disabled(isFirst)
      Button("Move Down") { move(1) }.disabled(isLast)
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
}

private struct CategoryRow: View {
  let category: TransferCategory
  let summary: String
  let isFirst: Bool
  let isLast: Bool
  let edit: () -> Void
  let move: (Int) -> Void
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: TransferCategory.symbol)
        .foregroundStyle(category.colour.color ?? .secondary)
        .frame(width: 18)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(category.name).lineLimit(1)
        Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }
      .accessibilityElement(children: .combine)
      Spacer()
      Button("Edit…", action: edit)
        .accessibilityLabel("Edit “\(category.name)”…")
      OrderMenu(title: category.name, isFirst: isFirst, isLast: isLast, move: move, remove: remove)
    }
    .contentShape(.rect)
    .onTapGesture(count: 2, perform: edit)
    .accessibilityAction(named: "Move Up") { if !isFirst { move(-1) } }
    .accessibilityAction(named: "Move Down") { if !isLast { move(1) } }
  }
}

private struct RuleRow: View {
  let number: Int
  let rule: CategoryRule
  let categoryName: String
  let summary: String
  let isFirst: Bool
  let isLast: Bool
  let setEnabled: (Bool) -> Void
  let edit: () -> Void
  let move: (Int) -> Void
  let remove: () -> Void

  private var title: String { rule.name.isEmpty ? categoryName : rule.name }

  var body: some View {
    HStack(spacing: 10) {
      Text(number.formatted())
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .frame(minWidth: 18, alignment: .trailing)
        .accessibilityHidden(true)
      Toggle("Use “\(title)”", isOn: Binding(get: { rule.isEnabled }, set: { setEnabled($0) }))
        .labelsHidden()
        .toggleStyle(.checkbox)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).lineLimit(1)
          .foregroundStyle(rule.isEnabled ? .primary : .secondary)
        Text("Chooses “\(categoryName)”: \(summary)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
      }
      .accessibilityElement(children: .combine)
      .accessibilityValue(rule.isEnabled ? Text("On") : Text("Off"))
      Spacer()
      Button("Edit…", action: edit)
        .accessibilityLabel("Edit “\(title)”…")
      OrderMenu(title: title, isFirst: isFirst, isLast: isLast, move: move, remove: remove)
    }
    .contentShape(.rect)
    .onTapGesture(count: 2, perform: edit)
    .accessibilityAction(named: "Move Up") { if !isFirst { move(-1) } }
    .accessibilityAction(named: "Move Down") { if !isLast { move(1) } }
  }
}
