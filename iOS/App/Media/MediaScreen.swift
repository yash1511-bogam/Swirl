import MediaKit
import SwiftUI

/// Downloads from the web: a place to paste links, and everything downloaded so far, videos and songs and files together.
struct MediaScreen: View {
  @Environment(MediaStore.self) private var media
  @Environment(WebDownloadStore.self) private var web
  @Environment(Navigator.self) private var navigator
  @AppStorage("downloadsFilter") private var filter: DownloadsFilter = .all
  @State private var lookup = LinkLookup()
  @State private var search = ""
  @State private var openRow: String?
  @State private var wide: Halves?
  @Environment(\.isStacked) private var isStacked
  /// How wide the downloads are.
  @State private var room: CGFloat = 0
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.hasRow) private var hasRow

  /// While there are choices to make, everything else is out of the way.
  private var isComposing: Bool { lookup.isComposing }
  private var isEmpty: Bool { media.items.isEmpty && files.isEmpty }
  /// While a paired server is shown, its videos, songs and files (ServerMirror.swift).
  private var files: [WebDownload] { web.downloads }

  var body: some View {
    // Where the display is wide and folds, the links are on one side and what came of them is on the other.
    let halves = (search.isEmpty || isComposing) && !isEmpty ? wide : nil
    let sides = halves.map { AnyLayout(HStackLayout(alignment: .top, spacing: $0.gap)) } ?? AnyLayout(VStackLayout(spacing: Metrics.cardSpacing))
    // What's found takes both sides.
    let found = search.isEmpty ? nil : wide?.columns()
    let entries = DownloadEntry.list(media: media.items, web: files, filter: filter, search: search)
    NavigationStack {
      Group {
        if isStacked, search.isEmpty, !isEmpty {
          AboveAndBelow {
            composer(isWelcoming: false)
          } below: {
            downloads(entries, found: nil, isBesideLinks: false)
          }
        } else {
          ScrollView {
            sides {
              if search.isEmpty { composer(isWelcoming: isEmpty).frame(width: halves?.leading) }
              if !isEmpty { downloads(entries, found: found, isBesideLinks: halves != nil).frame(maxWidth: .infinity) }
            }
            .padding(.horizontal, Metrics.margin)
            .endOfList(adds: !isComposing)
            .frame(maxWidth: .infinity)
            .moves(with: entries.map(\.id))
          }
          .softBottomEdge()
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
      .onCanvas()
      .safeAreaInset(edge: .top, spacing: 0) {
        if media.server != nil, let name = media.server?.link.name {
          ServerOnlyNote(text: String(localized: "Videos, songs and files go to “\(name)”, and download there."))
        }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if isComposing, !hasRow {
          DownloadBar(lookup: lookup).padding(.horizontal, Metrics.margin).padding(.vertical, Metrics.gap).background { BarBackdrop() }
        }
      }
      .floatingAdd(!isComposing)
      .tabTitle(AppTab.media.title)
      .searchField($search, prompt: "Search", isShown: !isEmpty && !isComposing)
    }
    .bottomRow(adds: !isComposing, halves: $wide, bar: isComposing ? DownloadBar(lookup: lookup) : nil)
    .asColumn()
    .onChange(of: isComposing) { navigator.isComposing = isComposing }
    .onAppear { navigator.isComposing = isComposing }
    .onDisappear { navigator.isComposing = false }
  }

  /// The field for links, with a page whose files wait to be chosen above it.
  private func composer(isWelcoming: Bool) -> some View {
    VStack(spacing: Metrics.cardSpacing) {
      if let offer = web.pageOffer { PageOfferCard(offer: offer).id(offer.id) }
      MediaComposer(isWelcoming: isWelcoming && web.pageOffer == nil, lookup: lookup)
    }
  }

  private func downloads(_ entries: [DownloadEntry], found: [GridItem]?, isBesideLinks: Bool) -> some View {
    VStack(spacing: Metrics.cardSpacing) {
      SideBySide(spacing: 4) {
        Picker("Show", selection: $filter) {
          ForEach(DownloadsFilter.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        // Narrower where the words and "Clear Finished" don't fit beside each other, as on a small phone or in German.
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity, alignment: .leading)
        if hasFinished {
          Button {
            Motion.run { clearFinished() }
          } label: {
            Text("Clear Finished").fingerSized()
          }
          .font(.subheadline)
          .fixedSize()
        }
      }
      .padding(.trailing, hasRow ? 0 : 4)
      // On a line with the field for links, where that's beside it.
      .frame(minHeight: isBesideLinks ? 60 : 32)
      if entries.isEmpty {
        if search.isEmpty {
          ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle", description: Text("Nothing of this kind has been downloaded yet."))
        } else {
          ContentUnavailableView.search(text: search)
        }
      }
      let column = found.map { _ in min(wide?.leading ?? 0, wide?.trailing ?? 0) } ?? GridItem.column(in: room, minimum: 320)
      let lines = TextRoom(typeSize: typeSize, style: .subheadline).lines(
        for: entries.map(\.title.keepingUnits), width: column - MediaRow.besideTitle, most: typeSize.isAccessibilitySize ? 4 : 2)
      // As many beside each other as fit: one on a phone, two or three on an iPad.
      LazyVGrid(columns: found ?? [GridItem(.adaptive(minimum: 320), spacing: Metrics.cardSpacing, alignment: .top)], spacing: Metrics.cardSpacing) {
        ForEach(entries) { entry in
          Group {
            switch entry {
            case .media(let item): MediaRow(item: item, openRow: $openRow, lines: lines)
            case .file(let download): WebDownloadCard(download: download, openRow: $openRow, lines: lines)
            }
          }
          .transition(Motion.isReduced ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
        }
      }
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
    }
  }

  private var hasFinished: Bool {
    filter != .files && media.items.contains { $0.state == .finished } || filter != .media && web.downloads.contains { $0.state == .done }
  }

  private func clearFinished() {
    if filter != .files { media.removeFinished() }
    if filter != .media { web.removeFinished() }
  }
}

/// Which downloads the list shows.
enum DownloadsFilter: String, CaseIterable {
  case all, media, files

  var title: String {
    switch self {
    case .all: String(localized: "All")
    case .media: String(localized: "Video & Audio")
    case .files: String(localized: "Files")
    }
  }
}

/// A download of either kind, for one list: the newest first, and what was added together in the order of the queue.
enum DownloadEntry: Identifiable {
  case media(MediaItem)
  case file(WebDownload)

  var id: String {
    switch self {
    case .media(let item): "media-" + item.id
    case .file(let download): "web-" + download.id
    }
  }

  var title: String {
    switch self {
    case .media(let item): item.title
    case .file(let download): download.name
    }
  }

  var added: Date {
    switch self {
    case .media(let item): item.added
    case .file(let download): download.status.added
    }
  }

  static func list(media: [MediaItem], web: [WebDownload], filter: DownloadsFilter, search: String) -> [DownloadEntry] {
    var all: [DownloadEntry] = []
    if filter != .files {
      all += media.filter { search.isEmpty || $0.title.localizedStandardContains(search) || $0.author?.localizedStandardContains(search) == true }.map(Self.media)
    }
    if filter != .media {
      all += web.filter { download in
        search.isEmpty || download.name.localizedStandardContains(search) || download.status.url.host(percentEncoded: false)?.localizedStandardContains(search) == true
      }
      .map(Self.file)
    }
    // A series added at once keeps its order, instead of showing its last file first.
    return all.enumerated().sorted { first, second in
      let a = first.element.added.timeIntervalSince1970.rounded(.down), b = second.element.added.timeIntervalSince1970.rounded(.down)
      return a != b ? a > b : first.offset < second.offset
    }
    .map(\.element)
  }
}

private struct MediaRow: View {
  @Environment(MediaStore.self) private var media
  @Environment(Navigator.self) private var navigator
  let item: MediaItem
  @Binding var openRow: String?
  /// Every card has the same room for its title.
  let lines: Int
  @State private var isRemoving = false
  @State private var problem: String?
  @Environment(\.dynamicTypeSize) private var typeSize

  private static let picture: CGFloat = 100
  /// What's in a card apart from its words: margins, the picture, the buttons and what's between them.
  static let besideTitle: CGFloat = 12 + picture + 12 + 8 + Metrics.touch + 8

  var body: some View {
    SwipeRow(id: item.id, openRow: $openRow, leading: leading, trailing: trailing) {
      Button(action: tap) {
        HStack(spacing: 12) {
          MediaThumbnail(address: item.thumbnail, file: item.fileURL, isAudio: item.options.kind == .audio, width: Self.picture)
          VStack(alignment: .leading, spacing: 4) {
            Text(item.title.keepingUnits)
              .font(.subheadline.weight(.semibold))
              .lineLimit(lines, reservesSpace: true)
              .multilineTextAlignment(.leading)
            // Kept when a download is done, so that nothing jumps.
            ProgressBar(value: item.fraction ?? 0, tint: item.state == .paused ? .secondary : item.state == .converting ? .checking : .download, height: 5)
              .animation(Motion.isReduced ? nil : .smooth(duration: 0.6), value: item.fraction)
              .opacity(item.isActive || item.state == .paused ? 1 : 0)
            details
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12)
        .padding(.leading, 12)
        // The buttons lie over it, so that each can be touched by itself.
        .padding(.trailing, 8 + Metrics.touch + 8)
        .frame(minHeight: 2 * Metrics.touch + 12)
        .card(radius: 22)
      }
      .buttonStyle(.press)
      .overlay(alignment: .trailing) { buttons.padding(.trailing, 8) }
      .contextMenu { menu }
      .accessibilityElement(children: .combine)
      // All of it, also what there's no room for.
      .accessibilityLabel(item.title + ", " + MediaStatus.describe(item))
      .accessibilityIdentifier("card")
    }
    .alert("Remove “\(item.title)”?", isPresented: $isRemoving) {
      Button("Remove from List", role: .destructive) { Motion.run { media.remove(item.id) } }
      Button("Remove and Delete Data", role: .destructive, action: removeWithFile)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The file stays in your cloud storage unless you delete it too, which you can’t undo.")
    }
    .alert("Couldn’t Delete Everything", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") {}
    } message: {
      Text(problem ?? "")
    }
  }

  /// One line, which leaves out what matters least before anything would be cut. A problem has the room of the bar as well.
  @ViewBuilder private var details: some View {
    let texts = MediaStatus.choices(item).map(\.keepingUnits)
    if item.state == .failed {
      Text(verbatim: " ").font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
          Text(texts[0]).font(.caption).foregroundStyle(.red).lineLimit(2).minimumScaleFactor(0.8).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .offset(y: -6)
        }
    } else {
      ViewThatFits(in: .horizontal) { ForEach(texts, id: \.self) { Text($0) } }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(typeSize.isAccessibilitySize ? 0.6 : 1)
    }
  }

  /// Play, and below it what fits: the folder once it's there, and pause or resume until then.
  private var buttons: some View {
    VStack(spacing: 0) {
      if item.state != .failed { round("Play", "play.fill", isMain: true, isOn: canPlay, action: play) }
      switch item.state {
      case .finished:
        round(item.cloud == nil ? "Show in Files" : "Show in Cloud Storage", item.cloud == nil ? "folder" : "externaldrive.badge.icloud") { media.reveal(item) }
      case .paused: round("Resume", "arrow.down", action: resume)
      case .failed: round("Try Again", "arrow.clockwise", action: resume)
      default: round("Pause", "pause.fill") { media.pause(item.id) }
      }
    }
  }

  private func round(_ title: LocalizedStringKey, _ symbol: String, isMain: Bool = false, isOn: Bool = true, action: @escaping () -> Void) -> some View {
    Button {
      Haptics.play(.tick)
      action()
    } label: {
      Image(systemName: symbol)
        .font(.system(size: 14, weight: .bold))
        .foregroundStyle(isMain ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 34, height: 34)
        .background(isMain ? AnyShapeStyle(.tint) : AnyShapeStyle(.tint.opacity(0.14)), in: .circle)
        .frame(width: Metrics.touch, height: Metrics.touch)
        .contentShape(.rect)
    }
    .buttonStyle(.press)
    .disabled(!isOn)
    .opacity(isOn ? 1 : 0.35)
    .animation(Motion.considerate(Motion.light), value: isOn)
    .accessibilityLabel(title)
  }

  private var canPlay: Bool { item.canPlay }

  private func tap() {
    if openRow != nil { return openRow = nil }
    if canPlay { play() } else if item.state == .failed { resume() }
  }

  private func play() {
    navigator.player = StreamRequest(media: item, fromServer: media.server != nil)
  }

  private func resume() {
    Haptics.play(.tick)
    media.resume(item.id)
  }

  /// What went to the cloud can be deleted there, too, so that's asked first.
  private func remove() {
    if item.state == .finished, item.cloud != nil { isRemoving = true } else { Motion.run { media.remove(item.id) } }
  }

  private func removeWithFile() {
    Task {
      do { try await media.removeWithFile(item.id) } catch {
        problem = error.localizedDescription
        Haptics.play(.failure)
      }
    }
  }

  private var leading: [SwipeAction] {
    if item.isActive { return [SwipeAction(id: "pause", title: String(localized: "Pause"), symbol: "pause", tint: .orange) { media.pause(item.id) }] }
    if item.state == .paused || item.state == .failed {
      let isRetry = item.state == .failed
      return [
        SwipeAction(
          id: "resume", title: isRetry ? String(localized: "Try Again") : String(localized: "Resume"), symbol: isRetry ? "arrow.clockwise" : "play",
          tint: .upload, perform: resume)
      ]
    }
    return [SwipeAction(id: "files", title: String(localized: "Files"), symbol: "folder", tint: .download) { media.reveal(item) }]
  }

  private var trailing: [SwipeAction] {
    [SwipeAction(id: "remove", title: String(localized: "Remove"), symbol: "xmark", tint: .red, perform: remove)]
  }

  @ViewBuilder private var menu: some View {
    if canPlay { Button(item.state == .finished ? "Play" : "Play Now", systemImage: "play", action: play) }
    if item.isActive { Button("Pause", systemImage: "pause") { media.pause(item.id) } }
    if item.state == .paused || item.state == .failed {
      Button(item.state == .failed ? "Try Again" : "Resume", systemImage: item.state == .failed ? "arrow.clockwise" : "play", action: resume)
    }
    if item.state == .finished {
      if let url = item.fileURL, item.cloud == nil {
        Button("Share…", systemImage: "square.and.arrow.up") { ShareSheet.present([url]) }
        Button("Open With", systemImage: "arrow.up.forward.app") { OpenIn.present(url) }
      }
      Button(item.cloud == nil ? "Show in Files" : "Show in Cloud Storage", systemImage: item.cloud == nil ? "folder" : "externaldrive.badge.icloud") {
        media.reveal(item)
      }
    }
    Section {
      Button("Copy Link", systemImage: "link") {
        UIPasteboard.general.string = item.url
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "link")
      }
      if let url = URL(string: item.url) { Button("Open in Browser", systemImage: "safari") { UIApplication.shared.open(url) } }
    }
    Section { Button("Remove from List", systemImage: "xmark", role: .destructive, action: remove) }
  }
}

/// The system's list of apps that can open a file.
@MainActor
final class OpenIn: NSObject, UIDocumentInteractionControllerDelegate {
  private static var current: UIDocumentInteractionController?

  static func present(_ url: URL) {
    guard let view = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
    let controller = UIDocumentInteractionController(url: url)
    current = controller
    if !controller.presentOpenInMenu(from: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 80, width: 1, height: 1), in: view, animated: true) {
      ShareSheet.present([url])
    }
  }
}
