import DownloadKit
import MediaKit
import SwiftUI

/// The top of Downloads: paste one or more links. What they are is found out first (`LinkDraft`), and can be changed: video
/// and audio get a format and quality, files their name, mirrors, checksum and sign-in, a page its files by kind.
struct MediaComposer: View {
  /// Larger and with an introduction, for when there's nothing below it yet.
  let isWelcoming: Bool
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  @Environment(WebDownloadStore.self) private var web
  @Environment(AppSettings.self) private var settings
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @State private var text = ""
  /// The links being looked up, in the order they were pasted. Empty until Continue.
  @State private var links: [LinkEntry] = []
  /// Something to know about what was pasted or typed.
  @State private var notice: Notice?
  @State private var location: SaveLocation = .folder(FolderAccess.defaultDownloadsFolder)
  @State private var options = MediaOptions()
  /// Whether it was only a song that made it audio.
  @State private var wasVideo = false
  @State private var lookup: Task<Void, Never>?
  /// What the links are, and the choices for those that aren't video or audio.
  @State private var draft = LinkDraft()
  /// The text as it was looked at, so that other text is looked at again.
  @State private var lookedAt = ""

  private enum Notice: Equatable {
    case problem(String)
    case note(String)
  }

  @FocusState private var isLinkFocused: Bool

  private var ready: [(link: String, info: MediaInfo)] {
    links.compactMap { entry in entry.info.map { (entry.link, $0) } }
  }
  private var isLooking: Bool { links.contains { $0.state == .looking } }
  /// Video and audio, or nothing found out yet: the media downloader's choices are shown.
  private var isMedia: Bool { !draft.isStarted || draft.handler == .media }
  private var showsContinue: Bool {
    if draft.isInspecting { return true }
    return isMedia && (links.isEmpty || isLooking || info == nil)
  }
  private var failures: Int { links.count { $0.message != nil } }
  /// What there is to choose from: one link's details, or several combined.
  private var info: MediaInfo? { ready.isEmpty ? nil : MediaInfo(combining: ready.map(\.info)) }

  var body: some View {
    VStack(spacing: 16) {
      if isWelcoming, links.isEmpty, !draft.isStarted { introduction }
      linkBar
      if let notice { noticeLabel(notice) }
      if draft.facts != nil { LinkKindBar(draft: draft, choose: take) }
      if isMedia, links.count > 1 || info != nil {
        card
          .transition(.opacity.combined(with: .offset(y: reduceMotion ? 0 : -8)))
      } else if !isMedia, let handler = draft.handler {
        // While a paired server is shown, its folders, connections and categories are the places (ServerFolders.swift).
        WebLinkCard(draft: draft, handler: handler, choose: take, add: addWeb)
          .serverCategoryPlaces()
          .transition(.opacity.combined(with: .offset(y: reduceMotion ? 0 : -8)))
      } else {
        status
      }
    }
    .animation(.smooth(duration: 0.3), value: links)
    .animation(.smooth(duration: 0.3), value: notice)
    .animation(.smooth(duration: 0.3), value: draft.handler)
    .onAppear {
      location = settings.downloadLocation
      options = media.options
    }
    .onDisappear { lookup?.cancel() }
    // `initial` covers requests from the menus, which show this section first.
    .onChange(of: store.mediaRequest, initial: true) {
      isLinkFocused = true
      if !store.linksDraft.isEmpty {
        text = store.linksDraft
        store.linksDraft = ""
        lookUp()
        return
      }
      guard !store.mediaDraft.isEmpty else { return }
      text = store.mediaDraft
      store.mediaDraft = ""
      // What comes this way was found to be video or audio already.
      if !text.allSatisfy(\.isWhitespace) { use(text, asMedia: true) }
    }
  }

