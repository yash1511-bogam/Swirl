import CloudStorage
import SwiftUI
import TorrentEngine

/// The whole app: tabs on a phone, a sidebar on an iPad, and what opens on top of them.
struct RootView: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(FeedStore.self) private var feeds
  @Environment(MediaStore.self) private var media
  @Environment(CloudStore.self) private var cloud
  @Environment(Navigator.self) private var navigator
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.isUnfolded) private var isUnfolded
  @Environment(\.hasTwoSides) private var hasTwoSides
  @Environment(\.isStacked) private var isStacked
  @Environment(\.rail) private var rail
  @Environment(\.hasRow) private var hasRow
  @Namespace private var glass
  @State private var arranging: Task<Void, Never>?

  /// The iPad's sidebar has every filter, label and tracker. On the inner display of a phone that folds, they're above the list, as on
  /// the outer one, and its rail has room for the tabs only.
  private var hasLists: Bool { sizeClass == .regular && !isUnfolded && rail == nil }
  /// A transfer's page has a bar of its own in that place.
  private var showsCapsule: Bool { navigator.isSelecting || (!app.active.isEmpty && navigator.transfers.isEmpty && !(navigator.isComposing && navigator.place == .tab(.media))) }

  /// The capsule that the overview grows out of: that of a page's row, or the system's.
  private var overviewSource: AnyHashable {
    if let source = navigator.overviewSource { AnyHashable(source) } else { AnyHashable("overview") }
  }

  var body: some View {
    @Bindable var navigator = navigator
    TabView(selection: Binding(get: { navigator.place }, set: choose)) {
      Tab(AppTab.transfers.title, systemImage: AppTab.transfers.symbol, value: Place.tab(.transfers)) { TransfersScreen() }
      if hasLists { lists }
      Tab(AppTab.media.title, systemImage: AppTab.media.symbol, value: Place.tab(.media)) { MediaScreen() }
        .badge(media.items.count { $0.isActive } + (store.servers?.mirror?.web ?? app.web).downloads.count { $0.isActive })
      Tab(AppTab.cloud.title, systemImage: AppTab.cloud.symbol, value: Place.tab(.cloud)) { CloudScreen() }
      Tab(AppTab.feeds.title, systemImage: AppTab.feeds.symbol, value: Place.tab(.feeds)) { FeedsScreen() }
        .badge(feeds.unreadCount)
      if hasLists { others }
      Tab(AppTab.settings.title, systemImage: AppTab.settings.symbol, value: Place.tab(.settings)) { SettingsScreen() }
    }
    .tabViewStyle(.sidebarAdaptable)
    // Our row stays above the tabs, so they stay, too.
    .tabBarMinimizeBehavior(hasRow ? .never : .onScrollDown)
    .modifier(BottomCapsule(app: app, isShown: showsCapsule && !hasRow, isSystem: !hasRow, glass: glass))
    .environment(\.overviewZoom, glass)
    .tabViewSidebarFooter { StorageBar().shares(app) }
    // This iPad or a paired server, whose transfers the lists show: Remote/ServerScreens.swift.
    .tabViewSidebarHeader { SourceMenu().shares(app) }
    .overlay(alignment: .top) { ToastView(navigator: navigator).besideTheFold(.top, alignment: .top) }
    .fullScreenCover(isPresented: $navigator.showsOverview) {
      SessionOverview().navigationTransition(.zoom(sourceID: overviewSource, in: glass))
    }
    .modifier(Sheets())
    // A page's files are chosen in Downloads, wherever the page was opened (Media/WebLinkCard.swift).
    .showsPageOffers()
    .dropDestination(for: URL.self) { urls, _ in
      Haptics.play(.land)
      store.open(urls)
      return !urls.isEmpty
    }
    .onChange(of: navigator.place) { old, new in
      // A window that gets too narrow loses the sidebar's lists. That isn't going anywhere else.
      if !hasLists, case .list = old { return }
      follow(new)
    }
    .onChange(of: store.sidebarSelection) { _, new in follow(new) }
    .onChange(of: hasLists, initial: true) { _, hasLists in
      navigator.hasSidebar = hasLists
      if !hasLists, case .list = navigator.place { navigator.place = .tab(.transfers) }
    }
    .onChange(of: hasTwoSides && (sizeClass == .regular || isStacked), initial: true) { _, hasRoom in
      arranging?.cancel()
      if hasRoom { arrange(beside: true) } else if navigator.opensBeside { arrangeWhenClosed() }
    }
    .onChange(of: navigator.transfers) { if navigator.opensBeside { putBeside() } }
  }

  /// Only a finger comes through here. Code sets the place directly, and that isn't felt.
  private func choose(_ place: Place) {
    if place != navigator.place { Haptics.play(.tick) }
    navigator.place = place
  }

  // MARK: Opening and closing the phone

  /// The transfer that's open stays open: beside the list on the inner display, and on a page of its own on the outer one and where the
  /// inner one is held upright, which is too narrow for both.
  private func arrange(beside: Bool) {
    guard beside != navigator.opensBeside else { return }
    if beside {
      putBeside()
    } else if let id = store.singleSelection?.id, !navigator.isSelecting, !navigator.isReordering {
      navigator.transfers = [id]
      store.selection = []
    }
    navigator.opensBeside = beside
  }

  /// The window is still on its way to its new size at this moment. A page that opens in the middle of that would keep the old one.
  private func arrangeWhenClosed() {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let change = scenes.first { $0.keyWindow != nil }?.keyWindow?.rootViewController?.transitionCoordinator
    arranging = Task {
      if let change {
        await withCheckedContinuation { end in
          if !change.animate(alongsideTransition: nil, completion: { _ in end.resume() }) { end.resume() }
        }
      }
      try? await Task.sleep(for: .milliseconds(change == nil ? 500 : 100))
      guard !Task.isCancelled else { return }
      var atOnce = Transaction()
      atOnce.disablesAnimations = true
      withTransaction(atOnce) { arrange(beside: false) }
    }
  }

  private func putBeside() {
    guard let id = navigator.transfers.last else { return }
    store.selection = [id]
    navigator.transfers = []
  }

  // MARK: The iPad's sidebar

  @TabContentBuilder<Place> private var lists: some TabContent<Place> {
    TabSection("Transfers") {
      ForEach(TransferFilter.allCases.filter { $0 != .all }) { filter in
        list(filter.title, filter.systemImage, store.filterCounts[filter] ?? 0, .filter(filter))
      }
    }
    .tabPlacement(.sidebarOnly)
  }

  @TabContentBuilder<Place> private var others: some TabContent<Place> {
    TabSection("Categories") {
      ForEach(store.shownCategories.categories, id: \.id) { list($0.name, "folder", store.shownCategories.counts[$0.id] ?? 0, .category($0.id)) }
    }
    .hidden(store.shownCategories.categories.isEmpty)
    .tabPlacement(.sidebarOnly)
    TabSection("Labels") {
      ForEach(store.labels, id: \.name) { list($0.name, "tag", $0.count, .label($0.name)) }
    }
    .hidden(store.labels.isEmpty)
    .tabPlacement(.sidebarOnly)
    TabSection("Trackers") {
      ForEach(store.trackers.prefix(12), id: \.host) { list($0.host, "antenna.radiowaves.left.and.right", $0.count, .tracker($0.host)) }
    }
    .hidden(store.trackers.isEmpty)
    .tabPlacement(.sidebarOnly)
  }

  private func list(_ title: String, _ symbol: String, _ count: Int, _ item: SidebarItem) -> some TabContent<Place> {
    Tab(title, systemImage: symbol, value: Place.list(item)) { TransfersScreen() }.badge(count)
  }

  // MARK: Keeping up

  /// What the list shows follows the tab that was chosen.
  private func follow(_ place: Place) {
    navigator.isAdding = false
    if navigator.isSelecting { navigator.stopSelecting() }
    switch place {
    case .list(let item): store.sidebarSelection = item
    case .tab(.transfers): if hasLists || store.sidebarSelection?.isTransferList != true { store.sidebarSelection = .filter(.all) }
    default: break
    }
  }

  /// Code shared with the Mac says where to go by choosing something in its sidebar.
  private func follow(_ item: SidebarItem?) {
    switch item {
    case .media: navigator.open(.media)
    case .feeds, .feed: navigator.open(.feeds)
    case .cloud:
      navigator.open(.cloud)
      navigator.cloud = []
    case .cloudAccount(let id):
      navigator.open(.cloud)
      let path = cloud.shownFolder?.account == id ? cloud.shownFolder?.path ?? "" : ""
      navigator.cloud = CloudLocation.way(to: path, in: id)
      cloud.shownFolder = nil
    default: return
    }
    store.sidebarSelection = .filter(.all)
  }
}

