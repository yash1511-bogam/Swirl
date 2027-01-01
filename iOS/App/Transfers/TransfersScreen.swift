import SwiftUI
import TorrentEngine

/// The transfers: cards that can be opened, swiped, held, chosen by the handful and put in another order.
struct TransfersScreen: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(AppSettings.self) private var settings
  @Environment(PhoneSettings.self) private var phone
  @Environment(Conditions.self) private var conditions
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.folds) private var folds
  @Environment(\.isUnfolded) private var isUnfolded
  @Environment(\.isBent) private var isBent
  @Environment(\.isStacked) private var isStacked
  /// Opened because the device was half folded, and not by a finger.
  @State private var openedByFolding: TorrentID?
  @Environment(\.dynamicTypeSize) private var typeSize
  @Namespace private var zoom

  @State private var openRow: TorrentID?
  @State private var frames: [TorrentID: CGRect] = [:]
  @State private var sweep: Sweep?
  @State private var isReordering = false
  @State private var width: CGFloat = .infinity
  @State private var halves: Halves?

  /// Half of an iPhone's inner display is too narrow for details beside the list, whatever its size class, and so is all of it when it's
  /// held upright.
  private var isWide: Bool { isStacked || (sizeClass == .regular && width >= (isUnfolded ? 760 : 600)) }

  var body: some View {
    @Bindable var store = store
    @Bindable var navigator = navigator
    let rows = store.visibleTorrents.sorted(by: phone.sort, descending: phone.sortsDescending, categories: store.shownCategories)
    NavigationStack(path: Binding(get: { navigator.opensBeside ? [] : navigator.transfers }, set: { navigator.transfers = $0 })) {
      Group {
        if store.hasLoaded, store.torrents.isEmpty { EmptyTransfers().aboveTheRow() } else { list(rows).softBottomEdge() }
      }
      .onCanvas()
      .floatingAdd(adds)
      // The system leaves room for its rail in here, though that's on the other side of the panel.
      .ignoresSafeArea(.container, edges: folds && wantsPanel && !isStacked ? .trailing : [])
      .tabTitle(title, hasButtons: true)
      .searchField($store.searchText, prompt: "Search Transfers", isShown: !store.torrents.isEmpty && !isReordering)
      .searchPresentationToolbarBehavior(.avoidHidingContent)
      .toolbar { toolbar }
      .keepsButtons(navigator.isSelecting || isReordering)
      .navigationDestination(for: TorrentID.self) { id in
        TransferPage(id: id).navigationTransition(.zoom(sourceID: id, in: zoom))
      }
    }
    // Above a transfer, the row at the bottom of the display is that one's.
    .bottomRow(
      adds: adds, isShown: navigator.opensBeside ? !(isStacked && wantsPanel) : navigator.transfers.isEmpty,
      hidesTabs: !navigator.opensBeside && !navigator.transfers.isEmpty, halves: $halves
    )
    .modifier(Panel(isShown: wantsPanel) { store.selection = [] })
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    .onChange(of: isReordering) { navigator.isReordering = isReordering }
    .onChange(of: phone.sort) { stopReordering() }
    .onChange(of: isBent, initial: true) { _, isBent in if isBent { fillSecondSide(rows) } else { emptySecondSide() } }
    #if DEBUG
    .onAppear { if Demo.value("-screen") == "reorder" { startReordering() } }
    #endif
    .onChange(of: rows.map(\.id)) { _, ids in frames = frames.filter { ids.contains($0.key) } }
  }

  private var title: String {
    if navigator.isSelecting { return navigator.selected.count == 1 ? String(localized: "1 selected") : String(localized: "\(navigator.selected.count) selected") }
    if isReordering { return String(localized: "Queue") }
    return store.sidebarSelection == .filter(.all) ? AppTab.transfers.title : store.sectionTitle
  }

  /// The iPad shows details beside the list instead of on a page of their own.
  private var wantsPanel: Bool { isWide && store.singleSelection != nil && !navigator.isSelecting && !isReordering }

  /// Half folded, there's always something on either side: the first transfer, if none is open.
  private func fillSecondSide(_ rows: [TorrentSnapshot]) {
    guard store.selection.isEmpty, navigator.transfers.isEmpty, !navigator.isSelecting, !isReordering, let first = rows.first?.id else { return }
    openedByFolding = first
    Motion.run { store.selection = [first] }
  }

  /// It goes away again, unless it was chosen or another one was meanwhile.
  private func emptySecondSide() {
    if let id = openedByFolding, store.selection == [id] { Motion.run { store.selection = [] } }
    openedByFolding = nil
  }

  /// An empty page has the same choices in the middle already.
  private var adds: Bool { !navigator.isSelecting && !isReordering && !store.torrents.isEmpty }

  // MARK: The list

  private func list(_ rows: [TorrentSnapshot]) -> some View {
    let spacing = settings.compactRows ? 8 : Metrics.cardSpacing
    return ScrollViewReader { page in
      ScrollView {
        LazyVStack(spacing: spacing) {
          if !isReordering {
            // A paired server that can't be reached, or whose transfers may be old.
            ServerBannerCard().keepsToTheFirstSide()
            // Above a server's transfers what holds back the server's, which its statistics say; this device's own otherwise.
            if let reason = store.remote == nil ? conditions.reason : store.statistics.waiting {
              ConditionsNotice(reason: reason, isHere: store.remote == nil).transition(.pop)
            }
            if phone.greets, store.searchText.isEmpty, !navigator.isSelecting, store.sidebarSelection == .filter(.all) {
              Greeting().keepsToTheFirstSide().transition(.opacity)
            }
            FilterBar().keepsToTheFirstSide()
          }
          if rows.isEmpty, store.hasLoaded { nothingHere }
          if isReordering {
            // The handles stay near what they move.
            ReorderableQueue(rows: rows).frame(maxWidth: halves == nil ? nil : Metrics.readable)
          } else {
            let sides = folds && wantsPanel ? nil : halves
            CardColumns(halves: sides, spacing: spacing) {
              let room = sides.flatMap { settings.compactRows ? nil : room(for: rows, in: $0) }
              ForEach(rows) { row($0, rows, room: room) }
            }
          }
        }
        .padding(.horizontal, Metrics.margin)
        .endOfList(adds: adds)
        .moves(with: rows.map(\.id))
        .moves(with: conditions.reason == nil)
        .coordinateSpace(.named("list"))
        .gesture(
          TwoFingerPan(isEnabled: !isReordering, onBegan: { beginSweep(at: $0, rows) }, onChanged: { sweep(to: $0, rows) }, onEnded: { sweep = nil }))
      }
      .scrollDismissesKeyboard(.immediately)
      .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
      // With details beside it, the list has one column instead of two. The chosen card stays in sight.
      .onChange(of: halves) { if let id = store.singleSelection?.id { Task { page.scrollTo(id) } } }
    }
  }

  @ViewBuilder private var nothingHere: some View {
    if store.searchText.isEmpty {
      ContentUnavailableView(
        "No \(store.sectionTitle)", systemImage: "tray", description: Text("Transfers appear here when they match this filter.")
      )
      .centredInFreeSpace()
    } else {
      ContentUnavailableView.search(text: store.searchText).centredInFreeSpace()
    }
  }

  private func room(for rows: [TorrentSnapshot], in sides: Halves) -> TransferCard.Room {
    let lines = TextRoom(typeSize: typeSize, style: .headline)
      .lines(for: rows.map(\.name), in: sides, beside: TransferCard.besideName, most: typeSize.isAccessibilitySize ? 4 : 2)
    return TransferCard.Room(name: lines, labels: rows.contains { !$0.labels.isEmpty })
  }

  private func row(_ torrent: TorrentSnapshot, _ rows: [TorrentSnapshot], room: TransferCard.Room?) -> some View {
    let isChosen = navigator.selected.contains(torrent.id)
    return SwipeRow(
      id: torrent.id, openRow: $openRow, isEnabled: !navigator.isSelecting, radius: settings.compactRows ? 18 : Metrics.cardRadius,
      leading: actions(phone.swipeRight, then: .moveToTop, torrent), trailing: actions(phone.swipeLeft, then: .showInFiles, torrent)
    ) {
      TransferCard(
        torrent: torrent, isCompact: settings.compactRows, isChosen: navigator.isSelecting ? isChosen : nil,
        isInspected: isWide && store.selection == [torrent.id], room: room
      )
      .contextMenu { TransferMenu(ids: [torrent.id]) } preview: { TransferPreview(torrent: torrent) }
      .matchedTransitionSource(id: torrent.id, in: zoom) { $0.clipShape(.rect(cornerRadius: Metrics.cardRadius)) }
      .onTapGesture { tap(torrent.id) }
      .accessibilityAction { tap(torrent.id) }
      .accessibilityActions { spokenActions(torrent) }
    }
    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("list")) } action: { frames[torrent.id] = $0 }
    .transition(Motion.isReduced ? .opacity : .asymmetric(insertion: .scale(scale: 0.92).combined(with: .opacity), removal: .scale(scale: 0.86).combined(with: .opacity)))
  }

  @ViewBuilder private func spokenActions(_ torrent: TorrentSnapshot) -> some View {
    // A server's transfer that this device may only look at isn't changed from here.
    if store.canControlShown {
      Button(torrent.canResume ? "Resume" : "Pause") { store.togglePause([torrent.id]) }
      Button("Force Start") { store.forceStart([torrent.id]) }
      Button("Remove") { store.requestRemoval([torrent.id], deleteData: false) }
    }
  }

  private func tap(_ id: TorrentID) {
    if openRow != nil { return openRow = nil }
    if navigator.isSelecting {
      Haptics.play(.tick)
      Motion.run(Motion.light) { navigator.selected.formSymmetricDifference([id]) }
    } else if isWide {
      navigator.section = .general
      openedByFolding = nil
      Motion.run { store.selection = store.selection == [id] ? [] : [id] }
    } else {
      navigator.section = .general
      navigator.transfers = [id]
    }
  }

  // MARK: Swiping

  private func actions(_ first: SwipeChoice, then second: SwipeChoice, _ torrent: TorrentSnapshot) -> [SwipeAction] {
    // A server's transfer that this device may only look at keeps what doesn't change it, and its files are on the server.
    let allowed = [first, second].filter { choice in
      switch choice {
      case .nothing: false
      case .copyMagnetLink: true
      case .showInFiles: store.remote == nil
      case .removeWithData: store.canDeleteShownData
      case .pauseResume, .forceStart, .moveToTop, .verify, .remove: store.canControlShown
      }
    }
    return allowed.reduce(into: [SwipeChoice]()) { if !$0.contains($1) { $0.append($1) } }.map { action($0, torrent) }
  }

  private func action(_ choice: SwipeChoice, _ torrent: TorrentSnapshot) -> SwipeAction {
    let ids = [torrent.id], resumes = torrent.canResume
    let title: String, symbol: String, tint: Color
    switch choice {
    case .pauseResume: (title, symbol, tint) = (resumes ? String(localized: "Resume") : String(localized: "Pause"), resumes ? "play" : "pause", resumes ? .upload : .orange)
    case .forceStart: (title, symbol, tint) = (choice.title, "forward.end", .download)
    case .moveToTop: (title, symbol, tint) = (choice.title, "arrow.up.to.line", .indigo)
    case .verify: (title, symbol, tint) = (String(localized: "Verify"), "checkmark.circle", .checking)
    case .copyMagnetLink: (title, symbol, tint) = (String(localized: "Copy Link"), "link", .teal)
    case .showInFiles: (title, symbol, tint) = (String(localized: "Files"), "folder", .download)
    case .remove: (title, symbol, tint) = (choice.title, "trash", .red)
    case .removeWithData: (title, symbol, tint) = (String(localized: "Delete"), "trash", .red)
    case .nothing: (title, symbol, tint) = ("", "nosign", .gray)
    }
    return SwipeAction(id: choice.rawValue, title: title, symbol: symbol, tint: tint) {
      switch choice {
      case .pauseResume: store.togglePause(ids)
      case .forceStart: store.forceStart(ids)
      case .moveToTop: store.moveInQueue(ids, to: 0)
      case .verify: store.recheck(ids)
      case .copyMagnetLink:
        store.copyMagnetLinks(ids)
        Haptics.play(.success)
        navigator.say(String(localized: "Magnet link copied"), symbol: "link")
      case .showInFiles: store.revealInFinder(ids)
      case .remove: store.requestRemoval(ids, deleteData: false)
      case .removeWithData: store.requestRemoval(ids, deleteData: true)
      case .nothing: break
      }
    }
  }

  // MARK: Two fingers

  /// Rows under two fingers are picked up, or put back if the first one was chosen already.
  private struct Sweep {
    var from: Int
    var picksUp: Bool
    var before: Set<TorrentID>
    var last: Int
  }

  private func index(at point: CGPoint, _ rows: [TorrentSnapshot]) -> Int? {
    rows.firstIndex { row in
      guard let frame = frames[row.id]?.insetBy(dx: -6, dy: -6), frame.minY <= point.y, point.y <= frame.maxY else { return false }
      // Two columns have another card at the same height.
      return halves == nil || (frame.minX <= point.x && point.x <= frame.maxX)
    }
  }

  private func beginSweep(at point: CGPoint, _ rows: [TorrentSnapshot]) {
    guard let index = index(at: point, rows) else { return }
    let isChosen = navigator.selected.contains(rows[index].id)
    Haptics.play(.lift)
    navigator.startSelecting()
    sweep = Sweep(from: index, picksUp: !isChosen, before: navigator.selected, last: -1)
    sweep(to: point, rows)
  }

  private func sweep(to point: CGPoint, _ rows: [TorrentSnapshot]) {
    guard var current = sweep, let index = index(at: point, rows), index != current.last, rows.indices.contains(current.from) else { return }
    // The first row was felt when it was picked up.
    if current.last >= 0 { Haptics.play(.shift) }
    current.last = index
    sweep = current
    let passed = Set(rows[min(current.from, index)...max(current.from, index)].map(\.id))
    Motion.run(Motion.light) { navigator.selected = current.picksUp ? current.before.union(passed) : current.before.subtracting(passed) }
  }

  // MARK: Toolbar

  private func startReordering() {
    phone.sort = .queue
    phone.sortsDescending = false
    store.sidebarSelection = .filter(.all)
    store.searchText = ""
    Motion.run { isReordering = true }
  }

  private func stopReordering() { if isReordering, phone.sort != .queue { Motion.run { isReordering = false } } }

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    @Bindable var settings = settings
    if navigator.isSelecting {
      ToolbarItem(placement: .topBarTrailing) {
        let all = Set(store.visibleTorrents.map(\.id))
        Button(navigator.selected == all ? "Select None" : "Select All") {
          Haptics.play(.tick)
          Motion.run(Motion.light) { navigator.selected = navigator.selected == all ? [] : all }
        }
      }
      ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { navigator.stopSelecting() } }.staysInReach()
    } else if isReordering {
      ToolbarItem(placement: .confirmationAction) {
        Button("Done", systemImage: "checkmark") { Motion.run { isReordering = false } }
      }
      .staysInReach()
    } else {
      // This device or a paired server, whose transfers the list shows: ServerScreens.swift.
      ToolbarItem(placement: .topBarLeading) { SourceMenu() }
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Haptics.play(.tick)
          settings.alternativeSpeedsEnabled.toggle()
        } label: {
          Label("Alternative Speed Limits", systemImage: settings.alternativeSpeedsEnabled ? "tortoise.fill" : "tortoise")
            .foregroundStyle(settings.alternativeSpeedsEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityValue(settings.alternativeSpeedsEnabled ? "On" : "Off")
      }
      ToolbarSpacer(.fixed, placement: .topBarTrailing)
      MoreMenu { more }
    }
  }

  @ViewBuilder private var more: some View {
    @Bindable var settings = settings
    @Bindable var phone = phone
    ControlGroup {
      Button("Pause All", systemImage: "pause.fill") { app.pauseAll() }.disabled(!store.canPauseAny)
      Button("Resume All", systemImage: "play.fill") { app.resumeAll() }.disabled(!store.canResumeAny)
    }
    Section {
      Button("Select", systemImage: "checkmark.circle") { navigator.startSelecting() }
      Button("Change Queue Order", systemImage: "list.number") { startReordering() }
      Button("Filters", systemImage: "line.3.horizontal.decrease") { navigator.showsFilters = true }
    }
    Section {
      Menu {
        Picker("Sort By", selection: $phone.sort) { ForEach(TransferSort.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) } }
        Picker("Order", selection: $phone.sortsDescending) {
          Label("Ascending", systemImage: "arrow.up").tag(false)
          Label("Descending", systemImage: "arrow.down").tag(true)
        }
      } label: {
        Label("Sort By", systemImage: "arrow.up.arrow.down")
        Text(phone.sort.title)
      }
      Toggle("Compact Transfer List", systemImage: "rectangle.compress.vertical", isOn: $settings.compactRows.animation(Motion.considerate(Motion.regular)))
    }
    Section { Button("Swirl Help", systemImage: "questionmark.circle") { navigator.showsHelp = true } }
  }
}

