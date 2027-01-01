import DownloadKit
import MediaKit
import SwiftUI

/// Paste one or more links. What they are is found out first: video and audio get a format and quality, files their name,
/// mirrors, checksum and sign-in, a page its files by kind.
struct MediaComposer: View {
  /// With an introduction, for when there's nothing below it yet.
  let isWelcoming: Bool
  @Bindable var lookup: LinkLookup
  @Environment(TorrentStore.self) private var store
  @Environment(MediaStore.self) private var media
  @Environment(WebDownloadStore.self) private var web
  @Environment(AppSettings.self) private var settings
  @FocusState private var isTyping: Bool

  private var showsContinue: Bool {
    if lookup.draft.isInspecting { return true }
    return lookup.isMedia && (lookup.links.isEmpty || lookup.isLooking || lookup.info == nil)
  }

  var body: some View {
    VStack(spacing: 12) {
      if isWelcoming, !lookup.isComposing { introduction }
      linkBar
      if let notice = lookup.notice {
        switch notice {
        case .problem(let text): NoticeLabel(text: text)
        case .note(let text): NoticeLabel(text: text, symbol: "info.circle", tint: .secondary)
        }
      }
      if lookup.draft.facts != nil { LinkKindRow(draft: lookup.draft, choose: lookup.take) }
      if lookup.isMedia, lookup.links.count > 1 || lookup.info != nil {
        card.transition(Motion.isReduced ? .opacity : .scale(scale: 0.94, anchor: .top).combined(with: .opacity))
      } else if !lookup.isMedia, let handler = lookup.draft.handler {
        // While a paired server is shown, its folders, connections and categories are the places (ServerFolders.swift).
        WebLinkCard(draft: lookup.draft, handler: handler, choose: lookup.take)
          .serverCategoryPlaces()
          .transition(Motion.isReduced ? .opacity : .scale(scale: 0.94, anchor: .top).combined(with: .opacity))
      } else {
        status
      }
    }
    .moves(with: lookup.links)
    .moves(with: lookup.notice)
    .moves(with: lookup.draft.handler)
    .fileImporter(isPresented: $lookup.isAsking, allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      if lookup.isMedia {
        lookup.download(to: .folder(url), with: media)
      } else {
        Task { if await lookup.addFiles(to: .folder(url), store: store) { Haptics.play(.success) } else { Haptics.play(.failure) } }
      }
    }
    .onAppear {
      // The page may come back, or be made again, in the middle of choosing.
      if lookup.links.isEmpty {
        lookup.location = settings.downloadLocation
        lookup.options = media.options
      }
      #if DEBUG
      if let screen = Demo.value("-screen"), ["media-choices", "media-links"].contains(screen) { lookup.showSamples(several: screen == "media-links") }
      #endif
    }
    .onChange(of: store.mediaRequest, initial: true) { old, new in
      guard new > 0, old != new || !store.mediaDraft.isEmpty || !store.linksDraft.isEmpty else { return }
      if !store.linksDraft.isEmpty {
        // Links that are asked about first, such as from the sheet for magnet links.
        lookup.text = store.linksDraft
        store.linksDraft = ""
        lookup.lookUp(on: media, web: web)
      } else if store.mediaDraft.isEmpty {
        isTyping = true
      } else {
        // What comes this way was found to be video or audio already.
        lookup.text = store.mediaDraft
        store.mediaDraft = ""
        lookup.use(lookup.text, on: media, web: web, asMedia: true)
      }
    }
  }