  private var introduction: some View {
    VStack(spacing: 8) {
      Image(systemName: "arrow.down.circle.fill")
        .font(.system(size: 40))
        .foregroundStyle(.tint)
        .padding(.bottom, 4)
        .accessibilityHidden(true)
      Text("Download from the Web")
        .font(.title.weight(.semibold))
      Text("Save files, videos, music and playlists, and the files a page links to.")
        .font(.title3)
        .foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .padding(.bottom, 10)
  }

  // MARK: Link

  private var linkBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "link")
        .font(.title3)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      TextField("Links", text: $text, prompt: Text("Paste one or more links"), axis: .vertical)
        .labelsHidden()
        .textFieldStyle(.plain)
        .font(.title3)
        .lineLimit(1...5)
        .focused($isLinkFocused)
        .onSubmit {
          if !isMedia, !draft.isInspecting { addWeb() } else if info == nil || isLooking || draft.isInspecting { lookUp() } else { download() }
        }
        // Different links need looking up again.
        .onChange(of: text) {
          if draft.isStarted, text.trimmingCharacters(in: .whitespacesAndNewlines) != lookedAt {
            reset()
          } else if !draft.isStarted, !links.isEmpty, text != shown(links), PastedLinks(text).links != links.map(\.link) {
            reset()
          }
        }
      if text.isEmpty {
        PasteLinksButton(paste: paste)
      } else {
        Button("Clear", systemImage: "xmark.circle.fill", action: clear)
          .labelStyle(.iconOnly)
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          .help("Clear")
        if showsContinue {
          Button(action: lookUp) {
            if isLooking || draft.isInspecting {
              ProgressView().controlSize(.small)
            } else {
              Image(systemName: "arrow.right").fontWeight(.semibold)
            }
          }
          .buttonStyle(.borderedProminent)
          .buttonBorderShape(.circle)
          .disabled(isLooking || draft.isInspecting)
          .accessibilityLabel("Continue")
          .help("Continue")
        }
      }
    }
    .padding(.leading, 18)
    .padding(.trailing, 10)
    .padding(.vertical, 10)
    .frame(minHeight: 50)
    .raisedGlass(in: .rect(cornerRadius: 25))
  }

  /// Below the bar while there's only one link. Several get a row each instead.
  private var status: some View {
    Group {
      if let message = links.first?.message {
        Label(message, systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
          .textSelection(.enabled)
      } else if isLooking || draft.isInspecting {
        Text("Looking up the link…").foregroundStyle(.secondary)
      } else if isWelcoming, notice == nil {
        VStack(spacing: 4) {
          Text("To download several at once, paste one link per line.")
          Text("A numbered series like file[001-100].zip becomes one download for each.")
          Text("Works with YouTube, Vimeo, SoundCloud and many other sites. Only download what you have the right to.")
        }
        .foregroundStyle(.secondary)
      }
    }
    .font(.callout)
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
  }

  private func noticeLabel(_ notice: Notice) -> some View {
    Group {
      switch notice {
      case .problem(let message): Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
      case .note(let message): Label(message, systemImage: "info.circle").foregroundStyle(.secondary)
      }
    }
    .font(.callout)
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: Choices

  private var card: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(alignment: .center, spacing: 14) {
        if links.count > 1 {
          linkSummary
        } else if let info {
          MediaPreview(info: info)
        }
        Spacer(minLength: 0)
        if info?.hasVideo == true {
          Picker("Download As", selection: $options.kind) {
            Text("Video").tag(MediaKind.video)
            Text("Audio").tag(MediaKind.audio)
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .fixedSize()
        }
      }

      if links.count > 1 {
        VStack(spacing: 0) {
          ForEach(links) { entry in
            LinkRow(entry: entry, retry: { retry(entry.id) }, remove: { remove(entry.id) })
            if entry.id != links.last?.id { Divider().padding(.leading, 62) }
          }
        }
      }

      if let info { choices(info) }
    }
    .padding(18)
    .card(cornerRadius: 20, darkOpacity: 0.4)
  }

  private var linkSummary: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text("\(links.count) links")
        .font(.title3.weight(.semibold))
      Group {
        if isLooking {
          Text("\(links.count { $0.state != .looking }) of \(links.count) checked").foregroundStyle(.secondary)
        } else if failures > 0 {
          Label("\(failures) links can’t be downloaded", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
          Text("All ready to download").foregroundStyle(.secondary)
        }
      }
      .font(.callout)
      .monospacedDigit()
    }
  }

  @ViewBuilder private func choices(_ info: MediaInfo) -> some View {
    if options.kind == .video {
      ChoiceRow("Format", choices: VideoFormat.allCases, selection: $options.videoFormat) { $0.title }
      ChoiceRow("Quality", choices: [nil] + info.choices.map(\.height), selection: $options.maxHeight) { height in
        guard let height else { return String(localized: "Best") }
        return info.choices.first { $0.height == height }?.title ?? "\(height)p"
      }
      if options.videoFormat == .mp4, info.entries.isEmpty, !info.isCompatible(maxHeight: options.maxHeight) {
        Toggle(isOn: $options.convertsForQuickTime) {
          Text("Convert for QuickTime")
          Text("This quality uses a newer format that some apps can’t play. Converting takes longer.")
        }
      }
    } else {
      ChoiceRow("Format", choices: AudioFormat.allCases, selection: $options.audioFormat) { $0.title }
      if options.audioFormat.hasBitrate {
        ChoiceRow("Quality", choices: [nil] + MediaOptions.audioBitrates.map(Optional.some), selection: $options.audioBitrate) { rate in
          rate.map { String(localized: "\($0) kbps") } ?? String(localized: "Best")
        }
      }
    }

    HStack(spacing: 10) {
      LocationButton(location: $location, asksLater: settings.asksWhereToSave && location == .folder(settings.downloadFolder))
      Spacer(minLength: 12)
      if let size = estimatedSize(info) {
        Text("About \(Format.bytes(size))")
          .font(.callout)
          .foregroundStyle(.secondary)
          .monospacedDigit()
      }
      Button(action: download) {
        Label(ready.count == 1 && info.entries.isEmpty ? "Download File" : "Download All", systemImage: "arrow.down")
          .padding(.horizontal, 6)
      }
      .buttonStyle(.borderedProminent)
      .buttonBorderShape(.capsule)
      .controlSize(.large)
      .disabled(isLooking)
    }
  }

  private func estimatedSize(_ info: MediaInfo) -> Int64? {
    guard options.kind == .video, info.entries.isEmpty else {
      guard options.kind == .audio, options.audioFormat.hasBitrate, let rate = options.audioBitrate, let duration = info.duration else { return nil }
      return Int64(duration * Double(rate) * 125)
    }
    return info.qualities.first { options.maxHeight == nil || $0.height <= options.maxHeight! }?.bytes.flatMap { $0 > 0 ? $0 : nil }
  }

  // MARK: Actions

  private func download() {
    guard !isLooking, !ready.isEmpty else { return }
    let name = ready.count == 1 ? ready[0].info.title : nil
    guard let location = settings.locationForDownload(picked: location, named: name) else { return }
    for (link, info) in ready {
      var options = self.options
      if !info.hasVideo { options.kind = .audio }
      media.add(link, info: info, options: options, location: location)
    }
    // Links that failed stay, so they can be read, fixed or tried again.
    let failed = links.filter { $0.info == nil }
    links = failed
    show(shown(failed))
    if failed.isEmpty {
      draft.reset()
      isLinkFocused = true
    }
  }

  /// Files, a page's files or torrents, the way the person chose them.
  private func addWeb() {
    guard draft.canAdd, let handler = draft.handler else { return }
    var location = draft.location == settings.downloadLocation ? nil : draft.location
    // Asked where to save only where the person wants that, and no category of their choice decides it. A server's folders
    // can't be browsed from here, so its own place or the one picked on the card is taken.
    if location == nil, store.remote == nil, handler != .torrents, draft.category == nil, settings.asksWhereToSave, settings.downloadCloud == nil {
      guard let asked = settings.locationForDownload(named: draft.isSingle ? draft.facts?.name : nil) else { return }
      location = asked
    }
    Task {
      guard await draft.add(on: web, store: store, location: location) else { return }
      clear()
    }
  }

  /// Takes the links as something else than what they were found to be.
  private func take(_ kind: LinkFacts.Kind) {
    let wasMedia = draft.handler == .media
    draft.choose(kind, on: web)
    if draft.handler == .media, !wasMedia {
      goOnAsMedia(PastedLinks(text))
    } else if draft.handler != .media, wasMedia {
      lookup?.cancel()
      for entry in links where SharedMedia.isShared(entry.link) { media.forget(entry.link) }
      links = []
    }
  }

  private func clear() {
    show("")
    reset()
    isLinkFocused = true
  }

  /// Puts text in the field that needs no looking at again.
  private func show(_ shown: String) {
    lookedAt = shown.trimmingCharacters(in: .whitespacesAndNewlines)
    text = shown
  }

  /// What the field says about links.
  private func shown(_ links: [LinkEntry]) -> String { links.map(\.label).joined(separator: "\n") }

  private func reset() {
    lookup?.cancel()
    // A file that nothing was chosen for isn't kept.
    for entry in links where SharedMedia.isShared(entry.link) { media.forget(entry.link) }
    links = []
    notice = nil
    draft.reset()
  }

  private func remove(_ id: String) {
    links.removeAll { $0.id == id }
    if SharedMedia.isShared(id) { media.forget(id) }
    show(shown(links))
  }

  private func retry(_ id: String) {
    guard let index = links.firstIndex(where: { $0.id == id }) else { return }
    links[index].state = .looking
    let link = links[index].link
    Task { await check(link) }
  }

  /// Takes the links from the clipboard and leaves everything else.
  private func paste(_ result: PasteLinksButton.Result) {
    switch result {
    case .text(let pasted): use(pasted)
    case .nothing: notice = .problem(String(localized: "There’s nothing to paste. Copy a web link first."))
    case .denied: notice = .problem(String(localized: "Swirl wasn’t allowed to read the clipboard. Click Paste to be asked again."))
    case .turnedOff:
      notice = .problem(String(localized: "Pasting is turned off for Swirl in System Settings › Privacy & Security."))
    }
  }

  /// - Parameter asMedia: For links that were found to be video or audio already, which go to the media downloader as before.
  /// - Parameter typed: Whether the person put it in the field themselves, rather than with Paste.
  private func use(_ pasted: String, asMedia: Bool = false, typed: Bool = false) {
    let files = SharedMedia.links(in: pasted)
    if !files.isEmpty {
      reset()
      startLookingUp(files)
      show(shown(links))
      return
    }
    let found = PastedLinks(pasted)
    let batch = asMedia ? LinkBatch(links: []) : LinkBatch(text: pasted)
    guard !found.links.isEmpty || !batch.isEmpty else {
      reset()
      if found.hasOtherText {
        notice = .problem(String(localized: "There are no links in this text. Copy the address of a file, a page, a video or a song and try again."))
      } else {
        notice = .problem(String(localized: "There’s nothing to paste. Copy a web link first."))
      }
      return
    }
    // What was there before makes room for them.
    reset()
    guard !batch.isEmpty else { return goOnAsMedia(found) }
    show(pasted.trimmingCharacters(in: .whitespacesAndNewlines))
    lookup = Task {
      guard let handler = await draft.start(batch, typed: typed, on: web), !Task.isCancelled else { return }
      if handler == .media { goOnAsMedia(found) }
    }
  }

  /// The media downloader looks the links up, as it always did.
  private func goOnAsMedia(_ found: PastedLinks) {
    guard !found.links.isEmpty else {
      notice = .problem(String(localized: "There are no web links in this text. Copy the address of a video or song and try again."))
      return
    }
    show(found.links.joined(separator: "\n"))
    startLookingUp(found.links)
    notice = found.hasOtherText ? .note(String(localized: "Only the links were used. Other text was left out.")) : nil
  }

  private func lookUp() {
    if !text.allSatisfy(\.isWhitespace) { use(text, typed: true) }
  }

  private func startLookingUp(_ found: [String]) {
    lookup?.cancel()
    links = found.map { LinkEntry(link: $0) }
    lookup = Task {
      // A few at a time: each one runs its own copy of yt-dlp.
      await withTaskGroup(of: Void.self) { group in
        var waiting = found.makeIterator()
        for _ in 0..<4 { if let link = waiting.next() { group.addTask { await check(link) } } }
        while await group.next() != nil, !Task.isCancelled {
          if let link = waiting.next() { group.addTask { await check(link) } }
        }
      }
      guard !Task.isCancelled, let info else { return }
      adaptKind(to: info)
      // Keep the last choice where these links have it, or the closest smaller one.
      if let height = options.maxHeight, !info.choices.contains(where: { $0.height == height }) {
        options.maxHeight = info.choices.first { $0.height <= height }?.height
      }
    }
  }

  /// A song has no choice, and the film after it has its own again.
  private func adaptKind(to info: MediaInfo) {
    if !info.hasVideo, options.kind == .video {
      options.kind = .audio
      wasVideo = true
    } else if info.hasVideo, wasVideo {
      options.kind = .video
      wasVideo = false
    }
  }

  private func check(_ link: String) async {
    let state: LinkEntry.State
    do {
      let info = try await media.info(for: link)
      state = info.isLive ? .failed(String(localized: "Live streams can’t be downloaded until they’ve ended.")) : .ready(info)
    } catch {
      state = .failed((error as? MediaError)?.message ?? error.localizedDescription)
    }
    guard !Task.isCancelled, let index = links.firstIndex(where: { $0.link == link }) else { return }
    links[index].state = state
  }
}

