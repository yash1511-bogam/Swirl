import MediaKit
import SwiftUI
import UniformTypeIdentifiers

/// Downloads from the web: a place to paste links, with everything downloaded so far below it, videos and songs and files
/// together.
struct MediaView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  @Environment(WebDownloadStore.self) private var web
  @AppStorage("downloadsFilter") private var filter: DownloadsFilter = .all

  var body: some View {
    // While a paired server is shown, its videos, songs and files (ServerMirror.swift).
    let files = web.downloads
    let isEmpty = media.items.isEmpty && files.isEmpty
    let entries = DownloadEntry.list(media: media.items, web: files, filter: filter, search: store.searchText)
    GeometryReader { proxy in
      ScrollView {
        VStack(spacing: 28) {
          if let offer = web.pageOffer { PageOfferCard(offer: offer).id(offer.id) }
          MediaComposer(isWelcoming: isEmpty && web.pageOffer == nil)
          if let remote = store.remote {
            ServerOnlyNote(text: String(localized: "Videos, songs and files go to “\(remote.name)”, and download there."))
          }
          if !isEmpty { downloads(entries) }
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, isEmpty ? 60 : 24)
        // With nothing downloaded yet, the link bar sits in the middle of the page.
        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: isEmpty ? .center : .top)
      }
      .scrollBounceBehavior(.basedOnSize)
    }
  }

  private func downloads(_ entries: [DownloadEntry]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Picker("Show", selection: $filter) {
          ForEach(DownloadsFilter.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        Spacer()
        if hasFinished {
          Button("Clear Finished", action: clearFinished)
            .buttonStyle(.borderless)
            .help("Files stay in their folder")
        }
      }
      .padding(.horizontal, 10)
      if entries.isEmpty {
        if store.searchText.isEmpty {
          ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle", description: Text("Nothing of this kind has been downloaded yet."))
            .padding(.vertical, 30)
        } else {
          ContentUnavailableView.search(text: store.searchText)
            .padding(.vertical, 30)
        }
      } else {
        LazyVStack(spacing: 2) {
          ForEach(entries) { entry in
            switch entry {
            case .media(let item): MediaRow(item: item)
            case .file(let download): WebDownloadRow(download: download)
            }
          }
        }
        .card(cornerRadius: 18, darkOpacity: 0)
      }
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

extension View {
  /// Shows Downloads when a page whose linked files wait to be chosen comes from anywhere: pasting, opening a link, the
  /// Share menu or Safari. Until a screen shows them, pages go to the media downloader (`WebDownloadStore.showsPageOffers`).
  func showsPageOffers() -> some View { modifier(PageOfferFollower()) }
}

private struct PageOfferFollower: ViewModifier {
  @Environment(TorrentStore.self) private var store
  @Environment(WebDownloadStore.self) private var web

  func body(content: Content) -> some View {
    content
      .onAppear {
        web.showsPageOffers = true
        if web.pageOffer != nil { store.sidebarSelection = .media }
      }
      .onChange(of: web.pageOffer?.id) { _, id in if id != nil { store.sidebarSelection = .media } }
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
  @Environment(\.openWindow) private var openWindow
  @State private var isHovered = false
  @State private var isRemoving = false
  @State private var problem: String?
  let item: MediaItem

  var body: some View {
    HStack(spacing: 14) {
      MediaThumbnail(address: item.thumbnail, file: item.fileURL, isAudio: item.options.kind == .audio, width: 88)
      VStack(alignment: .leading, spacing: 5) {
        Text(item.title)
          .fontWeight(.medium)
          .lineLimit(1)
          .truncationMode(.middle)
        if item.isActive || item.state == .paused {
          ProgressBar(value: item.fraction ?? 0, tint: item.state == .paused ? .secondary : item.state == .converting ? .checking : .download, height: 4)
        }
        Text(MediaStatus.describe(item))
          .font(.callout)
          .foregroundStyle(item.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
          .monospacedDigit()
          .lineLimit(item.state == .failed ? 2 : 1)
      }
      .accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      HStack(spacing: 4) { buttons }
        .buttonStyle(.borderless)
        .buttonBorderShape(.circle)
        .labelStyle(.iconOnly)
        .imageScale(.large)
    }
    .padding(10)
    .background(.quaternary.opacity(isHovered ? 0.5 : 0), in: .rect(cornerRadius: 14))
    .contentShape(.rect)
    .onHover { isHovered = $0 }
    .onTapGesture(count: 2, perform: play)
    .contextMenu { menu }
    .confirmationDialog("Remove “\(item.title)”?", isPresented: $isRemoving) {
      Button("Remove from List", role: .destructive) { media.remove(item.id) }
      Button("Remove and Delete Data") { removeWithFile() }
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

  /// What went to the cloud can be deleted there, too, so that's asked first.
  private func remove() {
    if item.state == .finished, item.cloud != nil { isRemoving = true } else { media.remove(item.id) }
  }

  private func removeWithFile() {
    Task { do { try await media.removeWithFile(item.id) } catch { problem = error.localizedDescription } }
  }

  @ViewBuilder private var buttons: some View {
    switch item.state {
    case .finished:
      playButton
      // Round like the ones beside it, and as wide.
      revealButton("folder.circle").help(item.cloud == nil ? "Show in Finder" : "Show in Cloud Storage")
    case .paused, .failed:
      if item.canPlay { playButton }
      resumeButton.help(item.state == .failed ? "Try Again" : "Resume")
    default:
      if item.canPlay { playButton }
      Button("Pause", systemImage: "pause.circle") { media.pause(item.id) }.help("Pause")
    }
    Button("Remove from List", systemImage: "xmark.circle", action: remove).help("Remove from List")
  }

  @ViewBuilder private var menu: some View {
    if item.state == .finished {
      if item.cloud == nil {
        Button("Open", systemImage: "play") { media.open(item) }
        OpenWithMenu(file: item.fileURL) { media.open(item, with: $0) }
      } else {
        Button("Play", systemImage: "play", action: play)
      }
      revealButton("folder")
    } else if item.canPlay {
      Button("Play Now", systemImage: "play", action: play)
    }
    if item.isActive { Button("Pause", systemImage: "pause") { media.pause(item.id) } }
    if item.state == .paused || item.state == .failed { resumeButton }
    Divider()
    Button("Copy Link", systemImage: "link") {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(item.url, forType: .string)
    }
    if let url = URL(string: item.url) {
      Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(url) }
    }
    Divider()
    Button("Remove from List", systemImage: "xmark", role: .destructive, action: remove)
  }

  private var playButton: some View {
    Button("Play", systemImage: "play.circle.fill", action: play)
      .foregroundStyle(.tint)
      .help(item.state == .finished ? "Play" : "Play while it downloads")
  }

  /// A finished file opens in the person's own player. Before that, Swirl plays it from the site.
  private func play() {
    if item.state == .finished, item.cloud == nil, media.server == nil { media.open(item) } else if item.canPlay { openWindow(id: "player", value: StreamRequest(media: item)) }
  }

  private func revealButton(_ symbol: String) -> some View {
    Button(
      item.cloud == nil ? "Show in Finder" : "Show in Cloud Storage", systemImage: item.cloud == nil ? symbol : "externaldrive.badge.icloud"
    ) {
      media.reveal(item)
    }
  }

  private var resumeButton: some View {
    Button(item.state == .failed ? "Try Again" : "Resume", systemImage: item.state == .failed ? "arrow.clockwise.circle" : "arrow.down.circle") {
      media.resume(item.id)
    }
  }
}

/// The apps that can open a file, like Finder's Open With menu: the default first, then the others.
struct OpenWithMenu: View {
  let file: URL?
  /// Opens the file with the app at this address.
  let open: @MainActor (URL) -> Void

  private struct App: Identifiable {
    var url: URL
    var name: String
    var id: URL { url }
  }

  var body: some View {
    Menu("Open With", systemImage: "arrow.up.forward.app") {
      if let file {
        let main = NSWorkspace.shared.urlForApplication(toOpen: file)
        let others = NSWorkspace.shared.urlsForApplications(toOpen: file).filter { $0 != main }.map(app)
          .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let main {
          button(app(main), title: String(localized: "\(app(main).name) (default)"))
          Divider()
        }
        ForEach(others) { button($0, title: $0.name) }
        if !others.isEmpty { Divider() }
        Button("Other…", action: chooseApp)
      }
    }
  }

  private func app(_ url: URL) -> App {
    let name = FileManager.default.displayName(atPath: url.path)
    return App(url: url, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
  }

  private func button(_ app: App, title: String) -> some View {
    Button { open(app.url) } label: {
      Label { Text(title) } icon: { Image(nsImage: icon(of: app.url)) }
    }
  }

  private func icon(of app: URL) -> NSImage {
    let icon = NSWorkspace.shared.icon(forFile: app.path)
    icon.size = NSSize(width: 16, height: 16)
    return icon
  }

  private func chooseApp() {
    let panel = NSOpenPanel()
    panel.directoryURL = URL(filePath: "/Applications")
    panel.allowedContentTypes = [.application]
    panel.prompt = String(localized: "Open")
    if panel.runModal() == .OK, let app = panel.url { open(app) }
  }
}

enum MediaStatus {
  static func describe(_ item: MediaItem) -> String {
    var parts: [String] = []
    switch item.state {
    case .waiting: parts.append(String(localized: "Waiting"))
    case .downloading:
      guard item.receivedBytes > 0 else { return String(localized: "Preparing…") }
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
      parts.append(item.totalBytes.map { String(localized: "\(Format.bytes(item.receivedBytes)) of \(Format.bytes($0))") } ?? Format.bytes(item.receivedBytes))
      if item.bytesPerSecond >= 1 { parts.append(Format.rate(item.bytesPerSecond)) }
      if let eta = item.eta, eta >= 1 { parts.append(String(localized: "\(Format.eta(eta)) remaining")) }
      return parts.joined(separator: " · ")
    case .converting: parts.append(String(localized: "Converting…"))
    case .paused:
      parts.append(String(localized: "Paused"))
      if let fraction = item.fraction { parts.append(Format.percent(fraction)) }
    case .failed: return item.error?.message ?? String(localized: "Error")
    case .finished:
      if let author = item.author { parts.append(author) }
      if let duration = item.duration { parts.append(MediaFormat.duration(duration)) }
    }
    parts.append(MediaFormat.summary(item.options))
    if item.state == .finished, let bytes = item.totalBytes { parts.append(Format.bytes(bytes)) }
    return parts.joined(separator: " · ")
  }
}

/// A web download in the menu bar popover and the Mini Transfers panel.
struct MiniMediaRow: View {
  let item: MediaItem

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(item.title)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 8)
        Text(item.state == .converting ? String(localized: "Converting…") : Format.rate(item.bytesPerSecond))
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .font(.callout)
      ProgressBar(value: item.fraction ?? 0, tint: item.state == .converting ? .checking : .download, height: 4)
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(MediaStatus.describe(item))
  }
}