extension [TorrentSnapshot] {
  /// - Parameter categories: The shown device's, whose names order the transfers by category.
  @MainActor func sorted(by sort: TransferSort, descending: Bool, categories: CategoryStore) -> [TorrentSnapshot] {
    func ordered<Value: Comparable>(_ value: (TorrentSnapshot) -> Value) -> [TorrentSnapshot] {
      sorted {
        let a = value($0), b = value($1)
        // The queue keeps equal ones from changing places with every update.
        return a == b ? $0.queuePosition < $1.queuePosition : (descending ? a > b : a < b)
      }
    }
    /// By words, as a person would order them. Without any, transfers come first, as in the Mac's columns.
    func worded(_ words: (TorrentSnapshot) -> String) -> [TorrentSnapshot] {
      sorted {
        let order = words($0).localizedStandardCompare(words($1))
        return order == .orderedSame ? $0.queuePosition < $1.queuePosition : (order == .orderedAscending) != descending
      }
    }
    switch sort {
    case .queue: return ordered(\.queuePosition)
    case .name: return sorted { ($0.name.localizedStandardCompare($1.name) == .orderedAscending) != descending }
    case .progress: return ordered(\.progress)
    case .priority: return ordered(\.priority)
    case .status: return ordered(\.activity.rawValue)
    case .size: return ordered(\.wantedSize)
    case .downloadRate: return ordered(\.downloadRate)
    case .uploadRate: return ordered(\.uploadRate)
    case .eta: return ordered { $0.eta ?? .greatestFiniteMagnitude }
    case .seeds: return ordered(\.connectedSeeds)
    case .peers: return ordered(\.connectedPeers)
    case .ratio: return ordered(\.ratio)
    case .uploaded: return ordered(\.uploadedTotal)
    case .added: return ordered(\.addedDate)
    case .labels: return worded { $0.labels.joined(separator: ",") }
    case .category:
      let names = categories.names
      return worded { $0.category.flatMap { names[$0] } ?? "" }
    }
  }
}

