import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// The Share sheet's "Swirl": takes films, songs, web links, torrent files and magnet links from other apps, and adds them at once.
final class ShareViewController: UIViewController {
  override func viewDidLoad() {
    super.viewDidLoad()
    let items = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    let host = UIHostingController(
      rootView: ShareView(providers: items) { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) })
    addChild(host)
    host.view.frame = view.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(host.view)
    host.didMove(toParent: self)
  }
}

/// What was shared, before it's handed over.
private struct Shared: Identifiable {
  let id = UUID()
  var item: SharedInbox.Item
  var title: String
  var symbol: String
  /// Goes to Video & Audio, where its format is chosen.
  var isMedia = false
  /// A web address, which the app looks at to see what it is: a file, a page with a video, or a torrent.
  var isLink = false
}

/// Where what's shared can go: what Swirl shows, this device, or a paired server that lets this device add. The
/// extension doesn't hold this device's key, so the app sends it there.
private struct Destination: Identifiable, Hashable {
  /// Nil for what Swirl shows, "device", or the server's ID (`SharedInbox.Parcel.target`).
  var target: String?
  var name: String
  var detail: String?
  var symbol: String
  var id: String { target ?? "shown" }

  @MainActor static func all(_ list: SharedServers) -> [Destination] {
    let device = list.device.isEmpty ? String(localized: "This Device") : list.device
    return [
      Destination(target: nil, name: String(localized: "Shown in Swirl"), detail: list.shownName.isEmpty ? device : list.shownName, symbol: "arrow.left.arrow.right"),
      Destination(target: "device", name: device, symbol: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"),
    ] + list.servers.filter(\.takesShared).map { Destination(target: $0.id, name: $0.name, symbol: "server.rack") }
  }
}

private struct ShareView: View {
  let providers: [NSItemProvider]
  let close: () -> Void
  @State private var found: [Shared] = []
  @State private var isLoading = true
  @State private var isAdded = false
  @State private var problem: String?
  /// Offered when there are servers to choose from, and something they could take.
  @State private var destinations: [Destination] = []
  @State private var chosen: String?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          LayeredArrow(size: 76).scaleEffect(isAdded ? 1.08 : 1).padding(.top, 12)
          Text(title).font(.title2.weight(.bold)).multilineTextAlignment(.center).contentTransition(.opacity)
          if let problem {
            Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center)
          } else if isAdded, let server = chosenServer {
            Text(found.allSatisfy { SharedInbox.canGoToServer($0.item) }
              ? "Swirl sends it to “\(server)” as soon as you open it."
              : "Swirl sends torrents to “\(server)” as soon as you open it. Videos, songs and web addresses stay on this device.")
              .foregroundStyle(.secondary).multilineTextAlignment(.center)
          } else if isAdded {
            Text(
              found.contains(where: \.isMedia)
                ? "Open Swirl to choose the format and quality."
                : found.contains(where: \.isLink) ? "Swirl sees what it is as soon as you open it: a file, a video or a torrent." : "It starts as soon as you open Swirl.")
              .foregroundStyle(.secondary).multilineTextAlignment(.center)
          } else if isLoading {
            ProgressView()
          }
          VStack(spacing: 8) {
            ForEach(found) { item in
              HStack(spacing: 12) {
                Image(systemName: isAdded ? "checkmark.circle.fill" : item.symbol)
                  .font(.title3)
                  .foregroundStyle(isAdded ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                  .contentTransition(.symbolEffect(.replace))
                  .frame(width: 30)
                Text(verbatim: item.title).lineLimit(3).truncationMode(.middle)
                Spacer(minLength: 0)
              }
              .padding(16)
              .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 20, style: .continuous))
            }
          }
          if !destinations.isEmpty, !isAdded { choice }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
      }
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", action: close) } }
      .modifier(BarOnTop())
    }
    .sensoryFeedback(trigger: isAdded) { _, isAdded in
      isAdded && UserDefaults(suiteName: SharedFolder.group)?.object(forKey: SharedInbox.hapticsKey) as? Bool ?? true ? .success : nil
    }
    .task {
      await load()
      guard !found.isEmpty else { return }
      // With paired servers that could take it, the person says where it goes. Otherwise it's added at once, as always.
      if let list = SharedServers.read(), list.servers.contains(where: \.takesShared), found.contains(where: { SharedInbox.canGoToServer($0.item) }) {
        destinations = Destination.all(list)
      } else {
        add()
      }
    }
  }

  private var chosenServer: String? { chosen.flatMap { id in destinations.first { $0.target == id && id != "device" }?.name } }

  private var choice: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Add To").font(.headline).padding(.top, 8)
      ForEach(destinations) { place in
        Button {
          chosen = place.target
        } label: {
          HStack(spacing: 12) {
            Image(systemName: place.symbol).font(.title3).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
              Text(verbatim: place.name).foregroundStyle(.primary)
              if let detail = place.detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if chosen == place.target { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint) }
          }
          .padding(14)
          .frame(minHeight: 44)
          .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 18, style: .continuous))
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen == place.target ? .isSelected : [])
      }
      Button(action: add) { Text("Add").frame(maxWidth: .infinity).padding(.vertical, 6) }
        .buttonStyle(.borderedProminent)
        .padding(.top, 8)
    }
  }

  private var title: LocalizedStringKey {
    if problem != nil { return "Nothing to Add" }
    return isAdded ? "Added to Swirl" : "Add to Swirl"
  }

  private func load() async {
    for provider in providers {
      if provider.hasItemConformingToTypeIdentifier(ShareTypes.torrent.identifier) {
        if let (data, name) = await ShareTypes.file(from: provider) {
          found.append(Shared(item: .torrent(data, name: name), title: name, symbol: "document.fill"))
        }
      } else if let type = ShareTypes.media(in: provider) {
        // A copy of a long film takes a moment.
        switch await ShareTypes.keep(type, from: provider) {
        case .success(let (item, name)): found.append(Shared(item: item, title: name, symbol: type.conforms(to: .audio) ? "music.note" : "film", isMedia: true))
        case .failure(let error): problem = error.localizedDescription
        }
      } else if let link = await ShareTypes.link(from: provider) {
        if link.lowercased().hasPrefix("magnet:") {
          found.append(Shared(item: .link(link), title: Self.name(ofMagnet: link) ?? String(localized: "Magnet Link"), symbol: "link"))
        } else {
          found.append(Shared(item: .link(link), title: link, symbol: link.hasSuffix(".torrent") ? "document.fill" : "link", isLink: true))
        }
      }
    }
    isLoading = false
    if found.isEmpty, problem == nil { problem = String(localized: "Share a video, a song, a web address, a torrent file or a magnet link.") }
  }

  private func add() {
    do {
      // What a server can't take stays on this device, wherever the rest goes.
      let target = chosen
      for item in found {
        try SharedInbox.add(item.item, for: target == nil || SharedInbox.canGoToServer(item.item) ? target : "device")
      }
      withAnimation(.spring(duration: 0.4, bounce: 0.3)) { isAdded = true }
      Task {
        await offerToOpen()
        try? await Task.sleep(for: .seconds(1.6))
        close()
      }
    } catch {
      problem = error.localizedDescription
    }
  }

  /// iOS doesn't let a share extension open its app. A tap on a notification does.
  private func offerToOpen() async {
    let center = UNUserNotificationCenter.current(), status = await center.notificationSettings().authorizationStatus
    guard status == .authorized || status == .provisional, let first = found.first else { return }
    let content = UNMutableNotificationContent()
    content.title = String(localized: "Added to Swirl")
    if let server = chosenServer, SharedInbox.canGoToServer(first.item) {
      content.body = String(localized: "\(first.title): tap to send it to “\(server)”.")
    } else {
      content.body = first.isMedia ? String(localized: "\(first.title): tap to choose the format and quality.") : first.title
    }
    content.threadIdentifier = "shared"
    try? await center.add(UNNotificationRequest(identifier: "shared", content: content, trigger: nil))
  }

  private static func name(ofMagnet link: String) -> String? {
    URLComponents(string: link)?.queryItems?.first { $0.name == "dn" }?.value?.replacingOccurrences(of: "+", with: " ")
  }
}