/// One pasted link and what became of it.
private struct LinkEntry: Identifiable, Equatable {
  enum State: Equatable {
    case looking
    case ready(MediaInfo)
    case failed(String)
  }

  var link: String
  var state: State = .looking
  var id: String { link }

  /// A file from another app goes by its name: its link says nothing to anyone.
  var label: String { SharedMedia.name(of: link) ?? link }
  var info: MediaInfo? { if case .ready(let info) = state { info } else { nil } }
  var message: String? { if case .failed(let message) = state { message } else { nil } }
}

/// One of several links: its picture and title, or why it can't be downloaded.
private struct LinkRow: View {
  let entry: LinkEntry
  let retry: () -> Void
  let remove: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      Group {
        switch entry.state {
        case .looking: ProgressView().controlSize(.small)
        case .ready(let info): MediaThumbnail(address: info.thumbnail, isAudio: !info.hasVideo, width: 50)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      }
      .frame(width: 50, height: 28)
      VStack(alignment: .leading, spacing: 1) {
        Text(entry.info?.title ?? entry.label)
          .lineLimit(1)
          .truncationMode(.middle)
        switch entry.state {
        case .looking: Text("Looking up the link…").foregroundStyle(.secondary)
        case .ready(let info): Text(info.detail).foregroundStyle(.secondary).lineLimit(1)
        case .failed(let message): Text(message).foregroundStyle(.orange).lineLimit(2).textSelection(.enabled)
        }
      }
      .font(.callout)
      Spacer(minLength: 4)
      if entry.message != nil {
        Button("Try Again", systemImage: "arrow.clockwise.circle", action: retry).help("Try Again")
      }
      Button("Remove Link", systemImage: "xmark.circle", action: remove).help("Remove Link")
    }
    .buttonStyle(.borderless)
    .labelStyle(.iconOnly)
    .padding(.vertical, 7)
    .accessibilityElement(children: .contain)
  }
}