/// The chosen transfer beside the list. On a phone that folds it begins exactly at the fold. The system's own panel doesn't know about
/// that, and sometimes leaves an empty column behind when such a phone is opened or closed.
private struct Panel: ViewModifier {
  let isShown: Bool
  let close: () -> Void
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(\.folds) private var folds
  @Environment(\.hasRow) private var hasRow

  func body(content: Content) -> some View {
    if folds {
      TwoSides(isSplit: isShown) { content } second: { page }
    } else {
      content.inspector(isPresented: Binding(get: { isShown }, set: { if !$0, isShown { close() } })) { page.inspectorColumnWidth(min: 340, ideal: 390, max: 480) }.onCanvas()
    }
  }

  @ViewBuilder private var page: some View {
    if let torrent = store.singleSelection {
      TransferPage(id: torrent.id, isInspector: true).shares(app).environment(\.hasRow, hasRow).id(torrent.id)
    }
  }
}

/// Nothing here yet: the mark, and the ways to begin.
struct EmptyTransfers: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.halves) private var halves

  var body: some View {
    // Opened wide, the words are on one side of the fold and the choices on the other, where a thumb is.
    let sides = halves.map { AnyLayout(HStackLayout(spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: 12))
    ScrollView {
      sides {
        VStack(spacing: 12) {
          LayeredArrow(size: 96)
          Text("No Transfers").font(.title2.weight(.bold))
          Text("Open a torrent file or paste a magnet link to get started.")
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.bottom, halves == nil ? 12 : 0)
        }
        .frame(width: halves?.leading)
        VStack(spacing: 8) {
          choice("Open Torrent File…", "document.badge.plus") { navigator.isPickingTorrent = true }
          choice("Add Magnet Link…", "link.badge.plus") { store.isAddingMagnet = true }
          choice("Download from a Link…", "arrow.down.circle") { store.downloadMedia() }
        }
        .frame(maxWidth: 480)
        .frame(width: halves?.trailing)
      }
      .padding(.horizontal, Metrics.margin)
      .frame(maxWidth: .infinity)
      .containerRelativeFrame(.vertical) { height, _ in height * 0.86 }
    }
    .scrollBounceBehavior(.basedOnSize)
    .besideTheFold(.bottom, isSplit: true)
  }

  private func choice(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: symbol).font(.system(size: 18, weight: .medium)).foregroundStyle(.tint).frame(width: 30)
        Text(title).fontWeight(.medium)
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 16)
      .frame(minHeight: 58)
      .card(radius: 20)
    }
    .buttonStyle(.press)
  }
}
