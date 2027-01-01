import AppKit
import SwiftUI
import TorrentEngine

/// Words, colours and the small pieces that show categories in the sidebar, the transfer list and the menus.
extension CategoryColour {
  var title: String {
    switch self {
    case .plain: String(localized: "No Colour")
    case .red: String(localized: "Red")
    case .orange: String(localized: "Orange")
    case .yellow: String(localized: "Yellow")
    case .green: String(localized: "Green")
    case .mint: String(localized: "Mint")
    case .teal: String(localized: "Teal")
    case .blue: String(localized: "Blue")
    case .indigo: String(localized: "Indigo")
    case .purple: String(localized: "Purple")
    case .pink: String(localized: "Pink")
    case .brown: String(localized: "Brown")
    case .grey: String(localized: "Grey")
    }
  }

  /// The system's own colours, which follow Increase Contrast and Dark Mode. Nil for none.
  var color: Color? {
    switch self {
    case .plain: nil
    case .red: .red
    case .orange: .orange
    case .yellow: .yellow
    case .green: .green
    case .mint: .mint
    case .teal: .teal
    case .blue: .blue
    case .indigo: .indigo
    case .purple: .purple
    case .pink: .pink
    case .brown: .brown
    case .grey: .gray
    }
  }
}

extension TransferCategory {
  static let symbol = "rectangle.stack"
}

extension GoalAction {
  var title: String {
    switch self {
    case .stop: String(localized: "Stop sharing")
    case .remove: String(localized: "Remove from the list")
    case .removeWithFiles: String(localized: "Remove and move the files to the Trash")
    }
  }
}

extension FileKind {
  var title: String {
    switch self {
    case .video: String(localized: "Video")
    case .audio: String(localized: "Audio")
    case .image: String(localized: "Pictures")
    case .book: String(localized: "Books")
    case .document: String(localized: "Documents")
    case .archive: String(localized: "Archives")
    case .diskImage: String(localized: "Disk Images")
    case .software: String(localized: "Apps")
    case .other: String(localized: "Other Files")
    }
  }
}

extension TextMatch.Kind {
  var title: String {
    switch self {
    case .contains: String(localized: "contains")
    case .doesNotContain: String(localized: "doesn’t contain")
    case .startsWith: String(localized: "starts with")
    case .endsWith: String(localized: "ends with")
    case .equals: String(localized: "is")
    case .wildcard: String(localized: "matches the pattern")
    case .containsAnyWord: String(localized: "contains any of")
    }
  }
}

extension CategoryCondition {
  /// One line about it, with the names of feeds and watched folders by their IDs.
  func summary(feeds: [String: String], folders: [String: String]) -> String {
    switch self {
    case .tracker(let host): return String(localized: "Tracker at \(host)")
    case .name(let match): return String(localized: "Name \(match.kind.title) “\(match.text)”")
    case .size(let least?, let most?): return String(localized: "Size from \(Format.bytes(least)) to \(Format.bytes(most))")
    case .size(let least?, nil): return String(localized: "Size at least \(Format.bytes(least))")
    case .size(nil, let most?): return String(localized: "Size at most \(Format.bytes(most))")
    case .size(nil, nil): return String(localized: "Any size")
    case .kind(let kind): return String(localized: "Mostly \(kind.title)")
    case .feed(let id): return String(localized: "From the feed “\(feeds[id] ?? String(localized: "Removed"))”")
    case .watchedFolder(let id): return String(localized: "From the watched folder “\(folders[id] ?? String(localized: "Removed"))”")
    case .isPrivate(let value): return value ? String(localized: "Private torrent") : String(localized: "Public torrent")
    }
  }
}

extension CategoryRule {
  /// Its conditions in one line, joined the way the rule needs them.
  func summary(feeds: [String: String], folders: [String: String]) -> String {
    let parts = conditions.map { $0.summary(feeds: feeds, folders: folders) }
    guard !parts.isEmpty else { return String(localized: "No conditions yet, so it never fits.") }
    let list = parts.joined(separator: " · ")
    return needsAll || parts.count == 1 ? list : String(localized: "Any of: \(list)")
  }
}

