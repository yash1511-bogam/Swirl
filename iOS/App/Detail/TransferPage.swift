import SwiftUI
import TorrentEngine

/// The six parts of a transfer, as in the Mac's inspector.
enum DetailSection: String, CaseIterable, Identifiable {
  case general, files, peers, trackers, pieces, activity

  var id: String { rawValue }

  var title: String {
    switch self {
    case .general: String(localized: "General")
    case .files: String(localized: "Files")
    case .peers: String(localized: "Peers")
    case .trackers: String(localized: "Trackers")
    case .pieces: String(localized: "Pieces")
    case .activity: String(localized: "Activity")
    }
  }

  var symbol: String {
    switch self {
    case .general: "info.circle"
    case .files: "folder"
    case .peers: "person.2"
    case .trackers: "antenna.radiowaves.left.and.right"
    case .pieces: "square.grid.3x3.fill"
    case .activity: "chart.xyaxis.line"
    }
  }
}

/// Everything about one transfer. The parts lie side by side: swiping moves between them, and the lens in the
/// bar above moves along with the finger.
struct TransferPage: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  @Environment(\.rail) private var rail
  @Environment(\.hasRow) private var hasRowOnLists
  @Environment(\.isPlainPhone) private var isPlainPhone
  @Environment(\.isLeftHanded) private var isLeft
  @Environment(\.isUnfolded) private var isUnfolded
  @Environment(\.hasTabsInRow) private var hasTabsInRow
  @Environment(\.isStacked) private var isStacked
  let id: TorrentID
  /// Beside the list on an iPad, instead of on a page of its own.
  var isInspector = false

  @State private var details: TorrentDetails?
  /// A finger is moving between the parts, rather than code.
  @State private var isTouched = false
  @State private var section: DetailSection? = .general
  /// Between the first part (0) and the last (5), also halfway through a swipe.
  @State private var position: CGFloat = 0
  @State private var headerHeight: CGFloat = 236
  @State private var safeTop: CGFloat = 0
  @State private var scrolled: [DetailSection: CGFloat] = [:]

  /// Closed, the strip beside the page has room for the buttons, since there are no tabs in it, and the page has all of its height.
  private var hasStrip: Bool {
    guard #available(iOS 27.1, *) else { return false }
    return rail != nil && !isUnfolded
  }
  /// On an ordinary phone this page has all of the display, without the tabs below its buttons.
  private var hasRow: Bool { hasRowOnLists && !isPlainPhone }
  /// Beside the list, they're in the row below that.
  private var hasTabs: Bool { hasTabsInRow && (!isInspector || isStacked) }
  private var below: CGFloat {
    let safeArea = Self.homeIndicator
    if !hasRow { return isInspector ? 8 : max(safeArea - 8, 12) }
    return Metrics.belowRow(safeArea, rail: rail) + (isInspector ? 0 : safeArea)
  }
  private var torrent: TorrentSnapshot? { store.torrents.first { $0.id == id } }
  /// Beside the list, the page begins at the fold, and what can be tapped begins a little further away from it.
  private var leading: CGFloat { isInspector && isUnfolded && rail != nil ? 24 : Metrics.margin }
  /// Beside a rail there's no bar above the page. Beside the list, it begins on a line with the buttons there.
  private var top: CGFloat {
    if rail != nil { return isInspector ? 24 : Metrics.margin }
    // The system leaves a little more room below tabs at the top than below the status bar.
    let isBelowTabs = safeTop > (UIDevice.current.userInterfaceIdiom == .pad ? 40 : 64)
    return isInspector && hasRow ? (isBelowTabs ? -10 : 0) : 4
  }
  private static let barHeight: CGFloat = 62
  private static var homeIndicator: CGFloat {
    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.bottom }.first ?? 0
  }

  var body: some View {
    Group {
      if let torrent {
        page(torrent)
      } else {
        ContentUnavailableView("No Transfers", systemImage: "tray").onAppear { if store.hasLoaded, !isInspector { dismiss() } }
      }
    }
    .onCanvas()
    .toolbar(isInspector && !hasTabs ? .automatic : .hidden, for: .tabBar)
    .task(id: id) {
      if section != navigator.section { section = navigator.section }
      // Only while it's on screen.
      while !Task.isCancelled {
        details = await store.details(for: id)
        try? await Task.sleep(for: .seconds(1))
      }
    }
    .onChange(of: torrent == nil) { _, isGone in if isGone, !isInspector { dismiss() } }
    // The part is remembered outside of this page, since opening or closing a phone that folds moves the transfer to another one.
    .onChange(of: section) { if isTouched, let section { navigator.section = section } }
    .onChange(of: navigator.section) { _, new in if new != section { section = new } }
    .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { safeTop = $0 }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { old, _ in if old > 0, section != navigator.section { section = navigator.section } }
  }

  private func page(_ torrent: TorrentSnapshot) -> some View {
    let offset = min(max(scrolled[section ?? .general] ?? 0, 0), headerHeight)
    let isCollapsed = offset > headerHeight * 0.55
    return ZStack(alignment: .top) {
      parts(torrent)
      VStack(spacing: 0) {
        DetailHeader(torrent: torrent)
          .padding(.leading, leading)
          .padding(.trailing, Metrics.margin)
          .padding(.top, top)
          .padding(.bottom, 12)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
          .opacity(1 - Double(offset / headerHeight) * 1.4)
          .scaleEffect(Motion.isReduced ? 1 : 1 - 0.06 * offset / headerHeight, anchor: .top)
        SectionBar(section: $section, position: position) { navigator.section = $0 }
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("sections")
          .padding(.leading, leading)
          .padding(.trailing, Metrics.margin)
      }
      .offset(y: -offset)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if !hasStrip {
        HStack(spacing: Metrics.gap) {
          if hasTabs, isLeft { RowTabs() }
          DetailActions(torrent: torrent, place: hasRow ? .row : .phone)
          if hasTabs, !isLeft { RowTabs() }
        }
        .padding(.leading, leading)
        .padding(.trailing, Metrics.margin)
        .padding(.top, 8)
        .padding(.bottom, below)
        .frame(maxWidth: .infinity)
        .background { BarBackdrop() }
      }
    }
    // The hidden tab bar still claims its place. The bar goes to the very bottom instead.
    .ignoresSafeArea(.container, edges: isInspector || hasStrip ? [] : .bottom)
    // Beside a rail there's no row for a title, and making one while the page scrolls would push everything down.
    .navigationTitle(isCollapsed && rail == nil ? torrent.name : "")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if !isInspector {
        MoreMenu { TransferMenu(ids: [id], isOnDetailPage: true) }
      }
      if hasStrip {
        if #available(iOS 27.1, *) {
          ToolbarItem(placement: .bottomBar) { DetailActions(torrent: torrent, place: .strip) }.axisBehavior(.verticalPreferred)
        }
      }
    }
  }

  private func parts(_ torrent: TorrentSnapshot) -> some View {
    ScrollView(.horizontal) {
      LazyHStack(spacing: 0) {
        ForEach(DetailSection.allCases) { part in
          ScrollView {
            Group {
              if let details, details.snapshot.id == torrent.id {
                switch part {
                case .general: GeneralPart(torrent: torrent, details: details)
                case .files: FilesPart(torrent: torrent, files: details.files)
                case .peers: PeersPart(torrent: torrent, peers: details.peers)
                case .trackers:
                  VStack(spacing: 20) {
                    TrackersPart(torrent: torrent, trackers: details.trackers)
                    // Web servers with the torrent's files: WebSeedParts.swift.
                    WebSeedsPart(torrent: torrent, seeds: details.webSeeds, isOff: details.webSeedsAreOff)
                  }
                case .pieces: PiecesPart(torrent: torrent, pieces: details.pieces)
                case .activity: ActivityPart(details: details)
                }
              } else {
                ProgressView().padding(.top, 60).frame(maxWidth: .infinity)
              }
            }
            .frame(maxWidth: Metrics.readable)
            .padding(.leading, leading)
            .padding(.trailing, Metrics.margin)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
          }
          .contentMargins(.top, headerHeight + Self.barHeight, for: .scrollContent)
          .contentMargins(.top, headerHeight + Self.barHeight, for: .scrollIndicators)
          .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, new in scrolled[part] = new }
          .scrollDismissesKeyboard(.interactively)
          // A hard one would be a stripe across the empty space below the tabs of an iPad.
          .scrollEdgeEffectStyle(.soft, for: .top)
          .containerRelativeFrame(.horizontal)
          .id(part)
        }
      }
      .scrollTargetLayout()
    }
    .scrollIndicators(.hidden)
    .scrollEdgeEffectStyle(.soft, for: .top)
    .scrollTargetBehavior(.paging)
    .scrollPosition(id: $section)
    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x / max($0.containerSize.width, 1) } action: { _, new in position = new }
    .onScrollPhaseChange { _, phase in if phase == .interacting { isTouched = true } else if phase == .idle { isTouched = false } }
    .onChange(of: section) { if isTouched { Haptics.play(.tick) } }
    .endsBeforeRail()
  }
}

