import RemoteKit
import SwiftUI
import TorrentEngine

extension View {
  /// A settings page about the server that's shown, while one is: its settings, with this device's own in place on the same
  /// pages (ServerMirror.swift).
  func serverSettings() -> some View { modifier(ServerSettingsScope()) }

  /// The categories page while a server is shown: its categories, places and connections, and what this device may do with them.
  func serverCategoriesNote() -> some View { modifier(ServerCategoriesNote()) }
}

extension TorrentStore {
  /// This device's own numbers, also while a paired server's are shown, for the parts of pages that are about this device.
  var deviceStatistics: SessionStatistics { remote == nil ? statistics : localUpdate?.statistics ?? SessionStatistics() }

  /// Whether the transfers that are shown may be changed from here: this device's always, a server's with the right to control.
  var canControlShown: Bool { remote?.allows("torrent.pause") ?? true }

  /// Whether their data may be deleted from here, which on a server needs the right to manage.
  var canDeleteShownData: Bool { remote?.allows("torrent.remove", ["deleteData": true]) ?? true }
}

private struct ServerSettingsScope: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    if let mirror = store.servers?.mirror {
      content
        .environment(mirror.settings)
        .environment(mirror.cloud)
        .environment(mirror.feeds)
        // Folders there are typed, since this device can't browse the server (ServerFolders.swift).
        .environment(\.serverFolders, store.serverFolders)
        .safeAreaInset(edge: .top, spacing: 0) { ServerSettingsNote(mirror: mirror) }
    } else {
      content
    }
  }
}

private struct ServerCategoriesNote: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    content
      .serverCategoryPlaces()
      .safeAreaInset(edge: .top, spacing: 0) {
        if let remote = store.remote, let lists = store.servers?.mirror?.lists {
          ServerOnlyNote(text: Self.note(remote.name, lists))
        }
      }
  }

  /// Whose categories these are, and why they can't be changed from here, if they can't.
  @MainActor static func note(_ name: String, _ lists: ServerMirrorLists) -> String {
    if lists.canChangeCategories { return String(localized: "Categories of “\(name)”. Folders are on the server, and it only takes those it lets other devices name.") }
    if !lists.link.allows("category.save") {
      return String(localized: "Categories of “\(name)”. This device may only look at them: changing them needs the right to manage on the server.")
    }
    return String(localized: "Categories of “\(name)”. Its version of Swirl can’t change them from another device: update Swirl on the server.")
  }
}

/// Says whose settings a page shows, and what stays this device's.
struct ServerSettingsNote: View {
  let mirror: ServerMirror

  var body: some View {
    let name = mirror.link.name
    VStack(alignment: .leading, spacing: 4) {
      Label("Settings of “\(name)”", systemImage: "server.rack")
        .font(.headline)
      Text("How this device looks and tells, keeps itself awake and works in the background stay this device’s.")
        .foregroundStyle(.secondary)
      if !mirror.canChangeSettings {
        Text("This device may only look at them. Changing them needs the right to manage on the server.")
          .foregroundStyle(.secondary)
      } else if !mirror.link.isConnected {
        Text("“\(name)” can’t be reached now, so changes can’t be saved.")
          .foregroundStyle(.orange)
      }
    }
    .font(.callout)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(12)
    .background(.regularMaterial, in: .rect(cornerRadius: 14))
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .accessibilityElement(children: .combine)
  }
}

/// Something that works differently while a paired server is shown, said where it would be.
struct ServerOnlyNote: View {
  let text: String

  var body: some View {
    Label(text, systemImage: "info.circle")
      .font(.callout)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .accessibilityElement(children: .combine)
  }
}