/// A category's colour, as a small dot.
struct CategoryDot: View {
  let colour: CategoryColour
  var size: CGFloat = 9

  var body: some View {
    Circle()
      .fill(colour.color ?? Color.secondary.opacity(0.5))
      .overlay { Circle().strokeBorder(.primary.opacity(0.15), lineWidth: 0.5) }
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}

/// The category column of the transfer list. Without a category it stays empty, like the labels.
struct CategoryCell: View {
  @Environment(TorrentStore.self) private var store
  let id: String?

  var body: some View {
    if let category = store.shownCategories.category(id) {
      HStack(spacing: 5) {
        CategoryDot(colour: category.colour, size: 8)
        Text(category.name).lineLimit(1).foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
      .help(category.name)
    }
  }
}

/// Sorts the category column by the categories' names. They're taken when the column is made; two orders that only
/// differ in names count as the same, so that the table keeps showing which column it's sorted by.
struct CategoryOrder: SortComparator {
  var names: [String: String]
  var order: SortOrder = .forward

  func compare(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
    let left = lhs.flatMap { names[$0] } ?? ""
    let right = rhs.flatMap { names[$0] } ?? ""
    let result = left.localizedStandardCompare(right)
    guard order == .reverse else { return result }
    switch result {
    case .orderedAscending: return .orderedDescending
    case .orderedDescending: return .orderedAscending
    case .orderedSame: return .orderedSame
    }
  }

  static func == (lhs: CategoryOrder, rhs: CategoryOrder) -> Bool { lhs.order == rhs.order }
  func hash(into hasher: inout Hasher) { hasher.combine(order) }
}

/// Opens Settings at one of its panes.
@MainActor
enum SettingsOpener {
  static func open(_ pane: SettingsPane, with openWindow: OpenWindowAction) {
    UserDefaults.standard.set(pane.rawValue, forKey: SettingsPane.storageKey)
    openWindow(id: "settings")
  }
}

/// The categories in the main window's sidebar, next to the labels, each with how many transfers it has.
struct CategoriesSidebarSection: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  @Environment(\.undoManager) private var undoManager

  var body: some View {
    let categories = store.shownCategories
    if !categories.categories.isEmpty {
      Section("Categories") {
        ForEach(categories.categories) { category in
          Label { Text(category.name) } icon: { Image(systemName: TransferCategory.symbol) }
            .lineLimit(1)
            .listItemTint(category.colour.color)
            .badge(categories.counts[category.id] ?? 0)
            .tag(SidebarItem.category(category.id))
            .help(category.name)
            .contextMenu {
              Button("Edit “\(category.name)”…") { store.categorySheet = .edit(category.id) }
              let members = store.torrents.filter { $0.category == category.id }.map(\.id)
              Button("Use Its Place and Settings for Its Transfers") {
                CategoryBatches.run(String(localized: "Use Category Settings"), undoManager, categories) {
                  await $0.assign(members, to: category.id, appliesSettings: true)
                }
              }
              .disabled(members.isEmpty)
              Divider()
              Button("Categories Settings…") { SettingsOpener.open(.categories, with: openWindow) }
            }
        }
      }
    }
  }
}

/// The Category submenu of a transfer's context menu and of the Transfers menu.
struct CategoryMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.openWindow) private var openWindow
  @Environment(\.undoManager) private var undoManager
  let ids: [TorrentID]

  var body: some View {
    let categories = store.shownCategories
    let wanted = Set(ids)
    let chosen = store.torrents.filter { wanted.contains($0.id) }
    Menu("Category") {
      Toggle("None", isOn: Binding(get: { !chosen.isEmpty && chosen.allSatisfy { $0.category == nil } }, set: { if $0 { assign(nil) } }))
      ForEach(categories.categories) { category in
        Toggle(
          category.name,
          isOn: Binding(get: { !chosen.isEmpty && chosen.allSatisfy { $0.category == category.id } }, set: { if $0 { assign(category.id) } }))
      }
      Divider()
      // The sheets belong to the main window, which the menu bar may have without it in front.
      Button("Move to Category…") { show(.assign(ids)) }
        .keyboardShortcut("m", modifiers: [.command, .control])
        .disabled(categories.categories.isEmpty)
      Button("Edit Transfers…") { show(.change(ids)) }
        .keyboardShortcut("e", modifiers: [.command, .option])
      Divider()
      Button("Categories Settings…") { SettingsOpener.open(.categories, with: openWindow) }
    }
    .disabled(ids.isEmpty)
  }

  private func show(_ sheet: CategorySheet) {
    openWindow(id: "main")
    store.categorySheet = sheet
  }

  /// Only the category changes here. Its place and settings come with Move to Category.
  private func assign(_ category: String?) {
    let ids = ids
    let name = category.flatMap { store.shownCategories.category($0)?.name }
    CategoryBatches.run(name.map { String(localized: "Put in “\($0)”") } ?? String(localized: "Take Out of the Category"), undoManager, store.shownCategories) {
      await $0.assign(ids, to: category)
    }
  }
}