/// What the link leads to.
private struct MediaPreview: View {
  let info: MediaInfo

  var body: some View {
    HStack(spacing: 14) {
      MediaThumbnail(address: info.thumbnail, isAudio: !info.hasVideo, width: 128)
      VStack(alignment: .leading, spacing: 4) {
        Text(info.title)
          .font(.title3.weight(.semibold))
          .lineLimit(2)
        Text(info.detail)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
    .accessibilityElement(children: .combine)
  }
}

/// A titled row of capsules, one of which is chosen, so every choice is visible at once.
private struct ChoiceRow<Value: Hashable>: View {
  let title: LocalizedStringKey
  let choices: [Value]
  @Binding var selection: Value
  let name: (Value) -> String

  init(_ title: LocalizedStringKey, choices: [Value], selection: Binding<Value>, name: @escaping (Value) -> String) {
    self.title = title
    self.choices = choices
    _selection = selection
    self.name = name
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
        .accessibilityAddTraits(.isHeader)
      FlowLayout(spacing: 7) {
        ForEach(choices, id: \.self) { choice in
          let isSelected = choice == selection
          Button { selection = choice } label: {
            Text(name(choice))
              .font(.callout.weight(isSelected ? .semibold : .regular))
              .monospacedDigit()
              .padding(.horizontal, 12)
              .padding(.vertical, 6)
              .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
              .background(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary.opacity(0.7)), in: .capsule)
              .contentShape(.capsule)
          }
          .buttonStyle(.plain)
          .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
      }
    }
  }
}

/// Shows where downloads go, and changes it.
struct LocationButton: View {
  @Binding var location: SaveLocation
  /// The person is asked when the download starts, unless they pick a place here.
  let asksLater: Bool