@MainActor
private enum ShareTypes {
  static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)

  static func file(from provider: NSItemProvider) async -> (Data, String)? {
    await withCheckedContinuation { continuation in
      _ = provider.loadFileRepresentation(forTypeIdentifier: torrent.identifier) { url, _ in
        // Larger than any torrent file the app opens: it isn't read at all.
        guard let url, let data = SharedFolder.data(at: url, limit: SharedInbox.torrentLimit) else { return continuation.resume(returning: nil) }
        continuation.resume(returning: (data, url.lastPathComponent))
      }
    }
  }

  /// The most exact type of film or song it has.
  static func media(in provider: NSItemProvider) -> UTType? {
    provider.registeredContentTypes.first { $0.conforms(to: .audiovisualContent) && $0 != .audiovisualContent }
      ?? provider.registeredContentTypes.first { $0.conforms(to: .audiovisualContent) }
  }

  static func keep(_ type: UTType, from provider: NSItemProvider) async -> Result<(SharedInbox.Item, String), any Error> {
    let suggested = provider.suggestedName
    return await withCheckedContinuation { continuation in
      _ = provider.loadFileRepresentation(for: type) { url, _, error in
        guard let url else { return continuation.resume(returning: .failure(error ?? CocoaError(.fileReadUnknown))) }
        // Photos and others give their copies names that say nothing.
        let end = url.pathExtension, name = suggested.map { ($0 as NSString).pathExtension.isEmpty && !end.isEmpty ? $0 + "." + end : $0 } ?? url.lastPathComponent
        // The file is only there until this returns.
        continuation.resume(returning: Result { (try SharedInbox.keep(url, named: name.replacingOccurrences(of: "/", with: " ")), name) })
      }
    }
  }

  /// The first link in what was shared: an address, or text with one in it.
  static func link(from provider: NSItemProvider) async -> String? {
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

/// On an iPhone that folds, a single button isn't worth a rail that takes a fifth of the width.
private struct BarOnTop: ViewModifier {
  func body(content: Content) -> some View {
    if #available(iOS 27.1, *) { content.toolbarVerticalBehavior(.disabled) } else { content }
  }
}