/// Changes to many transfers that Edit › Undo, or the bar below the list, puts back. Each is undone once, by the window
/// where it was started; Redo starts it again.
@MainActor
enum CategoryBatches {
  /// One change that was started on this Mac since Swirl opened.
  @MainActor
  final class Started {
    let name: String
    var id: String?
    var task: Task<String, Never>?
    weak var undoManager: UndoManager?
    var isUndone = false

    init(name: String) { self.name = name }
  }

  /// The newest last, so that the bar below the list only shows what was started here once it's done.
  private(set) static var started: [Started] = []

  static func find(_ id: String) -> Started? { started.last { $0.id == id } }

  /// - Parameters:
  ///   - name: What Edit › Undo says after "Undo".
  ///   - undoManager: The window's. Without one, Swirl's main window's.
  @discardableResult
  static func run(
    _ name: String, _ undoManager: UndoManager?, _ categories: CategoryStore, _ start: @escaping @MainActor @Sendable (CategoryStore) async -> String
  )
    -> Started
  {
    let batch = Started(name: name)
    batch.task = Task { @MainActor in
      let id = await start(categories)
      batch.id = id
      return id
    }
    started.append(batch)
    if started.count > 20 {
      // The undo manager doesn't keep its targets, so what it holds of the ones that go has to go with them.
      for old in started.prefix(started.count - 20) { old.undoManager?.removeAllActions(withTarget: old) }
      started.removeFirst(started.count - 20)
    }
    if let manager = undoManager ?? NSApp.mainWindow?.undoManager {
      batch.undoManager = manager
      // Weakly, since the undo manager keeps these closures.
      manager.registerUndo(withTarget: batch) { [weak manager] batch in
        manager?.registerUndo(withTarget: batch) { [weak manager] _ in run(name, manager, categories, start) }
        manager?.setActionName(name)
        Task { await undo(batch, categories) }
      }
      manager.setActionName(name)
    }
    return batch
  }

  /// From the bar below the list: Edit › Undo then has nothing left to do for it.
  static func undoNow(_ id: String, _ categories: CategoryStore) {
    guard let batch = find(id), !batch.isUndone else { return }
    batch.undoManager?.removeAllActions(withTarget: batch)
    Task { await undo(batch, categories) }
  }

  /// A batch can only be undone once it's done, so one that's under way stops first, after the transfer it's at.
  private static func undo(_ batch: Started, _ categories: CategoryStore) async {
    guard !batch.isUndone, let id = await batch.task?.value, !id.isEmpty else { return }
    batch.isUndone = true
    if categories.batches.first(where: { $0.id == id })?.isFinished == false {
      await categories.cancel(id)
      // A server that stops answering doesn't keep this waiting forever.
      let deadline = ContinuousClock.now + .seconds(120)
      while categories.batches.first(where: { $0.id == id })?.isFinished == false, ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(200))
      }
    }
    await categories.undo(id)
  }
}