  var body: some View {
    LocationMenu(location: $location) {
      if asksLater { Label("Ask When Downloading", systemImage: "folder") } else { LocationLabel(location: location) }
    }
    .lineLimit(1)
    .menuIndicator(.hidden)
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .controlSize(.large)
    .fixedSize()
    .accessibilityLabel("Save To")
  }
}

/// Lays views out in lines, like words in a paragraph.
struct FlowLayout: Layout {
  var spacing: CGFloat = 8

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrange(subviews, width: proposal.width ?? .infinity).size
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (subview, point) in zip(subviews, arrange(subviews, width: bounds.width).points) {
      subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
    }
  }

  private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
    var points: [CGPoint] = []
    var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
    for subview in subviews {
      let size = subview.sizeThatFits(.unspecified)
      if x > 0, x + size.width > width {
        x = 0
        y += line + spacing
        line = 0
      }
      points.append(CGPoint(x: x, y: y))
      x += size.width + spacing
      line = max(line, size.height)
      widest = max(widest, x - spacing)
    }
    return (CGSize(width: widest, height: y + line), points)
  }
}

extension MediaInfo {
  /// Several links as one, so a single choice can apply to all of them.
  init(combining all: [MediaInfo]) {
    guard all.count > 1 else {
      self = all[0]
      return
    }
    self.init(title: "")
    hasVideo = all.contains(where: \.hasVideo)
    let videos = all.filter(\.hasVideo)
    let heights = Set(videos.flatMap { $0.choices.map(\.height) }).sorted(by: >)
    qualities = heights.map { height in
      // Each link downloads its best version up to this size.
      let bytes = videos.map { info in info.entries.isEmpty ? info.qualities.first { $0.height <= height }?.bytes : nil }
      return Quality(height: height, bytes: bytes.contains { $0 == nil } ? nil : bytes.reduce(0) { $0 + ($1 ?? 0) })
    }
    compatibleHeight = videos.allSatisfy { $0.isCompatible(maxHeight: nil) } ? .max : videos.compactMap(\.compatibleHeight).min()
  }

