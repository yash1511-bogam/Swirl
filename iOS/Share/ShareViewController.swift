import SwiftUI
import UniformTypeIdentifiers

/// The Share sheet's "Swirl": takes torrent files, magnet links and web links from other apps.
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
}

private struct ShareView: View {
  let providers: [NSItemProvider]
  let close: () -> Void
  @State private var found: [Shared] = []
  @State private var isLoading = true
  @State private var isAdded = false
  @State private var problem: String?

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          LayeredArrow(size: 76).scaleEffect(isAdded ? 1.08 : 1).padding(.top, 12)
          Text(title).font(.title2.weight(.bold)).multilineTextAlignment(.center).contentTransition(.opacity)
          if let problem {
            Text(problem).foregroundStyle(.secondary).multilineTextAlignment(.center)
          } else if isAdded {
            Text("It starts as soon as you open Swirl.").foregroundStyle(.secondary).multilineTextAlignment(.center)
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
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
      }
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark", action: close) } }
      .modifier(BarOnTop())
      .safeAreaInset(edge: .bottom) {
        if !found.isEmpty, !isAdded {
          Button(action: add) {
            Label("Add to Swirl", systemImage: "arrow.down").font(.headline).foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 56).contentShape(.capsule)
          }
          .buttonStyle(.plain)
          .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
          .padding(.horizontal, 20)
          .padding(.bottom, 8)
        }
      }
    }
    .sensoryFeedback(trigger: isAdded) { _, isAdded in
      isAdded && UserDefaults(suiteName: SharedFolder.group)?.object(forKey: SharedInbox.hapticsKey) as? Bool ?? true ? .success : nil
    }
    .task { await load() }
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
      } else if let link = await ShareTypes.link(from: provider) {
        if link.lowercased().hasPrefix("magnet:") {
          found.append(Shared(item: .link(link), title: Self.name(ofMagnet: link) ?? String(localized: "Magnet Link"), symbol: "link"))
        } else {
          found.append(Shared(item: .link(link), title: link, symbol: link.hasSuffix(".torrent") ? "document.fill" : "play.rectangle"))
        }
      }
    }
    isLoading = false
    if found.isEmpty { problem = String(localized: "Share a torrent file, a magnet link or a web address.") }
  }

  private func add() {
    do {
      for item in found { try SharedInbox.add(item.item) }
      withAnimation(.spring(duration: 0.4, bounce: 0.3)) { isAdded = true }
      Task {
        try? await Task.sleep(for: .seconds(1.6))
        close()
      }
    } catch {
      problem = error.localizedDescription
    }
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
        guard let url, let data = try? Data(contentsOf: url) else { return continuation.resume(returning: nil) }
        continuation.resume(returning: (data, url.lastPathComponent))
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