/// The name, how far it is, and the numbers that change.
private struct DetailHeader: View {
  let torrent: TorrentSnapshot
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let value = torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 16) {
        ProgressRing(value: value, tint: TransferStatusText.tint(torrent.activity), lineWidth: 8).frame(width: 82, height: 82)
        VStack(alignment: .leading, spacing: 4) {
          Text(torrent.name)
            .font(.title3.weight(.bold))
            .lineLimit(typeSize.isAccessibilitySize ? 5 : 3)
            .minimumScaleFactor(0.8)
            .textSelection(.enabled)
          Label(TransferStatusText.describe(torrent), systemImage: TransferStatusText.symbol(torrent.activity))
            .labelStyle(TightLabelStyle())
            .font(.subheadline)
            .foregroundStyle(torrent.activity == .error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .lineLimit(3)
        }
        Spacer(minLength: 0)
      }
      StatGrid {
        Stat(title: "Download", value: Format.rate(torrent.downloadRate), symbol: "arrow.down", tint: .download)
        Stat(title: "Upload", value: Format.rate(torrent.uploadRate), symbol: "arrow.up", tint: .upload)
        Stat(title: "Remaining", value: torrent.isComplete ? "—" : Format.eta(torrent.eta))
        Stat(title: "Size", value: torrent.hasMetadata ? Format.bytes(torrent.wantedSize) : "—")
        Stat(title: "Seeds", value: count(torrent.connectedSeeds, torrent.swarmSeeds))
        Stat(title: "Peers", value: count(torrent.connectedPeers, torrent.swarmLeechers))
      }
    }
  }

  private func count(_ connected: Int, _ total: Int?) -> String {
    guard let total else { return connected.formatted() }
    return "\(connected.formatted()) (\(total.formatted(.number.notation(.compactName))))"
  }
}

