import SwiftUI
import TorrentEngine

/// New torrents as they're published. Swipe right to download, left to mark as read.
struct FeedsScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @State private var chosen: UUID?
  @State private var search = ""
  @State private var openRow: String?
  @State private var editing: Feed?
  /// A rule that's made from an item.
  @State private var newRule: FeedRule?
  @State private var halves: Halves?
  @State private var isImporting = false
  @Environment(Navigator.self) private var navigator
  @Environment(\.isStacked) private var isStacked
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    @Bindable var store = store
    @Bindable var navigator = navigator
    let items = feeds.items(for: chosen).filter { search.isEmpty || $0.title.localizedStandardContains(search) }
    NavigationStack(path: $navigator.feeds) {
      Group {
        if feeds.feeds.isEmpty { nothing.aboveTheRow() } else { list(items).softBottomEdge() }
      }
      .onCanvas()
      .floatingAdd(!feeds.feeds.isEmpty)
      .tabTitle(AppTab.feeds.title, hasButtons: true)
      .searchField($search, prompt: "Search Feeds", isShown: !feeds.feeds.isEmpty)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          if !feeds.feeds.isEmpty {
            Button("Mark All as Read", systemImage: "checkmark") { Motion.run { feeds.markAllRead(chosen) } }
              .disabled(items.allSatisfy(\.isRead) || !feeds.canMark)
          }
        }
        // The rules, the history, and feeds and rules from and to files: FeedRulesPage.swift, FeedFiles.swift.
        ToolbarItem(placement: .topBarTrailing) { FeedsMenu(isImporting: $isImporting) }
      }
      .feedPages()
      .feedFileImporter(isPresented: $isImporting)
    }
    .bottomRow(adds: !feeds.feeds.isEmpty, halves: $halves)
    .asColumn()
    #if DEBUG
    .onAppear {
      if Demo.value("-screen") == "feed" { chosen = feeds.feeds.first?.id }
      if Demo.value("-screen") == "feed-edit" { editing = feeds.feeds.first }
      if Demo.value("-screen") == "feed-rules" { navigator.feeds = [.rules] }
    }
    #endif
    .sheet(isPresented: $store.isAddingFeed) { FeedForm(feed: nil) }
    .sheet(item: $editing) { FeedSettingsSheet(feed: $0) }
    .sheet(item: $newRule) { FeedRuleEditor(rule: $0, isNew: true) }
    .alert("Feed Error", isPresented: Binding(get: { feeds.lastError != nil }, set: { if !$0 { feeds.lastError = nil } })) {
      Button("OK") { feeds.lastError = nil }
    } message: {
      Text(feeds.lastError ?? "")
    }
    .onChange(of: feeds.feeds.map(\.id)) { _, ids in if let chosen, !ids.contains(chosen) { self.chosen = nil } }
  }

  private var nothing: some View {
    ScrollView {
      ContentUnavailableView {
        Label("No Feeds", systemImage: "dot.radiowaves.up.forward")
      } description: {
        Text("Subscribe to an RSS or Atom feed to see new torrents as they’re published.")
      } actions: {
        Button("Add Feed…") { store.isAddingFeed = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
          .disabled(!feeds.canChange)
        Button("Import Feeds…") { isImporting = true }.buttonBorderShape(.capsule)
          .disabled(!feeds.canChange)
      }
      .centredInFreeSpace()
    }
    .scrollBounceBehavior(.basedOnSize)
    .besideTheFold(.bottom, flat: true)
  }

  @ViewBuilder private func list(_ items: [FeedItem]) -> some View {
    // Only what the shown server lets this device do: it looks at its feeds again by itself.
    let canRefresh = feeds.canMark
    Group {
      if isStacked {
        let above = (items.count + 1) / 2
        AboveAndBelow {
          chips
          notes(items)
          cards(items.prefix(above), of: items)
        } below: {
          cards(items.dropFirst(above), of: items)
        }
      } else {
        ScrollView {
          LazyVStack(spacing: Metrics.cardSpacing) {
            chips
            notes(items)
            cards(items[...], of: items)
          }
          .padding(.horizontal, Metrics.margin)
          .endOfList(adds: true)
          .frame(maxWidth: .infinity)
          .moves(with: items.map(\.id))
        }
      }
    }
    .refreshable { if canRefresh { await feeds.refreshAll() } }
    .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
  }

  private var chips: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 8) {
        ChoiceChip(title: String(localized: "All Feeds"), symbol: "dot.radiowaves.up.forward", count: feeds.unreadCount, isOn: chosen == nil) {
          Motion.run { chosen = nil }
        }
        ForEach(feeds.feeds) { feed in
          ChoiceChip(
            title: feed.title, symbol: "dot.radiowaves.left.and.right", count: feeds.unreadCount(for: feed.id), isOn: chosen == feed.id
          ) {
            Motion.run { chosen = feed.id }
          }
          .contextMenu {
            Button("Feed Settings…", systemImage: "gearshape") { editing = feed }
            Button("Mark All as Read", systemImage: "checkmark") { feeds.markAllRead(feed.id) }
              .disabled(!feeds.canMark)
            Button("Unsubscribe", systemImage: "trash", role: .destructive) { Motion.run { feeds.remove(feed.id) } }
              .disabled(!feeds.canChange)
          }
        }
      }
      .padding(.horizontal, Metrics.margin)
    }
    .scrollIndicators(.hidden)
    .endsBeforeRail(fades: true)
    .padding(.horizontal, -Metrics.margin)
    .keepsToTheFirstSide()
  }

  @ViewBuilder private func notes(_ items: [FeedItem]) -> some View {
    // Why nothing here can be changed, while a server is shown that doesn't let this device.
    if let name = feeds.server?.link.name, !feeds.canChange {
      ServerOnlyNote(text: String(localized: "Feeds and rules of “\(name)”. This device may only look at them: changing them needs the right to manage on the server."))
        .keepsToTheFirstSide()
    }
    FeedRulesCard(feed: chosen.flatMap(feeds.feed)).keepsToTheFirstSide()
    if items.isEmpty {
      if search.isEmpty {
        ContentUnavailableView("No Items", systemImage: "tray", description: Text("New items appear when the feed updates.")).centredInFreeSpace()
      } else {
        ContentUnavailableView.search(text: search).centredInFreeSpace()
      }
    }
  }

  private func cards(_ shown: ArraySlice<FeedItem>, of items: [FeedItem]) -> some View {
    CardColumns(halves: halves) {
      let lines = halves.map { sides in
        TextRoom(typeSize: typeSize, style: .subheadline).lines(for: items.map(\.title), in: sides, beside: FeedCard.besideTitle, most: typeSize.isAccessibilitySize ? 6 : 3)
      }
      ForEach(shown) { item in
        FeedCard(item: item, feedTitle: feeds.feed(item.feedID)?.title ?? "", openRow: $openRow, lines: lines) { newRule = .taking(item) }
      }
    }
  }

}

