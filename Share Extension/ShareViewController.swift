import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The Share menu's "Swirl": takes films, songs, web links, torrent files and magnet links from other apps, and opens Swirl with them.
/// With paired servers that let this Mac add, it first asks where torrents go. It doesn't hold this Mac's key for
/// them, so the app sends them there.
final class ShareViewController: NSViewController {
  private let state = ShareState()

  override func loadView() {
    view = NSHostingView(rootView: ShareView(state: state, add: { [weak self] in self?.hand(over: $0) }) { [weak self] in self?.close() })
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    Task {
      let items = await ShareTypes.read(providers)
      guard !items.isEmpty else {
        state.problem = String(localized: "Share a video, a song, a web address, a torrent file or a magnet link.")
        return
      }
      state.items = items
      if let list = SharedServers.read(), list.servers.contains(where: \.takesShared), items.contains(where: SharedInbox.canGoToServer) {
        state.destinations = Destination.all(list)
      } else {
        hand(over: nil)
      }
    }
  }

  /// - Parameter target: Nil for what Swirl shows, "device", or a server's ID. What a server can't take stays on this Mac.
  private func hand(over target: String?) {
    do {
      for item in state.items { try SharedInbox.add(item, for: target == nil || SharedInbox.canGoToServer(item) ? target : "device") }
      if let app = URL(string: "swirl://shared") { NSWorkspace.shared.open(app) }
      close()
    } catch {
      state.problem = String(localized: "Share a video, a song, a web address, a torrent file or a magnet link.")
    }
  }

  private func close() { extensionContext?.completeRequest(returningItems: nil) }
}

@Observable
@MainActor
private final class ShareState {
  var problem: String?
  var items: [SharedInbox.Item] = []
  /// Offered when there are servers to choose from, and something they could take.
  var destinations: [Destination] = []
}

/// Where what's shared can go: what Swirl shows, this Mac, or a paired server that lets this Mac add.
private struct Destination: Identifiable, Hashable {
  /// Nil for what Swirl shows, "device", or the server's ID (`SharedInbox.Parcel.target`).
  var target: String?
  var name: String
  var id: String { target ?? "shown" }

  static func all(_ list: SharedServers) -> [Destination] {
    let device = list.device.isEmpty ? String(localized: "This Mac") : list.device
    let shown = list.shownName.isEmpty ? device : list.shownName
    return [Destination(target: nil, name: String(localized: "Shown in Swirl: \(shown)")), Destination(target: "device", name: device)]
      + list.servers.filter(\.takesShared).map { Destination(target: $0.id, name: $0.name) }
  }
}

private struct ShareView: View {
  let state: ShareState
  let add: (String?) -> Void
  let close: () -> Void
  @State private var chosen = "shown"

  var body: some View {
    VStack(spacing: 10) {
      LayeredArrow(size: 52)
      if let problem = state.problem {
        Text("Nothing to Add").font(.headline)
        Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        Button("Close", action: close).keyboardShortcut(.defaultAction).padding(.top, 4)
      } else if !state.destinations.isEmpty {
        Text("Add to Swirl").font(.headline)
        Picker("Add To", selection: $chosen) {
          ForEach(state.destinations) { Text(verbatim: $0.name).tag($0.id) }
        }
        .fixedSize()
        if state.items.contains(where: { !SharedInbox.canGoToServer($0) }), chosen != "shown", chosen != "device" {
          Text("Videos, songs and web addresses stay on this Mac.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          Button("Cancel", action: close).keyboardShortcut(.cancelAction)
          Button("Add") { add(state.destinations.first { $0.id == chosen }?.target) }.keyboardShortcut(.defaultAction)
        }
        .padding(.top, 4)
      } else {
        Text("Adding to Swirl…").font(.headline)
        ProgressView().controlSize(.small)
      }
    }
    .padding(24)
    .frame(width: 300)
  }
}

@MainActor
private enum ShareTypes {
  private static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)

  static func read(_ providers: [NSItemProvider]) async -> [SharedInbox.Item] {
    var items: [SharedInbox.Item] = []
    for provider in providers {
      // The Finder shares the file itself, and others a copy of it.
      let types = provider.registeredContentTypes
      if let file = await file(from: provider) {
        if file.pathExtension.lowercased() == "torrent" {
          // Larger than any torrent file the app opens: it isn't read at all.
          if let data = SharedFolder.data(at: file, limit: SharedInbox.torrentLimit) { items.append(.torrent(data, name: file.lastPathComponent)) }
        } else if (try? file.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .audiovisualContent) == true,
          let item = try? SharedInbox.keep(file, named: file.lastPathComponent)
        {
          items.append(item)
        }
      } else if let type = types.first(where: { $0.conforms(to: torrent) || $0.conforms(to: .audiovisualContent) }) {
        if let item = await copy(type, from: provider) { items.append(item) }
      } else if let link = await link(from: provider) {
        items.append(.link(link))
      }
    }
    return items
  }

  private static func file(from provider: NSItemProvider) async -> URL? {
    guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
    return await withCheckedContinuation { continuation in
      _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.isFileURL == true ? url : nil) }
    }
  }

  private static func copy(_ type: UTType, from provider: NSItemProvider) async -> SharedInbox.Item? {
    let suggested = provider.suggestedName
    return await withCheckedContinuation { continuation in
      _ = provider.loadFileRepresentation(for: type) { url, _, _ in
        guard let url else { return continuation.resume(returning: nil) }
        let end = url.pathExtension, name = suggested.map { ($0 as NSString).pathExtension.isEmpty && !end.isEmpty ? $0 + "." + end : $0 } ?? url.lastPathComponent
        if type.conforms(to: .audiovisualContent) {
          continuation.resume(returning: try? SharedInbox.keep(url, named: name.replacingOccurrences(of: "/", with: " ")))
        } else {
          continuation.resume(returning: SharedFolder.data(at: url, limit: SharedInbox.torrentLimit).map { .torrent($0, name: name) })
        }
      }
    }
  }

  /// The first link in what was shared: an address, or text with one in it.
  private static func link(from provider: NSItemProvider) async -> String? {
    if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), provider.canLoadObject(ofClass: URL.self) {
      return await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url?.absoluteString) }
      }
    }
    guard provider.canLoadObject(ofClass: String.self) else { return nil }
    let text: String? = await withCheckedContinuation { continuation in
      _ = provider.loadObject(ofClass: String.self) { text, _ in continuation.resume(returning: text) }
    }
    return text?.split(whereSeparator: \.isWhitespace).map(String.init).first {
      $0.lowercased().hasPrefix("magnet:?") || $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://")
    }
  }
}