/// A ring with its percentage inside.
struct ProgressRing: View {
  let value: Double
  let tint: Color
  var lineWidth: CGFloat = 6
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack {
      Circle().strokeBorder(tint.opacity(0.16), lineWidth: lineWidth)
      Circle()
        .inset(by: lineWidth / 2)
        .trim(from: 0, to: min(max(value, 0), 1))
        .stroke(tint.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
        .rotationEffect(.degrees(-90))
        .animation(reduceMotion ? nil : .smooth(duration: 0.7), value: value)
      Text(Format.percent(value))
        .font(.system(.title3, design: .rounded, weight: .bold))
        .monospacedDigit()
        .minimumScaleFactor(0.5)
        .lineLimit(1)
        .contentTransition(.numericText())
        .padding(lineWidth + 4)
    }
    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Progress")
    .accessibilityValue(Format.percent(value))
  }
}

/// The parts of a page as a bar of glass with a lens in it. The lens follows a swipe on the page, and a finger
/// can also take it along the bar.
private struct SectionBar: View {
  @Binding var section: DetailSection?
  let position: CGFloat
  let onChoose: (DetailSection) -> Void
  @State private var width: CGFloat = 340

  var body: some View {
    let all = DetailSection.allCases, each = (width - 8) / CGFloat(all.count)
    HStack(spacing: 0) {
      ForEach(Array(all.enumerated()), id: \.element) { index, part in
        // How much the lens covers this one.
        let near = max(0, 1 - abs(position - CGFloat(index)))
        VStack(spacing: 2) {
          Image(systemName: part.symbol).font(.system(size: 16, weight: .semibold)).frame(height: 20)
          Text(part.title).font(.system(size: 10, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.6)
        }
        .foregroundStyle(Color.primary.opacity(0.62 + 0.38 * near))
        .scaleEffect(1 + 0.06 * near)
        .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(part.title)
        .accessibilityAddTraits(part == section ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { go(to: part) }
      }
    }
    .background(alignment: .leading) {
      Capsule()
        .fill(Color.accentColor.opacity(0.2))
        .frame(width: max(each, 0), height: 46)
        // Stretches while it's on its way, like a drop.
        .scaleEffect(x: 1 + 0.12 * abs(sin(position * .pi)), y: 1 - 0.06 * abs(sin(position * .pi)))
        .offset(x: Motion.bounded(position, in: 0...CGFloat(all.count - 1), limit: 0.4) * each)
    }
    .padding(4)
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    .glassEffect(.regular.interactive(), in: .capsule)
    .gesture(
      DragGesture(minimumDistance: 0).onChanged { drag in
        let index = min(max(Int((drag.location.x - 4) / max(each, 1)), 0), all.count - 1)
        if section != all[index] {
          Haptics.play(.tick)
          go(to: all[index])
        }
      })
  }

  private func go(to part: DetailSection) {
    onChoose(part)
    withAnimation(Motion.considerate(.spring(duration: 0.38, bounce: 0.12))) { section = part }
  }
}

/// One of the things done most with a transfer.
private struct TransferAction: Identifiable {
  let id: String
  let title: LocalizedStringKey
  let symbol: String
  var tint: Color = .primary
  let perform: () -> Void
}

/// The things done most, on glass: in a row at the bottom, or on a closed iPhone that folds, upright at the lower end of the strip beside
/// the page. The main one is nearest to the thumb, and Remove at the other end.
private struct DetailActions: View {
  enum Place { case phone, row, strip }

  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(\.isLeftHanded) private var isLeft
  let torrent: TorrentSnapshot
  let place: Place

  private var ids: [TorrentID] { [torrent.id] }

  private var others: [TransferAction] {
    let isInCloud = torrent.destination != nil
    // A server's transfer that this device may only look at gets nothing that changes it, and its files are on the server.
    let canControl = store.canControlShown
    var all: [TransferAction] = []
    if store.remote == nil {
      all.append(
        TransferAction(id: "files", title: isInCloud ? "Show in Cloud Storage" : "Show in Files", symbol: isInCloud ? "externaldrive.badge.icloud" : "folder") {
          store.revealInFinder(ids)
        })
    }
    if canControl, !isInCloud { all.append(TransferAction(id: "verify", title: "Verify Local Data", symbol: "checkmark.circle") { store.recheck(ids) }) }
    if canControl, isInCloud { all.append(TransferAction(id: "verify", title: "Check Files in the Cloud", symbol: "checkmark.icloud") { store.recheck(ids) }) }
    all.append(TransferAction(id: "share", title: "Share…", symbol: "square.and.arrow.up") { app.share(ids) })
    if canControl { all.append(TransferAction(id: "remove", title: "Remove", symbol: "trash", tint: .red) { store.requestRemoval(ids, deleteData: false) }) }
    return all
  }

  var body: some View {
    switch place {
    case .phone, .row: row
    case .strip: strip
    }
  }

  /// One item in the bar that the system has at the lower end of the strip. As items of their own they'd have more room around them, and
  /// with the device on its side, the main one would end up in "…".
  private var strip: some View {
    let resumes = torrent.canResume
    return VStack(spacing: 0) {
      ForEach(others.reversed()) { one in
        Button(action: one.perform) { Label(one.title, systemImage: one.symbol).frame(width: 48, height: Metrics.touch).contentShape(.rect) }
          .foregroundStyle(one.tint)
      }
      Button(action: toggle) {
        Label(resumes ? "Resume" : "Pause", systemImage: resumes ? "play.fill" : "pause.fill")
          .contentTransition(.symbolEffect(.replace))
          .foregroundStyle(.white)
          .frame(width: 40, height: 40)
          .background(Color.accentColor, in: .circle)
          .frame(width: 48, height: 48)
          .contentShape(.rect)
      }
      .disabled(!store.canControlShown)
    }
    .labelStyle(.iconOnly)
    .font(.system(size: 20, weight: .medium))
    .buttonStyle(.pressSmall)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("actions")
    .padding(.horizontal, -5)
  }

  private var row: some View {
    let height = Metrics.row
    return GlassEffectContainer(spacing: Metrics.gap) {
      HStack(spacing: 0) {
        if !isLeft {
          round(others.reversed(), height)
          Spacer(minLength: Metrics.gap)
        }
        pause(height).frame(minWidth: 96, maxWidth: place == .phone ? .infinity : 210).layoutPriority(1)
        if isLeft {
          Spacer(minLength: Metrics.gap)
          round(others, height)
        }
      }
    }
    .barText()
    .frame(maxWidth: Metrics.readable)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("actions")
  }

  private func round(_ actions: [TransferAction], _ size: CGFloat) -> some View {
    HStack(spacing: Metrics.gap) {
      ForEach(actions) { FloatingButton(title: $0.title, symbol: $0.symbol, size: size, action: $0.perform).foregroundStyle($0.tint) }
    }
  }

  private func toggle() {
    Haptics.play(.tick)
    store.togglePause(ids)
  }

  private func pause(_ height: CGFloat) -> some View {
    let resumes = torrent.canResume
    return Button(action: toggle) {
      Label(resumes ? "Resume" : "Pause", systemImage: resumes ? "play.fill" : "pause.fill")
        .font(.body.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .contentTransition(.symbolEffect(.replace))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: height)
        .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
    .disabled(!store.canControlShown)
  }
}

/// A titled card of rows.
struct InfoCard<Content: View>: View {
  var title: LocalizedStringKey?
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let title { GroupTitle(title) }
      VStack(spacing: 0) {
        Group(subviews: content) { rows in
          ForEach(rows) { row in
            row.padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: Metrics.touch)
            if row.id != rows.last?.id { Divider().padding(.leading, 16) }
          }
        }
      }
      .card(radius: 20)
    }
  }
}

struct InfoRow: View {
  let title: LocalizedStringKey
  let value: String

  init(_ title: LocalizedStringKey, _ value: String) {
    self.title = title
    self.value = value
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        Text(title)
        Spacer(minLength: 12)
        text.lineLimit(1)
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        text
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .combine)
  }

  private var text: some View {
    Text(value).monospacedDigit().foregroundStyle(.secondary).textSelection(.enabled).contentTransition(.numericText())
  }
}