extension CloudLocation {
  /// Every folder on the way to one, so that going back leads through them.
  static func way(to path: String, in account: UUID) -> [CloudLocation] {
    let parts = path.split(separator: "/").map(String.init)
    return [CloudLocation(account: account, path: "")] + parts.indices.map { CloudLocation(account: account, path: parts[...$0].joined(separator: "/")) }
  }
}

/// The capsule above the tab bar, while there's something to show in it. Where the row at the bottom is ours, it's in there.
private struct BottomCapsule: ViewModifier {
  let app: AppModel
  let isShown: Bool
  let isSystem: Bool
  let glass: Namespace.ID

  func body(content: Content) -> some View {
    if #available(iOS 26.1, *) {
      content.tabViewBottomAccessory(isEnabled: isShown) { capsule }
    } else if !isSystem {
      content
    } else {
      content.tabViewBottomAccessory { capsule }
    }
  }

  private var capsule: some View { OverviewCapsule().matchedTransitionSource(id: "overview", in: glass).shares(app) }
}

/// A few words that come down from the top and leave again by themselves.
private struct ToastView: View {
  let navigator: Navigator

  var body: some View {
    ZStack {
      if let toast = navigator.toast {
        ToastLabel(toast: toast, navigator: navigator)
          .id(toast.id)
          .transition(Motion.isReduced ? .opacity : .move(edge: .top).combined(with: .opacity))
      }
    }
  }
}

