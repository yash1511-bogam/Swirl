import SwiftUI

/// New torrents as they're published. Swipe right to download, left to mark as read.
struct FeedsScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @State private var chosen: UUID?
  @State private var search = ""
  @State private var openRow: String?
  @State private var editing: Feed?
  @State private var halves: Halves?
  @Environment(\.isStacked) private var isStacked
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    @Bindable var store = store
    let items = feeds.items(for: chosen).filter { search.isEmpty || $0.title.localizedStandardContains(search) }
    NavigationStack {
      Group {
        if feeds.feeds.isEmpty { nothing.aboveTheRow() } else { list(items).softBottomEdge() }
      }
      .onCanvas()
      .floatingAdd(!feeds.feeds.isEmpty)
      .tabTitle(AppTab.feeds.title, hasButtons: !feeds.feeds.isEmpty)
      .searchField($search, prompt: "Search Feeds", isShown: !feeds.feeds.isEmpty)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          if !feeds.feeds.isEmpty {
            Button("Mark All as Read", systemImage: "checkmark") { Motion.run { feeds.markAllRead(chosen) } }
              .disabled(items.allSatisfy(\.isRead))
          }
        }
      }
    }
    .bottomRow(adds: !feeds.feeds.isEmpty, halves: $halves)
    .asColumn()
    #if DEBUG
    .onAppear {
      if Demo.value("-screen") == "feed" { chosen = feeds.feeds.first?.id }
      if Demo.value("-screen") == "feed-edit" { editing = feeds.feeds.first }
    }
    #endif
    .sheet(isPresented: $store.isAddingFeed) { FeedForm(feed: nil) }
    .sheet(item: $editing) { FeedForm(feed: $0) }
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
      }
      .centredInFreeSpace()
    }
    .scrollBounceBehavior(.basedOnSize)
    .besideTheFold(.bottom, flat: true)
  }

  @ViewBuilder private func list(_ items: [FeedItem]) -> some View {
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
    .refreshable { await feeds.refreshAll() }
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
            Button("Automatic Downloads…", systemImage: "bolt") { editing = feed }
            Button("Mark All as Read", systemImage: "checkmark") { feeds.markAllRead(feed.id) }
            Button("Unsubscribe", systemImage: "trash", role: .destructive) { Motion.run { feeds.remove(feed.id) } }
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
    if let feed = chosen.flatMap(feeds.feed) { rule(feed).keepsToTheFirstSide() }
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
      ForEach(shown) { FeedCard(item: $0, feedTitle: feeds.feed($0.feedID)?.title ?? "", openRow: $openRow, lines: lines) }
    }
  }

  private func rule(_ feed: Feed) -> some View {
    Button { editing = feed } label: {
      HStack(spacing: 12) {
        Image(systemName: "bolt.fill").foregroundStyle(.tint)
        Text(feed.autoDownloadFilter.isEmpty ? String(localized: "Choose what downloads automatically") : String(localized: "Downloads “\(feed.autoDownloadFilter)” automatically"))
          .font(.subheadline)
          .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
      }
      .padding(16)
      .card(radius: 18)
    }
    .buttonStyle(.press)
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
  /// Margins, the dot, the button, and what's between them.
  static let besideTitle: CGFloat = 16 + 9 + 12 + 12 + Metrics.touch + 16

  private var canDownload: Bool { !item.isDownloaded && (item.torrentURL != nil || item.link != nil) }

  var body: some View {
    SwipeRow(
      id: item.id, openRow: $openRow, radius: 20,
      leading: canDownload ? [SwipeAction(id: "download", title: downloadTitle, symbol: "arrow.down", tint: .download, perform: download)] : [],
      trailing: [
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
        if openRow != nil { openRow = nil } else { Motion.run(Motion.light) { feeds.mark(item, read: true) } }
      }
      .contextMenu {
        if canDownload { Button(downloadTitle, systemImage: "arrow.down", action: download) }
        Button(item.isRead ? "Mark as Unread" : "Mark as Read", systemImage: item.isRead ? "circle.fill" : "checkmark") { feeds.mark(item, read: !item.isRead) }
        if let link = item.webPage { Button("Open in Browser", systemImage: "safari") { UIApplication.shared.open(link) } }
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
        BigButton(title: feed == nil ? "Subscribe" : "Save", action: save).disabled(feed == nil && URL(string: address)?.scheme?.hasPrefix("http") != true)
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