private struct FeedCard: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dynamicTypeSize) private var typeSize
  let item: FeedItem
  let feedTitle: String
  @Binding var openRow: String?
  /// In two columns, every card has the same room for its title.
  let lines: Int?
  let makeRule: () -> Void
  /// Margins, the dot, the button, and what's between them.
  static let besideTitle: CGFloat = 16 + 9 + 12 + 12 + Metrics.touch + 16

  private var canDownload: Bool { !item.isDownloaded && (item.torrentURL != nil || item.link != nil) && feeds.canDownload }

  var body: some View {
    SwipeRow(
      id: item.id, openRow: $openRow, radius: 20,
      leading: canDownload ? [SwipeAction(id: "download", title: downloadTitle, symbol: "arrow.down", tint: .download, perform: download)] : [],
      trailing: !feeds.canMark ? [] : [
        SwipeAction(
          id: "read", title: item.isRead ? String(localized: "Unread") : String(localized: "Read"), symbol: item.isRead ? "circle" : "checkmark", tint: .indigo
        ) { Motion.run { feeds.mark(item, read: !item.isRead) } }
      ]
    ) {
      HStack(spacing: 12) {
        Circle()
          .fill(item.isRead ? AnyShapeStyle(.clear) : AnyShapeStyle(.tint))
          .frame(width: 9, height: 9)
          .accessibilityLabel(item.isRead ? "" : "Unread")
        VStack(alignment: .leading, spacing: 4) {
          Text(item.title).font(.subheadline.weight(item.isRead ? .regular : .semibold)).lineLimit(lines ?? (typeSize.isAccessibilitySize ? 6 : 3), reservesSpace: lines != nil)
          Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
        }
        Spacer(minLength: 0)
        if item.isDownloaded {
          Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green).frame(width: Metrics.touch, height: Metrics.touch).accessibilityLabel("Added")
        } else {
          Button(action: download) { Label(downloadTitle, systemImage: "arrow.down").fingerSized(width: Metrics.touch, height: Metrics.touch) }
            .labelStyle(.iconOnly)
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.tint)
            .background(Color.accentColor.opacity(0.13), in: .circle)
            .buttonStyle(.pressSmall)
            .disabled(!canDownload)
        }
      }
      .padding(16)
      .frame(maxHeight: .infinity)
      .card(radius: 20)
      .contentShape(.rect)
      .onTapGesture {
        if openRow != nil { openRow = nil } else if feeds.canMark { Motion.run(Motion.light) { feeds.mark(item, read: true) } }
      }
      .contextMenu {
        if canDownload { Button(downloadTitle, systemImage: "arrow.down", action: download) }
        Button(item.isRead ? "Mark as Unread" : "Mark as Read", systemImage: item.isRead ? "circle.fill" : "checkmark") { feeds.mark(item, read: !item.isRead) }
          .disabled(!feeds.canMark)
        if let link = item.webPage { Button("Open in Browser", systemImage: "safari") { UIApplication.shared.open(link) } }
        Divider()
        Button("New Rule from This Item…", systemImage: "bolt", action: makeRule)
          .disabled(!feeds.canChange)
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("card")
    }
  }

  private var downloadTitle: String {
    String(localized: "Download (button)", defaultValue: "Download", comment: "Downloads a feed item. “Download” on its own is a speed label.")
  }

  private var caption: String {
    [feedTitle, item.published?.formatted(.relative(presentation: .named)), item.size.map { Format.bytes($0) }].compactMap(\.self).joined(separator: " · ")
  }

  private func download() {
    Haptics.play(.success)
    Motion.run { feeds.download(item) }
  }
}