/// It follows the finger, and a push takes it away at once: to the left, to the right, or back up.
private struct ToastLabel: View {
  let toast: Navigator.Toast
  let navigator: Navigator
  @State private var pull = CGSize.zero
  @State private var isSideways: Bool?
  @State private var width: CGFloat = 300

  var body: some View {
    words
      .font(.subheadline.weight(.semibold))
      .padding(.horizontal, 16)
      .frame(minHeight: 44)
      // Solid, since it passes over glass buttons.
      .background(Color.cardFill, in: .capsule)
      .overlay { Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 0.75) }
      .shadow(color: .black.opacity(0.18), radius: 16, y: 8)
      .contentShape(.capsule)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
      .offset(pull)
      .opacity(1 - min(abs(pull.width) / (width * 1.4), 1))
      .gesture(drag)
      .accessibilityAction(.escape) { navigator.dismissToast() }
      .accessibilityIdentifier("toast")
      .padding(.top, 8)
      .padding(.horizontal, 24)
  }

  private var words: some View {
    HStack(spacing: 12) {
      Label(toast.text, systemImage: toast.symbol).contentTransition(.numericText())
      // Such as Undo, which also answers ⌘Z on a keyboard.
      if let action = toast.action {
        Button(action.title) {
          navigator.dismissToast()
          action.run()
        }
        .fontWeight(.bold)
        .foregroundStyle(.tint)
        .keyboardShortcut(action.key)
        .frame(minHeight: 44)
        .contentShape(.rect)
      }
    }
  }

  private var drag: some Gesture {
    DragGesture(minimumDistance: 4, coordinateSpace: .global)
      .onChanged { value in
        if isSideways == nil {
          isSideways = abs(value.translation.width) >= abs(value.translation.height)
          navigator.holdToast(true)
        }
        // Down there's nothing, which can be felt.
        let up = value.translation.height
        pull = isSideways == true ? CGSize(width: value.translation.width, height: 0) : CGSize(width: 0, height: up < 0 ? up : Motion.rubber(up, limit: 12))
      }
      .onEnded { value in
        let wasSideways = isSideways == true
        isSideways = nil
        let speed = wasSideways ? value.velocity.width : value.velocity.height, along = wasSideways ? pull.width : pull.height
        // A flick, or a centimetre at any speed. Someone who turns back wants to keep it.
        let turnsBack = abs(speed) > 100 && speed * along < 0
        let isPushed = !turnsBack && (wasSideways ? abs(speed) > 250 || abs(along) > 48 : along < 0 && (speed < -250 || along < -24))
        let goal: CGFloat = !isPushed ? 0 : wasSideways ? (along < 0 ? -1 : 1) * (width + 80) : -170
        withAnimation(Motion.release(velocity: speed, distance: goal - along)) { pull = wasSideways ? CGSize(width: goal, height: 0) : CGSize(width: 0, height: goal) }
        guard goal != 0 else { return navigator.holdToast(false) }
        Haptics.play(.tick)
        Task {
          try? await Task.sleep(for: .milliseconds(220))
          // Another one may have come meanwhile.
          if navigator.toast?.id == toast.id { navigator.dismissToast() }
        }
      }
  }
}

