import SwiftUI

/// A folder on the paired server that's shown, which this device can't browse: it's typed, and the server checks it against
/// the folders it lets other devices name (Docs/REMOTE.md, "Folders"). Its download folder is always one of them.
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
  /// The shown server's folders, or nil for this device's.
  var serverFolders: ServerFolders? {
    guard let mirror = servers?.mirror else { return nil }
    return ServerFolders(name: mirror.link.name, suggestion: mirror.settings.downloadFolderPath)
  }
}

extension View {
  /// Asks for the path of a folder on the server, in place of the Files app's picker.
  func serverFolderPrompt(isPresented: Binding<Bool>, folders: ServerFolders?, start: String?, choose: @escaping (String) -> Void) -> some View {
    modifier(ServerFolderPrompt(isPresented: isPresented, folders: folders, start: start, choose: choose))
  }

  /// The server's places on the screens about its categories while it's shown: its download folder and connections, and
  /// folders typed for it instead of picked in the Files app.
  func serverCategoryPlaces() -> some View { modifier(ServerCategoryPlaces()) }
}

private struct ServerFolderPrompt: ViewModifier {
  @Binding var isPresented: Bool
  let folders: ServerFolders?
  let start: String?
  let choose: (String) -> Void
  @State private var path = ""

  func body(content: Content) -> some View {
    content
      .alert(folders.map { String(localized: "A Folder on “\($0.name)”") } ?? "", isPresented: $isPresented) {
        TextField("Folder on the Server", text: $path, prompt: Text(verbatim: "/"))
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        Button("Choose") {
          let typed = path.trimmingCharacters(in: .whitespacesAndNewlines)
          // Only a whole path names a folder there. The server says itself if it's not one it allows.
          if typed.hasPrefix("/"), typed.utf8.count <= 4_096 { choose(typed) }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Type its path on the server. The server only takes folders that it lets other devices name, such as its download folder.")
      }
      .onChange(of: isPresented) { _, isShown in
        if isShown { path = start ?? folders?.suggestion ?? "" }
      }
  }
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
