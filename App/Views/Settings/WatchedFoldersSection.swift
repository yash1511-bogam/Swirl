import SwiftUI
import TorrentEngine

/// Watched folders on the Downloads page: Swirl adds the torrent files and magnet links that appear in them, each folder
/// with its category and what happens to the files afterwards.
struct WatchedFoldersSection: View {
  @Environment(WatchedFolderStore.self) private var watched
  @Environment(TorrentStore.self) private var store
  @State private var editing: WatchedFolder?

  var body: some View {
    // A shown server's watched folders take this section's place (ServerWatchedFoldersPage.swift).
    CardSection {
      ForEach(watched.folders) { folder in
        WatchedFolderRow(folder: folder) { editing = folder }
      }
      HStack {
        Button("Add Folder…", systemImage: "plus") { add() }
          .disabled(!watched.canAddMore)
        Spacer()
        Button("Look Now") { watched.lookAtAll() }
          .disabled(!watched.folders.contains(where: \.isEnabled))
      }
      // On one row: a modifier of the whole section would run for each of its rows.
      .appSheet(item: $editing) { folder in WatchedFolderEditor(folder: folder) }
    } header: {
      Text("Watched Folders")
    } footer: {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "Swirl adds the torrent files and magnet links that appear in these folders while it runs, at once and also on network drives. Text files count when they have magnet links, one per line."
        )
        Text("Files that can’t be added go to “\(FolderWatch.notAddedFolderName)” in their folder, with a note that says why.")
      }
      .foregroundStyle(.secondary)
    }
  }

  private func add() {
    guard let url = FolderAccess.choose(startingAt: FolderAccess.defaultDownloadsFolder, message: String(localized: "Choose a folder for Swirl to watch.")) else {
      return
    }
    if let folder = watched.add(picked: url) { editing = folder }
  }
}

private struct WatchedFolderRow: View {
  @Environment(WatchedFolderStore.self) private var watched
  let folder: WatchedFolder
  let edit: () -> Void

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(folder.name).lineLimit(1).truncationMode(.middle)
        if watched.statuses[folder.id]?.problem != nil {
          Text(watched.summary(of: folder)).font(.caption).foregroundStyle(.orange)
        } else {
          Text(watched.summary(of: folder)).font(.caption).foregroundStyle(.secondary)
        }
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
          watched.save(changed)
        }
      )
      .labelsHidden()
      Button("Edit…", action: edit)
    }
    .help(folder.path ?? folder.name)
  }
}

/// Everything about one watched folder, in a sheet.
private struct WatchedFolderEditor: View {
  @Environment(WatchedFolderStore.self) private var watched
  // This Mac's categories, which what a folder brings is put into: not those of a server whose settings are shown.
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var folder: WatchedFolder

  init(folder: WatchedFolder) { _folder = State(initialValue: folder) }

  var body: some View {
    VStack(spacing: 0) {
      Form {
        Section {
          LabeledContent("Folder") {
            Button(action: chooseFolder) {
              Label(folder.name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
            }
          }
          .help(folder.path ?? folder.name)
          if let problem = watched.statuses[folder.id]?.problem {
            Text(problem).font(.callout).foregroundStyle(.orange)
          }
          Toggle("Watch this folder", isOn: $folder.isEnabled)
          Toggle("Include subfolders", isOn: $folder.includesSubfolders)
        }
        Section {
          Picker("Category", selection: $folder.category) {
            Text("Chosen by the rules").tag(String?.none)
            ForEach(store.categories.categories) { category in Text(category.name).tag(String?.some(category.id)) }
          }
          Toggle("Add paused", isOn: $folder.addsPaused)
        } footer: {
          Text("The categories’ rules can also choose by the watched folder something came from.").foregroundStyle(.secondary)
        }
        Section {
          Picker("Afterwards", selection: $folder.afterwards) {
            Text("Leave the file").tag(WatchedFileAction.leave)
            Text("Move the file to the Trash").tag(WatchedFileAction.delete)
            Text("Move the file to a folder").tag(WatchedFileAction.move)
          }
          if folder.afterwards == .move {
            LabeledContent("Move to") {
              Menu(folder.moveTo?.name ?? String(localized: "“\(FolderWatch.addedFolderName)” in this folder")) {
                Button("“\(FolderWatch.addedFolderName)” in this folder") { setTarget(nil) }
                Button("Choose…", action: chooseTarget)
              }
              .fixedSize()
            }
          }
        } footer: {
          Text(afterwardsNote).foregroundStyle(.secondary)
        }
        if let status = watched.statuses[folder.id], !status.recent.isEmpty || !status.setAside.isEmpty || !status.failures.isEmpty {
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
      }
      .formStyle(.grouped)
      HStack {
        Button("Stop Watching", role: .destructive) {
          watched.remove(folder.id)
          dismiss()
        }
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Done") {
          watched.save(folder)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
      }
      .padding()
    }
    .frame(minWidth: 460, minHeight: 480)
  }

  private var afterwardsNote: LocalizedStringKey {
    switch folder.afterwards {
    case .leave: "Swirl remembers the file and doesn’t add it again, also after a restart."
    case .delete: "Once it’s added, the file goes to the Trash. On servers without a Trash, it’s deleted."
    case .move: "Once it’s added, the file moves there. A file of the same name is never replaced."
    }
  }

  private func chooseFolder() {
    let start = folder.path.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FolderAccess.defaultDownloadsFolder
    guard let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose a folder for Swirl to watch.")) else { return }
    watched.choose(folder.id, picked: url)
    if let chosen = watched.folder(folder.id) {
      folder.path = chosen.path
      folder.name = chosen.name
      folder.bookmark = chosen.bookmark
    }
  }

  private func chooseTarget() {
    let start = folder.moveTo?.path.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FolderAccess.defaultDownloadsFolder
    guard let url = FolderAccess.choose(startingAt: start, message: String(localized: "Choose where added files go.")) else { return }
    setTarget(url)
  }

  private func setTarget(_ url: URL?) {
    watched.setMoveTarget(folder.id, picked: url)
    folder.moveTo = watched.folder(folder.id)?.moveTo
  }
}
