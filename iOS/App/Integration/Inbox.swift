import Foundation

/// What the Share sheet left for the app: torrent files and links, in the shared folder.
@MainActor
enum Inbox {
  static func empty(into store: TorrentStore, _ navigator: Navigator) {
    let items = SharedInbox.take()
    for item in items {
      switch item {
      case .torrent(let data, let name):
        do { try store.enqueue(data: data, sourceName: name) } catch {
          store.presentedError = PresentedError(title: String(localized: "Couldn’t Open “\(name)”"), message: error.localizedDescription)
        }
      case .link(let link): store.paste(link)
      }
    }
    if !items.isEmpty { navigator.open(store.sidebarSelection == .media ? .media : .transfers) }
  }
}
