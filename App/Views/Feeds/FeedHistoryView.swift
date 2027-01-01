import SwiftUI
import TorrentEngine

/// What was downloaded from feeds, by which rule or by hand, and what didn't work, the newest first. With a feed chosen
/// in the sidebar, only what came from it.
struct FeedHistoryView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  let feedID: UUID?
  @State private var filter: Filter = .all
  @State private var selection: Set<FeedHistoryEntry.ID> = []
  @State private var sortOrder = [KeyPathComparator(\FeedHistoryEntry.date, order: .reverse)]
  @State private var isClearing = false

  /// Whose downloads are shown.
  enum Filter: Hashable {
    case all
    case byHand
    case rule(UUID)
  }

  var body: some View {
    let all = feeds.rules.history
    let entries = shown(all).sorted(using: sortOrder)
    Group {
      if all.isEmpty {
        ContentUnavailableView(
          "No History", systemImage: "clock.arrow.circlepath",
          description: Text("What rules download from your feeds, and what you download from them yourself, is listed here."))
      } else if entries.isEmpty {
        if store.searchText.isEmpty {
          ContentUnavailableView("Nothing Here", systemImage: "tray", description: Text("Nothing was downloaded this way yet."))
        } else {
          ContentUnavailableView.search(text: store.searchText)
        }
      } else {
        Table(entries, selection: $selection, sortOrder: $sortOrder) {
          TableColumn("Date", value: \.date) { entry in
            Text(entry.date, format: .dateTime.day().month().hour().minute()).monospacedDigit()
          }
          .width(min: 90, ideal: 120)
          TableColumn("Title", value: \.title) { entry in
            Text(verbatim: entry.title).lineLimit(1).truncationMode(.middle).help(entry.title)
          }
          .width(min: 160, ideal: 320)
          TableColumn("Episode") { entry in Text(verbatim: entry.episode ?? "").monospacedDigit() }
            .width(min: 50, ideal: 70)
          TableColumn("Rule", value: \.ruleName) { entry in
            if entry.rule == nil { Text("By Hand").foregroundStyle(.secondary) } else { Text(verbatim: ruleName(entry)) }
          }
          .width(min: 70, ideal: 130)
          TableColumn("Feed", value: \.feedTitle) { entry in Text(verbatim: entry.feedTitle).lineLimit(1) }
            .width(min: 70, ideal: 130)
          TableColumn("Result") { entry in OutcomeLabel(entry: entry) }
            .width(min: 80, ideal: 120)
        }
        .contextMenu(forSelectionType: FeedHistoryEntry.ID.self) { ids in
          let chosen = all.filter { ids.contains($0.id) }
          if chosen.count == 1, let entry = chosen.first, transfer(of: entry) != nil {
            Button("Show Transfer") { show(entry) }
          }
          Button("Copy Title") { copy(chosen.map(\.title)) }
            .disabled(chosen.isEmpty)
        } primaryAction: { ids in
          if ids.count == 1, let entry = all.first(where: { ids.contains($0.id) }) { show(entry) }
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      bar
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
    .onChange(of: feeds.rules.rules.map(\.id)) {
      if case .rule(let id) = filter, feeds.rules.rule(id) == nil { filter = .all }
    }
    .confirmationDialog(clearTitle, isPresented: $isClearing) {
      Button("Clear History", role: .destructive) { clear() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("What was downloaded stays, and series rules still know which episodes they took.")
    }
  }

  private var bar: some View {
    HStack(spacing: 10) {
      Picker("Downloaded by", selection: $filter) {
        Text("All Rules and by Hand").tag(Filter.all)
        Text("By Hand").tag(Filter.byHand)
        if !feeds.rules.rules.isEmpty {
          Divider()
          ForEach(feeds.rules.rules) { Text(verbatim: $0.name).tag(Filter.rule($0.id)) }
        }
      }
      .fixedSize()
      Spacer()
      Button("Clear History…", systemImage: "trash", role: .destructive) { isClearing = true }
        .disabled(feeds.rules.history.isEmpty || !feeds.canChange)
    }
    .buttonStyle(.borderless)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .raisedGlass(in: .capsule)
  }

  private var clearTitle: String {
    if case .rule(let id) = filter, let rule = feeds.rules.rule(id) { return String(localized: "Clear the History of “\(rule.name)”?") }
    return String(localized: "Clear the Whole History?")
  }

  private func shown(_ all: [FeedHistoryEntry]) -> [FeedHistoryEntry] {
    all.filter { entry in
      if let feedID, entry.feed != feedID { return false }
      switch filter {
      case .all: break
      case .byHand: if entry.rule != nil { return false }
      case .rule(let id): if entry.rule != id { return false }
      }
      return store.searchText.isEmpty || entry.title.localizedStandardContains(store.searchText)
    }
  }

  /// As the rule is called now, or as it was called then if it's gone.
  private func ruleName(_ entry: FeedHistoryEntry) -> String { feeds.rules.rule(entry.rule)?.name ?? entry.ruleName }

  private func transfer(of entry: FeedHistoryEntry) -> TorrentID? {
    guard let raw = entry.torrent else { return nil }
    let id = TorrentID(rawValue: raw)
    return store.torrents.contains { $0.id == id } ? id : nil
  }

  private func show(_ entry: FeedHistoryEntry) {
    guard let id = transfer(of: entry) else { return }
    store.searchText = ""
    store.sidebarSelection = .filter(.all)
    store.selection = [id]
  }

  private func copy(_ titles: [String]) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(titles.joined(separator: "\n"), forType: .string)
  }

  /// One rule's entries, or everything: what was downloaded by hand is only cleared with the rest, as the dialog says.
  private func clear() {
    if case .rule(let id) = filter { feeds.rules.clearHistory(rule: id) } else { feeds.rules.clearHistory(rule: nil) }
    selection = []
  }
}

/// Whether it was added, there already, or failed, with why.
private struct OutcomeLabel: View {
  let entry: FeedHistoryEntry

  var body: some View {
    switch entry.outcome {
    case .added:
      Label("Added", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    case .alreadyThere:
      Label("In the list already", systemImage: "equal.circle").foregroundStyle(.secondary)
    case .failed:
      Label("Didn’t work", systemImage: "exclamationmark.triangle.fill")
        .foregroundStyle(.orange)
        .help(entry.message ?? "")
        .accessibilityValue(entry.message ?? "")
    }
  }
}
