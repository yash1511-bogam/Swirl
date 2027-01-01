import RemoteKit
import SwiftUI

extension TorrentStore {
  /// Whether the transfers that are shown may be changed from here: this Mac's always, a server's with the right to control.
  var canControlShown: Bool { remote?.allows("torrent.pause") ?? true }

  /// Whether their data may be deleted from here, which on a server needs the right to manage.
  var canDeleteShownData: Bool { remote?.allows("torrent.remove", ["deleteData": true]) ?? true }

  /// Whether a web seed may be added from here: it names an address for the server to visit, so that needs the right to manage.
  var canAddWebSeedShown: Bool { remote?.allows("torrent.addWebSeed") ?? true }
}

extension View {
  /// The stores the screens show: this Mac's own, or the copies of the paired server that's shown instead (ServerMirror.swift).
  func serverShown(feeds: FeedStore, media: MediaStore, cloud: CloudStore, uploads: CloudUploads, sync: CloudSync? = nil) -> some View {
    modifier(ShownStores(feeds: feeds, media: media, cloud: cloud, uploads: uploads, sync: sync))
  }

  /// A settings pane about the server that's shown, while one is: its settings, with this Mac's own in place on the same pages.
  func serverSettings() -> some View { modifier(ServerSettingsScope()) }

  /// The categories pane while a server is shown: its categories, places and connections, and what this Mac may do with them.
  func serverCategoriesNote() -> some View { modifier(ServerCategoriesNote()) }
}

private struct ServerCategoriesNote: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    content
      .serverCategoryPlaces()
      .safeAreaInset(edge: .top, spacing: 0) {
        if let remote = store.remote, let lists = store.servers?.mirror?.lists {
          ServerOnlyNote(text: Self.note(remote.name, lists))
            .padding(.horizontal, 10)
        }
      }
  }

  /// Whose categories these are, and why they can't be changed from here, if they can't.
  @MainActor static func note(_ name: String, _ lists: ServerMirrorLists) -> String {
    if lists.canChangeCategories { return String(localized: "Categories of “\(name)”. Folders are on the server, and it only takes those it lets other devices name.") }
    if !lists.link.allows("category.save") {
      return String(localized: "Categories of “\(name)”. This Mac may only look at them: changing them needs the right to manage on the server.")
    }
    return String(localized: "Categories of “\(name)”. Its version of Swirl can’t change them from another device: update Swirl on the server.")
  }
}

private struct ShownStores: ViewModifier {
  @Environment(TorrentStore.self) private var store
  /// This Mac's web downloads, where a window has them.
  @Environment(WebDownloadStore.self) private var web: WebDownloadStore?
  let feeds: FeedStore
  let media: MediaStore
  let cloud: CloudStore
  let uploads: CloudUploads
  /// This Mac's folders kept in step, in windows that show them.
  let sync: CloudSync?

  func body(content: Content) -> some View {
    let mirror = store.servers?.mirror
    content
      .environment(mirror?.feeds ?? feeds)
      .environment(mirror?.media ?? media)
      .environment(mirror?.cloud ?? cloud)
      .environment(mirror?.uploads ?? uploads)
      .modifier(ShownSync(sync: mirror?.sync ?? sync))
      .modifier(ShownWeb(web: mirror?.web ?? web))
  }
}

/// Web downloads, the server's while one is shown, where a window has them.
private struct ShownWeb: ViewModifier {
  let web: WebDownloadStore?

  func body(content: Content) -> some View {
    if let web { content.environment(web) } else { content }
  }
}

/// Folders kept in step, where a window has them.
private struct ShownSync: ViewModifier {
  let sync: CloudSync?

  func body(content: Content) -> some View {
    if let sync { content.environment(sync) } else { content }
  }
}

private struct ServerSettingsScope: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    if let mirror = store.servers?.mirror {
      content
        .environment(mirror.settings)
        .environment(mirror.cloud)
        .environment(mirror.feeds)
        // Folders there are typed, since this Mac can't browse the server (ServerFolders.swift).
        .environment(\.serverFolders, store.serverFolders)
        .safeAreaInset(edge: .top, spacing: 0) { ServerSettingsNote(mirror: mirror) }
    } else {
      content
    }
  }
}

/// Says whose settings a pane shows, and what stays this Mac's.
struct ServerSettingsNote: View {
  let mirror: ServerMirror

  var body: some View {
    let name = mirror.link.name
    VStack(alignment: .leading, spacing: 4) {
      Label("Settings of “\(name)”", systemImage: "server.rack")
        .font(.headline)
      Text("How this Mac looks and tells, keeps itself awake and works in the background stay this Mac’s.")
        .foregroundStyle(.secondary)
      if !mirror.canChangeSettings {
        Text("This Mac may only look at them. Changing them needs the right to manage on the server.")
          .foregroundStyle(.secondary)
      } else if !mirror.link.isConnected {
        Text("“\(name)” can’t be reached now, so changes can’t be saved.")
          .foregroundStyle(.orange)
      }
    }
    .font(.callout)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    .padding(.horizontal, 20)
    .padding(.top, 12)
    .accessibilityElement(children: .combine)
  }
}

/// Something that only works on this Mac while a paired server is shown, said where it would be.
struct ServerOnlyNote: View {
  let text: String

  var body: some View {
    Label(text, systemImage: "info.circle")
      .font(.callout)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(10)
      .accessibilityElement(children: .combine)
  }
}
