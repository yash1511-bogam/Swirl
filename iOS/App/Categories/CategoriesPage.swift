import CloudStorage
import SwiftUI
import TorrentEngine

/// Settings › Categories: the categories in their order, the rules that choose one for what's added, the category for
/// what no rule takes, the files every transfer leaves out, and the last changes to many transfers, which can be undone.
/// Both lists are put in order by dragging, after Edit, and with VoiceOver's actions.
struct CategoriesPage: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(FeedStore.self) private var feeds
  @Environment(AppModel.self) private var app
  @State private var isNaming = false
  @State private var newName = ""
  /// A category that was just made, whose page opens.
  @State private var opened: String?
  @State private var openedRule: String?
  @State private var removing: TransferCategory?

  var body: some View {
    let categories = store.shownCategories
    SettingsForm {
      categoryList
      if !categories.categories.isEmpty {
        ruleList
        Section {
          Picker("Without a Fitting Rule", selection: Binding { categories.all.fallback } set: { categories.setFallback($0) }) {
            Text("No Category").tag(String?.none)
            ForEach(categories.categories) { Text($0.name).tag(String?.some($0.id)) }
          }
        } footer: {
          Text("What no rule takes goes into this category.")
        }
      }
      Section {
        SkipRulesFields(rules: Binding { categories.all.skip } set: { categories.setSkip($0) })
      } header: {
        Text("Files to Leave Out")
      } footer: {
        Text("When a transfer is added, files like these aren’t downloaded, unless its category has its own. You can still choose them, and a transfer is never left with nothing.")
      }
      if !categories.batches.isEmpty {
        Section("Recent Changes") {
          ForEach(Array(categories.batches.reversed())) { BatchRow(status: $0) }
        }
      }
    }
    .toolbar { if !categories.categories.isEmpty { ToolbarItem(placement: .topBarTrailing) { EditButton() } } }
    .navigationDestination(item: $opened) { id in
      if let category = categories.category(id) { CategoryEditor(category: category) }
    }
    .navigationDestination(item: $openedRule) { id in
      if let rule = categories.rules.first(where: { $0.id == id }) { RuleEditor(rule: rule) }
    }
    .alert("New Category", isPresented: $isNaming) {
      TextField("Name", text: $newName, prompt: Text("Films"))
      Button("Add") {
        let category = categories.add(named: newName)
        newName = ""
        Haptics.play(.success)
        opened = category.id
      }
      Button("Cancel", role: .cancel) { newName = "" }
    }
    .alert(
      String(localized: "Remove “\(removing?.name ?? "")”?"), isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } }, presenting: removing
    ) { category in
      Button("Remove", role: .destructive) { store.removeCategory(category.id) }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Its rules go too. Its transfers and their files stay where they are, without a category.")
    }
  }

  private var categoryList: some View {
    let categories = store.shownCategories
    let list = categories.categories
    return Section {
      ForEach(list) { category in
        NavigationLink {
          CategoryEditor(category: category)
        } label: {
          HStack(spacing: 12) {
            CategoryDot(colour: category.colour, size: 14)
            VStack(alignment: .leading, spacing: 2) {
              Text(category.name)
              Text(CategoryWords.summary(of: category, count: categories.counts[category.id] ?? 0, cloud: cloud))
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityElement(children: .combine)
        }
        .accessibilityActions {
          if let index = list.firstIndex(of: category) {
            if index > 0 { Button("Move Up") { categories.moveCategory(category.id, to: index - 1) } }
            if index < list.count - 1 { Button("Move Down") { categories.moveCategory(category.id, to: index + 1) } }
          }
        }
      }
      .onMove { from, to in Self.move(from, to, in: list.map(\.id)) { categories.moveCategory($0, to: $1) } }
      .onDelete { offsets in removing = offsets.first.map { list[$0] } }
      Button("Add Category…", systemImage: "plus") {
        newName = ""
        isNaming = true
      }
      .disabled(list.count >= CategorySettings.maximumCategories)
    } footer: {
      Text("A category keeps together where transfers go, their limits and goals, and what happens once they’re finished. Labels stay for sorting freely.")
    }
  }

  private var ruleList: some View {
    let categories = store.shownCategories
    let rules = categories.rules
    return Section {
      ForEach(rules) { rule in
        NavigationLink {
          RuleEditor(rule: rule)
        } label: {
          RuleRow(rule: rule, category: categories.category(rule.category), feeds: feeds.feeds, folders: app.watched.folders)
        }
        .accessibilityActions {
          if let index = rules.firstIndex(of: rule) {
            if index > 0 { Button("Move Up") { categories.moveRule(rule.id, to: index - 1) } }
            if index < rules.count - 1 { Button("Move Down") { categories.moveRule(rule.id, to: index + 1) } }
          }
        }
      }
      .onMove { from, to in Self.move(from, to, in: rules.map(\.id)) { categories.moveRule($0, to: $1) } }
      .onDelete { offsets in for id in offsets.map({ rules[$0].id }) { categories.removeRule(id) } }
      Button("Add Rule…", systemImage: "plus") { addRule() }
        .disabled(rules.count >= CategorySettings.maximumRules)
    } header: {
      Text("Rules")
    } footer: {
      Text("For what’s added, the rules are tried from the top, and the first that fits chooses its category. Drag them into the order you want.")
    }
  }

  private func addRule() {
    let categories = store.shownCategories
    guard let first = categories.categories.first else { return }
    // A list of one category asks for rules for it.
    var shown: String?
    if case .category(let id)? = store.sidebarSelection { shown = id }
    let rule = CategoryRule(category: shown.flatMap { categories.category($0)?.id } ?? first.id)
    categories.save(rule)
    openedRule = rule.id
  }

  /// Applies a move from the list, where `to` counts before the rows are taken out, one row at a time.
  private static func move(_ from: IndexSet, _ to: Int, in ids: [String], with move: (String, Int) -> Void) {
    var order = ids
    order.move(fromOffsets: from, toOffset: to)
    for (position, id) in order.enumerated() where ids.firstIndex(of: id) != position { move(id, position) }
  }
}

/// One rule in the list: the category it chooses and what it asks.
private struct RuleRow: View {
  let rule: CategoryRule
  let category: TransferCategory?
  let feeds: [Feed]
  let folders: [WatchedFolder]

  var body: some View {
    HStack(spacing: 12) {
      CategoryDot(colour: category?.colour ?? .plain, size: 14)
      VStack(alignment: .leading, spacing: 2) {
        Text(rule.name.isEmpty ? category?.name ?? "" : rule.name)
        Text(details).font(.footnote).foregroundStyle(.secondary).lineLimit(4)
      }
      if !rule.isEnabled {
        Spacer(minLength: 8)
        Text("Off").foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }

  private var details: String {
    let asks = CategoryWords.summary(of: rule, feeds: feeds, folders: folders)
    guard !rule.name.isEmpty, let category else { return asks }
    return [category.name, asks].joined(separator: " · ")
  }
}

/// A change to many transfers, how far it got, and the way back.
private struct BatchRow: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let status: BatchStatus

  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        if !status.isFinished { ProgressView(value: status.fraction).accessibilityHidden(true) }
        if !status.failures.isEmpty {
          Text("Not changed: \(status.failures.count)").font(.footnote).foregroundStyle(.orange)
        }
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 8)
      if !status.isFinished {
        Button("Stop") {
          Haptics.play(.tick)
          let categories = store.shownCategories, id = status.id
          Task { await categories.cancel(id) }
        }
        .buttonStyle(.borderless)
      } else if status.canUndo {
        Button("Undo") {
          Haptics.play(.tick)
          CategoryMoves.undo(status.id, store: store, navigator: navigator)
        }
        .buttonStyle(.borderless)
      }
    }
  }

  private var title: String {
    if !status.isFinished {
      return status.undoes == nil
        ? String(localized: "Changing: \(status.done) of \(status.total)") : String(localized: "Putting back: \(status.done) of \(status.total)")
    }
    if status.wasCancelled { return String(localized: "Stopped after \(status.done) of \(status.total)") }
    return status.undoes == nil ? String(localized: "Transfers changed: \(status.done)") : String(localized: "Put back as before")
  }
}

extension TorrentStore {
  /// Removes a category with its rules. Its transfers stay where they are, and a list that showed it shows all again.
  func removeCategory(_ id: String) {
    if sidebarSelection == .category(id) { sidebarSelection = .filter(.all) }
    // The shown server's, while one is: the pages that remove one show its categories.
    let categories = shownCategories
    Task { await categories.remove(id) }
  }
}
