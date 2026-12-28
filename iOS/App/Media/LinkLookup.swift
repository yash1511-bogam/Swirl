import Foundation
import MediaKit
import Observation

/// One pasted link and what became of it.
struct LinkEntry: Identifiable, Equatable {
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

/// The links someone pasted, looked up a few at a time, and the choices for all of them together.
@Observable
@MainActor
final class LinkLookup {
  enum Notice: Equatable {
    case problem(String)
    case note(String)
  }

  var text = ""
  private(set) var links: [LinkEntry] = []
  var notice: Notice?
  var options = MediaOptions()
  var location: SaveLocation = .folder(FolderAccess.defaultDownloadsFolder)
  /// For the folder to save to.
  var isAsking = false
  @ObservationIgnored private var lookup: Task<Void, Never>?
  @ObservationIgnored private weak var media: MediaStore?
  /// Whether it was only a song that made it audio.
  @ObservationIgnored private var wasVideo = false

  var ready: [(link: String, info: MediaInfo)] { links.compactMap { entry in entry.info.map { (entry.link, $0) } } }
  var isLooking: Bool { links.contains { $0.state == .looking } }
  var failures: Int { links.count { $0.message != nil } }
  /// What there is to choose from: one link's details, or several combined.
  var info: MediaInfo? { ready.isEmpty ? nil : MediaInfo(combining: ready.map(\.info)) }

  func lookUp(on media: MediaStore) { if !text.allSatisfy(\.isWhitespace) { use(text, on: media) } }

  /// Takes the links out of some text and leaves everything else.
  func use(_ pasted: String, on media: MediaStore) {
    self.media = media
    let files = SharedMedia.links(in: pasted)
    if !files.isEmpty {
      reset()
      start(files, on: media)
      text = shown
      return
    }
    let found = PastedLinks(pasted)
    guard !found.links.isEmpty else {
      reset()
      notice = .problem(
        found.hasMagnetLink
          ? String(localized: "That’s a magnet link. Choose Add Magnet Link instead.")
          : found.hasOtherText
            ? String(localized: "There are no web links in this text. Copy the address of a video or song and try again.")
            : String(localized: "There’s nothing to paste. Copy a web link first."))
      return
    }
    // What was there before makes room for them.
    reset()
    text = found.links.joined(separator: "\n")
    start(found.links, on: media)
    notice = found.hasOtherText ? .note(String(localized: "Only the links were used. Other text was left out.")) : nil
  }

  /// What the field says about the links.
  private var shown: String { links.map(\.label).joined(separator: "\n") }

  func reset() {
    lookup?.cancel()
    // A file that nothing was chosen for isn't kept.
    for entry in links where SharedMedia.isShared(entry.link) { media?.forget(entry.link) }
    links = []
    notice = nil
  }

  func clear() {
    text = ""
    reset()
  }

  /// Different links need looking up again.
  func textChanged() { if !links.isEmpty, text != shown, PastedLinks(text).links != links.map(\.link) { reset() } }

  func remove(_ id: String) {
    links.removeAll { $0.id == id }
    if SharedMedia.isShared(id) { media?.forget(id) }
    text = shown
  }

  func retry(_ id: String, on media: MediaStore) {
    guard let index = links.firstIndex(where: { $0.id == id }) else { return }
    links[index].state = .looking
    let link = links[index].link
    Task { await check(link, on: media) }
  }

  /// Links that failed stay, so they can be read, fixed or tried again.
  func keepFailures() {
    links = links.filter { $0.info == nil }
    text = shown
  }

  private func start(_ found: [String], on media: MediaStore) {
    lookup?.cancel()
    links = found.map { LinkEntry(link: $0) }
    lookup = Task {
      await withTaskGroup(of: Void.self) { group in
        var waiting = found.makeIterator()
        for _ in 0..<2 { if let link = waiting.next() { group.addTask { await self.check(link, on: media) } } }
        while await group.next() != nil, !Task.isCancelled {
          if let link = waiting.next() { group.addTask { await self.check(link, on: media) } }
        }
      }
      guard !Task.isCancelled, let info else { return }
      // A song has no choice, and the film after it has its own again.
      if !info.hasVideo, options.kind == .video {
        options.kind = .audio
        wasVideo = true
      } else if info.hasVideo, wasVideo {
        options.kind = .video
        wasVideo = false
      }
      // Keep the last choice where these links have it, or the closest smaller one.
      if let height = options.maxHeight, !info.choices.contains(where: { $0.height == height }) {
        options.maxHeight = info.choices.first { $0.height <= height }?.height
      }
    }
  }

  private func check(_ link: String, on media: MediaStore) async {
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

  #if DEBUG
  /// Links that have been looked up already, for reviewing the interface.
  func showSamples(several: Bool) {
    links = [LinkEntry(link: "https://example.org/big-buck-bunny", state: .ready(Demo.link))]
    if several {
      links.append(LinkEntry(link: "https://example.org/2", state: .looking))
      links.append(LinkEntry(link: "https://example.org/3", state: .failed(MediaError.needsSignIn.message)))
    }
    text = links.map(\.link).joined(separator: "\n")
  }
  #endif

  func estimatedSize(_ info: MediaInfo) -> Int64? {
    guard options.kind == .video, info.entries.isEmpty else {
      guard options.kind == .audio, options.audioFormat.hasBitrate, let rate = options.audioBitrate, let duration = info.duration else { return nil }
      return Int64(duration * Double(rate) * 125)
    }
    return info.qualities.first { options.maxHeight == nil || $0.height <= options.maxHeight! }?.bytes.flatMap { $0 > 0 ? $0 : nil }
  }
}
