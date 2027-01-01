import AppKit
import SwiftUI

/// A folder on the paired server that's shown, which this Mac can't browse: it's typed, and the server checks it against the
/// folders it lets other devices name (Docs/REMOTE.md, "Folders"). Its download folder is always one of them.
struct ServerFolders: Equatable {
  /// The server's name.
  let name: String
  /// Its download folder, offered first.
  let suggestion: String
}

extension EnvironmentValues {
  /// Set while the screens show a paired server's categories, so that choosing a folder asks for one there.
  @Entry var serverFolders: ServerFolders? = nil
}

extension TorrentStore {
  /// The shown server's folders, or nil for this Mac's.
  var serverFolders: ServerFolders? {
    guard let mirror = servers?.mirror else { return nil }
    return ServerFolders(name: mirror.link.name, suggestion: mirror.settings.downloadFolderPath)
  }
}

@MainActor
enum ServerFolderPrompt {
  /// Asks for the path of a folder on the server, in a dialog. Nil when the person cancels or types something that isn't one.
  static func ask(_ folders: ServerFolders, message: String, start: String? = nil) -> String? {
    let alert = NSAlert()
    alert.messageText = String(localized: "A Folder on “\(folders.name)”")
    alert.informativeText = message + "\n\n" + String(localized: "Type its path on the server. The server only takes folders that it lets other devices name, such as its download folder.")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
    field.stringValue = start ?? folders.suggestion
    field.placeholderString = "/"
    field.setAccessibilityLabel(String(localized: "Folder on the Server"))
    alert.accessoryView = field
    alert.addButton(withTitle: String(localized: "Choose"))
    alert.addButton(withTitle: String(localized: "Cancel"))
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let path = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    // Only a whole path names a folder there. The server says itself if it's not one it allows.
    guard path.hasPrefix("/"), path.utf8.count <= 4_096 else { return nil }
    return path
  }
}

extension View {
  /// The server's places on the screens about its categories while it's shown: its download folder and connections, and
  /// folders typed for it instead of chosen on this Mac.
  func serverCategoryPlaces() -> some View { modifier(ServerCategoryPlaces()) }
}

private struct ServerCategoryPlaces: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    if let mirror = store.servers?.mirror {
      content
        .environment(mirror.settings)
        .environment(mirror.cloud)
        .environment(mirror.feeds)
        .environment(\.serverFolders, store.serverFolders)
    } else {
      content
    }
  }
}