/// Everything that opens over the tabs.
private struct Sheets: ViewModifier {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @State private var newLabel = ""
  @State private var newName = ""

  func body(content: Content) -> some View {
    @Bindable var store = store
    @Bindable var navigator = navigator
    content
      .sheet(item: Binding(get: { store.pendingTorrents.first }, set: { if $0 == nil, !store.pendingTorrents.isEmpty { store.pendingTorrents.removeFirst() } })) {
        // On this device or on a paired server: ServerScreens.swift.
        PendingTorrentScreen(pending: $0)
      }
      .sheet(isPresented: $store.isAddingMagnet) { MagnetLinkScreen() }
      // Pairing with a server, and naming a folder there.
      .remoteScreens()
      // Edit Transfers, for many at once.
      .transferEditSheets()
      // What SSH servers ask while signing in, such as a code. A connection form shows them over itself.
      .shellQuestions()
      .sheet(isPresented: $store.isCreatingTorrent) { CreateTorrentSheet() }
      .sheet(isPresented: $navigator.showsFilters) { FilterSheet() }
      .sheet(isPresented: $navigator.showsHelp) { NavigationStack { HelpPage(isSheet: true).navigationTitle("Swirl Help").navigationBarTitleDisplayMode(.inline) } }
      .fullScreenCover(item: $navigator.player) { PlayerScreen(request: $0) }
      #if DEBUG
      .fullScreenCover(isPresented: $navigator.showsWidgetGallery) { WidgetGallery() }
      #endif
      .background {
        // Each kind of picker needs a view of its own.
        Color.clear
          .fileImporter(isPresented: $navigator.isPickingTorrent, allowedContentTypes: [.torrent], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { store.open(urls) }
          }
        Color.clear
          .fileImporter(
            isPresented: Binding(get: { store.moveTarget != nil }, set: { if !$0 { store.moveTarget = nil } }), allowedContentTypes: [.folder]
          ) { [target = store.moveTarget] result in
            if case .success(let url) = result, let target { CategoryMoves.moveFiles(target, to: url, store: store, navigator: navigator) }
          }
      }
      // An alert rather than a confirmation dialog, which would point at whatever happens to be in the middle.
      .alert(
        removalTitle, isPresented: Binding(get: { store.removalRequest != nil }, set: { if !$0 { store.removalRequest = nil } }),
        presenting: store.removalRequest
      ) { request in
        // Deleting a server's data needs the right to manage it, and a server's transfers need the right to control them.
        let mayDelete = store.canDeleteShownData
        // An unfinished file in the cloud goes either way: nothing could continue it.
        if !request.deleteData, store.canControlShown {
          Button("Remove", role: .destructive) { remove(request.ids, deleteData: store.isInCloud(request.ids) && mayDelete) }
        }
        if mayDelete { Button("Remove and Delete Data", role: .destructive) { remove(request.ids, withFiles: true) } }
        Button("Cancel", role: .cancel) {}
      } message: { request in
        Text(removalDetail(request))
      }
      .alert("New Label", isPresented: Binding(get: { store.labelEditorTarget != nil }, set: { if !$0 { store.labelEditorTarget = nil } })) {
        TextField("Label Name", text: $newLabel, prompt: Text("Linux ISOs"))
        Button("Add") { [target = store.labelEditorTarget] in
          let name = newLabel.trimmingCharacters(in: .whitespaces)
          if !name.isEmpty, let target { store.setLabels(target, adding: name) }
          newLabel = ""
        }
        Button("Cancel", role: .cancel) { newLabel = "" }
      }
      .alert("Rename", isPresented: Binding(get: { store.renameTarget != nil }, set: { if !$0 { store.renameTarget = nil } })) {
        TextField("Name", text: $newName)
        Button("Rename") { [target = store.renameTarget] in if let target { rename(target.id) } }
        Button("Cancel", role: .cancel) {}
      }
      .onChange(of: store.renameTarget?.id) { newName = store.renameTarget?.name ?? "" }
      .alert(
        store.presentedError?.title ?? "", isPresented: Binding(get: { store.presentedError != nil }, set: { if !$0 { store.presentedError = nil } }),
        presenting: store.presentedError
      ) { _ in
        Button("OK") {}
      } message: {
        Text($0.message)
      }
      .onChange(of: store.presentedError?.id) { _, new in if new != nil { Haptics.play(.failure) } }
      // Before files are deleted for good. Taking something off the list can be undone by adding it again.
      .onChange(of: store.removalRequest?.id) { if store.removalRequest?.deleteData == true { Haptics.play(.warning) } }
      .onChange(of: store.isImportingTorrentFile) { _, isAsked in
        guard isAsked else { return }
        store.isImportingTorrentFile = false
        navigator.isPickingTorrent = true
      }
  }

