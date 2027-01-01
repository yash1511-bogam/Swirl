import SwiftUI
import TorrentEngine

/// The feeds' items, the rules that download from them, and what those downloaded, chosen in the toolbar.
struct FeedsView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(AppSettings.self) private var settings
  @AppStorage(FeedsTab.storageKey) private var tab: FeedsTab = .items
  @State private var settingsFeed: FeedSettingsTarget?
  @State private var editing: FeedRuleEditor.Editing?

  private var selectedFeedID: UUID? {
    if case .feed(let id) = store.sidebarSelection { return id }
    return nil
  }

  var body: some View {
    @Bindable var store = store
    Group {
      switch tab {
      case .items: itemsList
      case .rules: FeedRulesView(feedID: selectedFeedID)
      case .history: FeedHistoryView(feedID: selectedFeedID)
      }
    }
    // Why nothing here can be changed, while a server is shown that doesn't let this Mac.
    .safeAreaInset(edge: .top, spacing: 0) {
      if let name = feeds.server?.link.name, !feeds.canChange {
        ServerOnlyNote(text: String(localized: "Feeds and rules of “\(name)”. This Mac may only look at them: changing them needs the right to manage on the server."))
          .padding(.horizontal, 10)
      }
    }
    .toolbar {
      ToolbarItem(placement: .principal) {
        Picker("Show", selection: $tab) {
          ForEach(FeedsTab.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Choose with Control-Command-1, 2 or 3")
      }
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Refresh Feeds", systemImage: "arrow.clockwise") { Task { await feeds.refreshAll() } }
          .disabled(feeds.isRefreshing || feeds.feeds.isEmpty || !feeds.canMark)
        if tab == .items {
          Button("Mark All as Read", systemImage: "checkmark") { feeds.markAllRead(selectedFeedID) }
            .disabled(!feeds.canMark)
        }
      }
    }
    .appSheet(isPresented: $store.isAddingFeed) { AddFeedSheet() }
    .appSheet(item: $settingsFeed) { FeedSettingsSheet(feedID: $0.id) }
    .appSheet(item: $editing) { item in
      // A server's rule has its places there.
      FeedRuleEditor(editing: item, downloads: store.servers?.mirror?.settings.downloadFolder ?? settings.downloadFolder).serverCategoryPlaces()
    }
    .alert("Feed Error", isPresented: Binding(get: { feeds.lastError != nil }, set: { if !$0 { feeds.lastError = nil } })) {
      Button("OK") { feeds.lastError = nil }
    } message: {
      Text(feeds.lastError ?? "")
    }
  }

  @ViewBuilder private var itemsList: some View {
    let items = feeds.items(for: selectedFeedID).filter {
      store.searchText.isEmpty || $0.title.localizedStandardContains(store.searchText)
    }
    Group {
      if feeds.feeds.isEmpty {
        ContentUnavailableView {
          Label("No Feeds", systemImage: "dot.radiowaves.up.forward")
        } description: {
          Text("Subscribe to an RSS or Atom feed to see new torrents as they’re published.")
        } actions: {
          Button("Add Feed…") { store.isAddingFeed = true }
            .controlSize(.large)
            .disabled(!feeds.canChange)
        }
      } else if items.isEmpty {
        ContentUnavailableView("No Items", systemImage: "tray", description: Text("New items appear when the feed updates."))
      } else {
        List(items) { item in
          FeedItemRow(item: item, feedTitle: feeds.feed(item.feedID)?.title ?? "") { editing = FeedRuleEditor.Editing(rule: .taking(item), isNew: true) }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
      }
    }
    .safeAreaInset(edge: .bottom) {
      if let id = selectedFeedID, let feed = feeds.feed(id) {
        FeedRuleBar(
          feed: feed, openSettings: { settingsFeed = FeedSettingsTarget(id: feed.id) },
          newRule: { editing = FeedRuleEditor.Editing(rule: FeedRule(name: "", feeds: [feed.id]), isNew: true) },
          showRules: { tab = .rules })
          .padding(.horizontal, 16)
          .padding(.bottom, 12)
      }
    }
  }
}

/// The feed whose settings are shown.
private struct FeedSettingsTarget: Identifiable {
  var id: UUID
}

private struct FeedItemRow: View {
  @Environment(FeedStore.self) private var feeds
  let item: FeedItem
  let feedTitle: String
  let makeRule: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Circle()
        .fill(item.isRead ? Color.clear : Color.accentColor)
        .frame(width: 8, height: 8)
        .accessibilityLabel(item.isRead ? "" : "Unread")
      VStack(alignment: .leading, spacing: 3) {
        Text(item.title)
          .fontWeight(item.isRead ? .regular : .semibold)
          .lineLimit(2)
        HStack(spacing: 6) {
          Text(feedTitle)
          if let date = item.published {
            Text("·")
            Text(date, format: .relative(presentation: .named))
          }
          if let size = item.size {
            Text("·")
            Text(Format.bytes(size))
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer()
      if item.isDownloaded {
        Label("Added", systemImage: "checkmark.circle.fill")
          .labelStyle(.iconOnly)
          .foregroundStyle(.green)
      } else {
        Button(String(localized: "Download (button)", defaultValue: "Download", comment: "Downloads a feed item. “Download” on its own is a speed label.")) {
          feeds.download(item)
        }
          .buttonStyle(.glass)
          .disabled((item.torrentURL == nil && item.link == nil) || !feeds.canDownload)
      }
    }
    .padding(.vertical, 4)
    .contextMenu {
      Button(item.isRead ? "Mark as Unread" : "Mark as Read") { feeds.mark(item, read: !item.isRead) }
        .disabled(!feeds.canMark)
      if let link = item.webPage {
        Button("Open in Browser") { NSWorkspace.shared.open(link) }
      }
      Divider()
      Button("New Rule from This Item…", action: makeRule)
        .disabled(!feeds.canChange)
    }
  }
}

/// The chosen feed: the rules that download from it, a new one, and its settings, where it's also unsubscribed.
private struct FeedRuleBar: View {
  @Environment(FeedStore.self) private var feeds
  let feed: Feed
  let openSettings: () -> Void
  let newRule: () -> Void
  let showRules: () -> Void

  var body: some View {
    let count = feeds.rules.rules.filter { $0.isEnabled && $0.reads(feed.id) }.count
    HStack(spacing: 10) {
      Image(systemName: "bolt.fill")
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Button(action: showRules) {
        Text(count == 0 ? String(localized: "No rule downloads from this feed yet.") : String(localized: "Rules that download from it: \(count)"))
      }
      .help("Show the rules")
      if let problem = feed.problem {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .help(problem)
          .accessibilityLabel(problem)
      }
      Spacer()
      Button("New Rule…", systemImage: "plus", action: newRule)
        .disabled(feeds.rules.rules.count >= FeedRule.maximumRules || !feeds.canChange)
      Button("Feed Settings…", systemImage: "gearshape", action: openSettings)
    }
    .buttonStyle(.borderless)
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .raisedGlass(in: .capsule)
  }
}

private struct AddFeedSheet: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dismiss) private var dismiss
  @State private var address = ""
  @State private var filter = ""

  var body: some View {
    NavigationStack {
      Form {
        TextField("Feed URL", text: $address, prompt: Text(verbatim: "https://example.org/rss"))
        TextField("Auto-Download", text: $filter, prompt: Text("Optional keywords"))
      }
      .formStyle(.grouped)
      .sheetTitle("Add Feed")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Subscribe") {
            guard let url = URL(string: address.trimmingCharacters(in: .whitespaces)) else { return }
            let filter = self.filter
            Task { await feeds.addFeed(url: url, filter: filter) }
            dismiss()
          }
          .disabled(URL(string: address)?.scheme?.hasPrefix("http") != true || !feeds.canChange)
        }
      }
    }
    .frame(width: 440, height: 220)
  }
}