  private var introduction: some View {
    VStack(spacing: 8) {
      Image(systemName: "arrow.down.circle.fill").font(.system(size: 46)).foregroundStyle(.tint).padding(.bottom, 4).accessibilityHidden(true)
      Text("Download from the Web").font(.title2.weight(.bold))
      Text("Save files, videos, music and playlists, and the files a page links to.").foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .padding(.top, 8)
    .padding(.bottom, 12)
  }

  // MARK: Link

  private var linkBar: some View {
    HStack(spacing: 8) {
      Image(systemName: "link").font(.title3).foregroundStyle(.secondary).barText().accessibilityHidden(true)
      TextField("Links", text: $lookup.text, prompt: Text("Paste one or more links"), axis: .vertical)
        .lineLimit(1...5)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.URL)
        .submitLabel(.go)
        .focused($isTyping)
        .onChange(of: lookup.text) {
          // Return means go on, though the field can hold several lines.
          if lookup.text.hasSuffix("\n"), isTyping {
            lookup.text.removeLast()
            isTyping = false
            lookup.lookUp(on: media, web: web)
          } else {
            lookup.textChanged()
          }
        }
      if lookup.text.isEmpty {
        PasteButton(payloadType: String.self) { lookup.use($0.joined(separator: "\n"), on: media, web: web) }
          .labelStyle(.iconOnly)
          .buttonBorderShape(.capsule)
      } else {
        Button { lookup.clear() } label: { Label("Clear", systemImage: "xmark.circle.fill").fingerSized(width: 32, height: Metrics.touch) }
          .labelStyle(.iconOnly)
          .font(.title3)
          .foregroundStyle(.secondary)
          .barText()
          .buttonStyle(.pressSmall)
        if showsContinue {
          Button {
            isTyping = false
            lookup.lookUp(on: media, web: web)
          } label: {
            Group { if lookup.isLooking || lookup.draft.isInspecting { ProgressView().tint(.white) } else { Image(systemName: "arrow.right").fontWeight(.bold) } }
              .foregroundStyle(.white)
              .barText()
              .frame(width: 40, height: 40)
              .background(Color.accentColor.gradient, in: .circle)
              .fingerSized()
          }
          .buttonStyle(.pressSmall)
          .disabled(lookup.isLooking || lookup.draft.isInspecting)
          .accessibilityLabel("Continue")
        }
      }
    }
    .padding(.leading, 16)
    .padding(.trailing, 12)
    .padding(.vertical, 8)
    .frame(minHeight: 60)
    .card(radius: 30)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("links")
  }