/// Subscribes to a feed, or changes what it downloads by itself.
private struct FeedForm: View {
  @Environment(FeedStore.self) private var feeds
  @Environment(\.dismiss) private var dismiss
  let feed: Feed?
  @State private var address = ""
  @State private var filter = ""
  @FocusState private var isTyping: Bool

  var body: some View {
    NavigationStack {
      Form {
        if feed == nil {
          Section {
            TextField("Feed URL", text: $address, prompt: Text(verbatim: "https://example.org/rss"))
              .keyboardType(.URL)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .focused($isTyping)
            PasteButton(payloadType: String.self) { address = $0.first ?? "" }.buttonBorderShape(.capsule)
          }
          .listRowBackground(Color.cardFill)
        }
        Section {
          TextField("Auto-Download", text: $filter, prompt: Text("Optional keywords")).autocorrectionDisabled()
        } header: {
          Text("Auto-Download")
        } footer: {
          Text("New items whose titles contain all of these words are downloaded without asking.")
        }
        .listRowBackground(Color.cardFill)
        if let feed {
          Section {
            Button("Unsubscribe", role: .destructive) {
              feeds.remove(feed.id)
              dismiss()
            }
            .disabled(!feeds.canChange)
          }
          .listRowBackground(Color.cardFill)
        }
      }
      .canvasForm()
      .navigationTitle(feed?.title ?? String(localized: "Add Feed"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
      .barsOnTop()
      .safeAreaInset(edge: .bottom) {
        BigButton(title: feed == nil ? "Subscribe" : "Save", action: save)
          .disabled((feed == nil && URL(string: address)?.scheme?.hasPrefix("http") != true) || !feeds.canChange)
      }
    }
    .presentationDetents([.medium, .large])
    .whenOpened {
      filter = feed?.autoDownloadFilter ?? ""
      isTyping = feed == nil
    }
  }

  private func save() {
    if let feed {
      feeds.updateFilter(feed.id, filter: filter)
    } else if let url = URL(string: address.trimmingCharacters(in: .whitespaces)) {
      let filter = filter
      Task { await feeds.addFeed(url: url, filter: filter) }
    }
    Haptics.play(.success)
    dismiss()
  }
}