  private func removalDetail(_ request: RemovalRequest) -> LocalizedStringKey {
    if let remote = store.remote {
      return request.deleteData
        ? "The files are deleted on “\(remote.name)”. You can’t undo this." : "Downloaded files stay on “\(remote.name)”. You can add the torrent again later."
    }
    if store.isInCloud(request.ids) {
      return request.deleteData
        ? "The files are deleted from your cloud storage right away. You can’t undo this."
        : "Finished files stay in your cloud storage unless you delete them too, which you can’t undo."
    }
    if !request.deleteData { return "Downloaded files stay where they are. You can add the torrent again later." }
    return store.reachesCloud(request.ids)
      ? "The files are deleted from this device and from your cloud storage. You can’t undo this."
      : "The downloaded files are deleted from this device. You can’t undo this."
  }

  private func remove(_ ids: [TorrentID], deleteData: Bool = false, withFiles: Bool = false) {
    if withFiles { Task { await store.removeWithFiles(ids) } } else { store.remove(ids, deleteData: deleteData) }
    navigator.transfers.removeAll { ids.contains($0) }
    if navigator.isSelecting { navigator.stopSelecting() }
  }

  private func rename(_ id: TorrentID) {
    let name = newName.trimmingCharacters(in: .whitespaces)
    guard !name.isEmpty else { return }
    Task {
      do { try await store.rename(id, to: name) } catch {
        store.presentedError = PresentedError(title: String(localized: "Couldn’t Rename the File"), message: error.localizedDescription)
      }
    }
  }

  private var removalTitle: String {
    guard let request = store.removalRequest else { return "" }
    if request.names.count == 1 { return String(localized: "Remove “\(request.names[0])”?") }
    return String(localized: "Remove \(request.names.count) Transfers?")
  }
}