  /// Below the bar while there's only one link. Several get a row each instead.
  @ViewBuilder private var status: some View {
    if let message = lookup.links.first?.message {
      NoticeLabel(text: message)
    } else if lookup.isLooking || lookup.draft.isInspecting {
      Text("Looking up the link…").font(.callout).foregroundStyle(.secondary)
    } else if isWelcoming, lookup.notice == nil {
      VStack(spacing: 8) {
        Text("To download several at once, paste one link per line.")
        Text("A numbered series like file[001-100].zip becomes one download for each.")
        Text("Works with YouTube, Vimeo, SoundCloud and many other sites. Only download what you have the right to.")
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
    }
  }

  // MARK: Choices

  private var card: some View {
    VStack(alignment: .leading, spacing: 16) {
      if lookup.links.count > 1 {
        summary
        VStack(spacing: 0) {
          ForEach(lookup.links) { entry in
            linkRow(entry)
            if entry.id != lookup.links.last?.id { Divider().padding(.leading, 78) }
          }
        }
      } else if let info = lookup.info {
        HStack(spacing: 12) {
          MediaThumbnail(address: info.thumbnail, isAudio: !info.hasVideo, width: 136)
          VStack(alignment: .leading, spacing: 4) {
            Text(info.title).font(.headline).lineLimit(3)
            Text(info.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
          }
        }
        .accessibilityElement(children: .combine)
      }
      if let info = lookup.info { choices(info) }
    }
    .padding(16)
    .card()
  }

  private var summary: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("\(lookup.links.count) links").font(.headline)
      Group {
        if lookup.isLooking {
          Text("\(lookup.links.count { $0.state != .looking }) of \(lookup.links.count) checked")
        } else if lookup.failures > 0 {
          Label("\(lookup.failures) links can’t be downloaded", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
          Text("All ready to download")
        }
      }
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .monospacedDigit()
    }
  }

  private func linkRow(_ entry: LinkEntry) -> some View {
    HStack(spacing: 12) {
      Group {
        switch entry.state {
        case .looking: ProgressView()
        case .ready(let info): MediaThumbnail(address: info.thumbnail, isAudio: !info.hasVideo, width: 66, radius: 8)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      }
      .frame(width: 66, height: 38)
      VStack(alignment: .leading, spacing: 2) {
        Text(entry.info?.title ?? entry.label).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
        Group {
          switch entry.state {
          case .looking: Text("Looking up the link…")
          case .ready(let info): Text(info.detail).lineLimit(1)
          case .failed(let message): Text(message).foregroundStyle(.orange).lineLimit(3)
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      Menu {
        if entry.message != nil { Button("Try Again", systemImage: "arrow.clockwise") { lookup.retry(entry.id, on: media) } }
        Button("Remove Link", systemImage: "xmark", role: .destructive) { lookup.remove(entry.id) }
      } label: {
        Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).fingerSized(width: Metrics.touch, height: Metrics.touch)
      }
    }
    .padding(.vertical, 4)
  }

  @ViewBuilder private func choices(_ info: MediaInfo) -> some View {
    if info.hasVideo {
      Picker("Download As", selection: $lookup.options.kind) {
        Label("Video", systemImage: "film").tag(MediaKind.video)
        Label("Audio", systemImage: "music.note").tag(MediaKind.audio)
      }
      .pickerStyle(.segmented)
    }
    if lookup.options.kind == .video {
      ChoiceRow("Format", choices: VideoFormat.allCases, selection: $lookup.options.videoFormat) { $0.title }
      ChoiceRow("Quality", choices: [nil] + info.choices.map(\.height), selection: $lookup.options.maxHeight) { height in
        guard let height else { return String(localized: "Best") }
        return info.choices.first { $0.height == height }?.title ?? "\(height)p"
      }
      if lookup.options.videoFormat == .mp4, info.entries.isEmpty, !info.isCompatible(maxHeight: lookup.options.maxHeight) {
        Toggle(isOn: $lookup.options.convertsForQuickTime) {
          Text("Convert for this device")
          Text("This quality uses a newer format that some apps can’t play. Converting takes longer.")
        }
      }
    } else {
      ChoiceRow("Format", choices: AudioFormat.allCases, selection: $lookup.options.audioFormat) { $0.title }
      if lookup.options.audioFormat.hasBitrate {
        ChoiceRow("Quality", choices: [nil] + MediaOptions.audioBitrates.map(Optional.some), selection: $lookup.options.audioBitrate) { rate in
          rate.map { String(localized: "\($0) kbps") } ?? String(localized: "Best")
        }
      }
    }
    Divider()
    DestinationRow(location: $lookup.location)
  }
}

extension LinkLookup {
  /// The links that were found, with the choices for all of them.
  func download(to location: SaveLocation, with media: MediaStore) {
    guard !isLooking, !ready.isEmpty else { return }
    Haptics.play(.success)
    Motion.run {
      for (link, info) in ready {
        var options = options
        if !info.hasVideo { options.kind = .audio }
        media.add(link, info: info, options: options, location: location)
      }
      keepFailures()
    }
  }
}

/// Always in sight while there's something to choose, however long the choices are.
struct DownloadBar: View {
  let lookup: LinkLookup
  @Environment(MediaStore.self) private var media
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings

  var body: some View {
    if !lookup.isMedia, let handler = lookup.draft.handler {
      WebDownloadButton(lookup: lookup, handler: handler)
    } else if let info = lookup.info {
      Button {
        if settings.asks(for: lookup.location) { lookup.isAsking = true } else { lookup.download(to: lookup.location, with: media) }
      } label: {
        VStack(spacing: 0) {
          Label(lookup.ready.count == 1 && info.entries.isEmpty ? "Download File" : "Download All", systemImage: "arrow.down").font(.headline)
          if let size = lookup.estimatedSize(info) { Text("About \(Format.bytes(size))").font(.caption).monospacedDigit().opacity(0.85) }
        }
        .foregroundStyle(.white)
        .barText()
        .frame(maxWidth: .infinity, minHeight: Metrics.row, maxHeight: Metrics.row)
        .contentShape(.capsule)
      }
      .buttonStyle(.plain)
      .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
      .disabled(lookup.isLooking)
      .opacity(lookup.isLooking ? 0.5 : 1)
    }
  }
}

/// A titled row of chips, one of which is chosen, so every choice is visible at once.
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
      Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
      FlowLayout(spacing: 8) {
        ForEach(choices, id: \.self) { choice in
          let isOn = choice == selection
          Button {
            Haptics.play(.tick)
            withAnimation(Motion.considerate(Motion.light)) { selection = choice }
          } label: {
            Text(name(choice))
              .font(.subheadline.weight(isOn ? .semibold : .regular))
              .monospacedDigit()
              .padding(.horizontal, 16)
              .frame(minWidth: 52, minHeight: 36)
              .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
              .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.well), in: .capsule)
              .padding(.vertical, 4)
              .contentShape(.rect)
          }
          .buttonStyle(PressStyle(scale: 0.93))
          .accessibilityAddTraits(isOn ? .isSelected : [])
        }
      }
    }
  }
}