  /// "Someone · 12 items · 10:35".
  var detail: String {
    var parts: [String] = []
    if let author { parts.append(author) }
    if !entries.isEmpty { parts.append(String(localized: "\(entries.count) items")) }
    if let duration { parts.append(MediaFormat.duration(duration)) }
    return parts.joined(separator: " · ")
  }

  /// Qualities to choose from. A playlist's videos differ, so it gets the usual sizes.
  var choices: [Quality] {
    entries.isEmpty ? qualities : [2160, 1440, 1080, 720, 480, 360].map { Quality(height: $0) }
  }
}

extension MediaInfo.Quality {
  /// "2160p 4K", "1080p60" or "720p".
  var title: String {
    var name = "\(height)p"
    if let fps, fps > 30 { name += "\(fps)" }
    if height == 4320 { name += " 8K" } else if height == 2160 { name += " 4K" }
    return name
  }
}

extension VideoFormat {
  var title: String {
    switch self {
    case .mp4: "MP4"
    case .mov: "MOV"
    case .mkv: "MKV"
    case .webm: "WebM"
    case .avi: "AVI"
    case .flv: "FLV"
    case .original: String(localized: "Original")
    }
  }
}

extension AudioFormat {
  var title: String {
    switch self {
    case .mp3: "MP3"
    case .m4a: "M4A"
    case .wav: "WAV"
    case .flac: "FLAC"
    case .alac: "ALAC"
    case .aac: "AAC"
    case .opus: "Opus"
    case .vorbis: "OGG"
    case .original: String(localized: "Original")
    }
  }
}

enum MediaFormat {
  static func duration(_ seconds: Double) -> String {
    Duration.seconds(Int(seconds)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
  }

  /// "MP4 · 1080p" or "MP3 · 320 kbps".
  static func summary(_ options: MediaOptions) -> String {
    switch options.kind {
    case .video:
      return [options.videoFormat.title, options.maxHeight.map { "\($0)p" }].compactMap(\.self).joined(separator: " · ")
    case .audio:
      let rate = options.audioFormat.hasBitrate ? options.audioBitrate : nil
      return [options.audioFormat.title, rate.map { String(localized: "\($0) kbps") }].compactMap(\.self).joined(separator: " · ")
    }
  }
}
