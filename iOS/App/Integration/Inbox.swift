import Foundation

/// What the Share sheet left for the app: torrent files, links, films and songs, in the shared folder.
@MainActor
enum Inbox {
  static func empty(into store: TorrentStore, _ navigator: Navigator) {
    let parcels = SharedInbox.take()
    // Each where it was meant to go: what Swirl shows, this device, or a paired server (ServerWidgets.swift).
    let media = store.receive(parcels)
    if !media.isEmpty { store.share(media, moving: true) }
    if !parcels.isEmpty { navigator.open(store.sidebarSelection == .media ? .media : .transfers) }
  }
}
