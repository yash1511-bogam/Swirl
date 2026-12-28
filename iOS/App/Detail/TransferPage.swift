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
  @Environment(\.folds) private var folds
  @Environment(\.isUnfolded) private var isUnfolded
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
  @State private var scrolled: [DetailSection: CGFloat] = [:]

  private var torrent: TorrentSnapshot? { store.torrents.first { $0.id == id } }
  /// Beside the list, the page begins at the fold, and what can be tapped begins a little further away from it.
  private var leading: CGFloat { isInspector && isUnfolded && rail != nil ? 24 : Metrics.margin }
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
    .toolbar(isInspector ? .automatic : .hidden, for: .tabBar)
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
          // Beside a rail there's no bar above it.
          .padding(.top, rail == nil ? 4 : Metrics.margin)
          .padding(.bottom, 12)
          .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
          .opacity(1 - Double(offset / headerHeight) * 1.4)
          .scaleEffect(Motion.isReduced ? 1 : 1 - 0.06 * offset / headerHeight, anchor: .top)
        SectionBar(section: $section, position: position) { navigator.section = $0 }
          .padding(.leading, leading)
          .padding(.trailing, Metrics.margin)
      }
      .offset(y: -offset)
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      DetailActions(torrent: torrent)
        .padding(.leading, leading)
        .padding(.trailing, Metrics.margin)
        .padding(.top, 8)
        // Across a display that's wide but not tall, the home indicator is easily hit along with a button.
        .padding(.bottom, isInspector ? 8 : max(Self.homeIndicator - (folds ? 0 : 8), 12))
        .frame(maxWidth: .infinity)
        .background { BarBackdrop() }
    }
    // The hidden tab bar still claims its place. The bar goes to the very bottom instead.
    .ignoresSafeArea(.container, edges: isInspector ? [] : .bottom)
    // Beside a rail there's no row for a title, and making one while the page scrolls would push everything down.
    .navigationTitle(isCollapsed && rail == nil ? torrent.name : "")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if !isInspector {
        MoreMenu { TransferMenu(ids: [id], isOnDetailPage: true) }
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
                case .trackers: TrackersPart(torrent: torrent, trackers: details.trackers)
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
          .containerRelativeFrame(.horizontal)
          .id(part)
        }
      }
      .scrollTargetLayout()
    }
    .scrollIndicators(.hidden)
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

/// The things done most, on glass at the bottom where the thumb is. A phone that folds is held at its outer edge, so there the main one
/// is at that end and Remove at the other, towards the hinge, where no thumb rests.
private struct DetailActions: View {
  @Environment(AppModel.self) private var app
  @Environment(TorrentStore.self) private var store
  @Environment(\.folds) private var folds
  let torrent: TorrentSnapshot

  private var ids: [TorrentID] { [torrent.id] }

  var body: some View {
    GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        if folds {
          remove
          share
          verify
          files
          pause
        } else {
          pause
          files
          verify
          share
          remove
        }
      }
    }
    .barText()
    .frame(maxWidth: Metrics.readable)
  }

  private var pause: some View {
    let resumes = torrent.canResume
    return Button {
      Haptics.play(.tick)
      store.togglePause(ids)
    } label: {
      Label(resumes ? "Resume" : "Pause", systemImage: resumes ? "play.fill" : "pause.fill")
        .font(.body.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .contentTransition(.symbolEffect(.replace))
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: 50)
        .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
  }

  private var files: some View {
    let isInCloud = torrent.destination != nil
    return FloatingButton(
      title: isInCloud ? "Show in Cloud Storage" : "Show in Files", symbol: isInCloud ? "externaldrive.badge.icloud" : "folder", size: 50
    ) { store.revealInFinder(ids) }
  }

  @ViewBuilder private var verify: some View {
    if torrent.destination == nil { FloatingButton(title: "Verify Local Data", symbol: "checkmark.circle", size: 50) { store.recheck(ids) } }
  }

  private var share: some View { FloatingButton(title: "Share…", symbol: "square.and.arrow.up", size: 50) { app.share(ids) } }

  private var remove: some View {
    FloatingButton(title: "Remove", symbol: "trash", size: 50) { store.requestRemoval(ids, deleteData: false) }.foregroundStyle(.red)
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
