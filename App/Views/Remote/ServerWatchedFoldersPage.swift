import SwiftUI
import TorrentEngine

/// The shown server's watched folders on the Downloads page: folders on the server, which it looks into by itself and
/// adds what appears there to its own transfers. They're its settings (`watchedFolders`), which the copy sends with
/// `settings.set`, and the server only takes folders it lets other devices name. What each one did comes as the
/// `watchedFolders` state.
struct ServerWatchedFoldersSection: View {
  let mirror: ServerMirror
  @State private var typed = ""
  @State private var editing: WatchedFolder?

  private var pages: ServerMirrorPages { mirror.pages }

  var body: some View {
    let folders = mirror.settings.watchedFolders.folders
    let canChange = pages.canChangeSettings
    PageSection {
      ServerOnlyNote(text: String(localized: "Folders on “\(pages.name)”. It looks into them by itself, and what they bring is added there."))
      ForEach(folders) { folder in
        HStack(spacing: 10) {
          Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(folder.name).lineLimit(1).truncationMode(.middle)
            Text(pages.summary(of: folder))
              .font(.caption)
              .foregroundStyle(pages.watched.folders[folder.id]?.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
          }
          .accessibilityElement(children: .combine)
          Spacer()
          Toggle(
            "Watch “\(folder.name)”",
            isOn: Binding {
              folder.isEnabled
            } set: { isOn in
              var changed = folder
              changed.isEnabled = isOn
              pages.saveWatchedFolder(changed)
            }
          )
          .labelsHidden()
          .disabled(!canChange)
          Button("Edit…") { editing = folder }
        }
        .help(folder.path ?? folder.name)
      }
      ServerFolderField(title: "New folder", path: $typed, known: pages.knownFolders)
        .disabled(!canChange)
      HStack {
        Button("Add Folder", systemImage: "plus") {
          if pages.addWatchedFolder(path: typed) != nil { typed = "" }
        }
        .disabled(!canChange || ServerMirrorPages.serverPath(typed) == nil || folders.count >= WatchedFolderSettings.maximumFolders)
        Spacer()
      }
      // On one row: a modifier of the whole section would run for each of its rows.
      .sheet(item: $editing) { folder in ServerWatchedFolderEditor(mirror: mirror, folder: folder) }
      if !canChange { Text(ServerPageWords.needsManage).foregroundStyle(.secondary) }
    } header: {
      Text("Watched Folders")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text("The server adds the torrent files and magnet links that appear in these folders, at once. Text files count when they have magnet links, one per line. It only takes folders that it lets other devices name.")
        let aside = pages.watched.notAddedFolder.isEmpty ? FolderWatch.notAddedFolderName : pages.watched.notAddedFolder
        Text("Files that can’t be added go to “\(aside)” in their folder, with a note that says why.")
      }
      .foregroundStyle(.secondary)
    }
  }
}

/// Everything about one of the server's watched folders. Changes go there with Done.
private struct ServerWatchedFolderEditor: View {
  let mirror: ServerMirror
  @Environment(\.dismiss) private var dismiss
  @State private var folder: WatchedFolder
  @State private var moveTo: String

  init(mirror: ServerMirror, folder: WatchedFolder) {
    self.mirror = mirror
    _folder = State(initialValue: folder)
    _moveTo = State(initialValue: folder.moveTo?.path ?? "")
  }

  private var pages: ServerMirrorPages { mirror.pages }

  var body: some View {
    let canChange = pages.canChangeSettings
    let status = pages.watched.folders[folder.id]
    let added = pages.watched.addedFolder.isEmpty ? FolderWatch.addedFolderName : pages.watched.addedFolder
    ServerSheet(title: folder.name) {
      Section {
        LabeledContent("Folder") { Text(verbatim: folder.path ?? folder.name).lineLimit(2).truncationMode(.middle).textSelection(.enabled) }
        if let problem = status?.problem { ProblemLabel(text: problem, isWarning: true) }
        Toggle("Watch this folder", isOn: $folder.isEnabled)
        Toggle("Include subfolders", isOn: $folder.includesSubfolders)
      }
      Section {
        Picker("Category", selection: $folder.category) {
          Text("Chosen by the rules").tag(String?.none)
          ForEach(mirror.categories.categories) { category in Text(category.name).tag(String?.some(category.id)) }
        }
        Toggle("Add paused", isOn: $folder.addsPaused)
      } footer: {
        Text("The categories’ rules can also choose by the watched folder something came from.").foregroundStyle(.secondary)
      }
      Section {
        Picker("Afterwards", selection: $folder.afterwards) {
          Text("Leave the file").tag(WatchedFileAction.leave)
          Text("Delete the file").tag(WatchedFileAction.delete)
          Text("Move the file to a folder").tag(WatchedFileAction.move)
        }
        if folder.afterwards == .move {
          ServerFolderField(title: "Move to", path: $moveTo, known: pages.knownFolders, prompt: String(localized: "“\(added)” in this folder"))
        }
      } footer: {
        Text(afterwardsNote(added)).foregroundStyle(.secondary)
      }
      if let status, !status.recent.isEmpty || !status.setAside.isEmpty || !status.failures.isEmpty {
        Section("Recently") {
          ForEach(status.recent, id: \.self) { name in Label(name, systemImage: "checkmark.circle") }
          ForEach(status.setAside, id: \.self) { aside in
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(aside.name)
                Text(aside.reason).font(.caption).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            .accessibilityElement(children: .combine)
          }
          ForEach(status.failures, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
        }
      }
      Section {
        Button("Stop Watching", role: .destructive) {
          pages.removeWatchedFolder(folder.id)
          dismiss()
        }
      }
      .disabled(!canChange)
    } actions: {
      Button("Done") {
        save()
        dismiss()
      }
      .keyboardShortcut(.defaultAction)
      .disabled(!canChange || (folder.afterwards == .move && !moveTo.trimmingCharacters(in: .whitespaces).isEmpty && ServerMirrorPages.serverPath(moveTo) == nil))
    }
  }

  private func afterwardsNote(_ added: String) -> String {
    switch folder.afterwards {
    case .leave: String(localized: "The server remembers the file and doesn’t add it again, also after a restart.")
    case .delete: String(localized: "Once it’s added, the file goes to the server’s Trash, or is deleted where it has none.")
    case .move: String(localized: "Once it’s added, the file moves there, or to “\(added)” in this folder. A file of the same name is never replaced.")
    }
  }

  private func save() {
    var changed = folder
    if changed.afterwards == .move, let path = ServerMirrorPages.serverPath(moveTo) {
      // A path on the server, which it checks like the folder itself.
      let name = path.split(separator: "/").last.map(String.init) ?? path
      changed.moveTo = WatchedPlace(name: name, path: path)
    } else if changed.afterwards == .move {
      changed.moveTo = nil
    }
    pages.saveWatchedFolder(changed)
  }
}
