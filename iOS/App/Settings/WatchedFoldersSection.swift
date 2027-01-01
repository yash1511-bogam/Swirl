import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Watched folders on the Downloads page. iOS doesn't let apps watch folders in the background, so Swirl looks into them
/// when it opens, while it's open, and when iOS lets it refresh in the background, and the page says so.
struct WatchedFoldersSection: View {
  @Environment(AppModel.self) private var app
  @State private var isPicking = false

  var body: some View {
    let watched = app.watched
    Section {
      ForEach(watched.folders) { folder in
        NavigationLink {
          WatchedFolderPage(folder: folder)
        } label: {
          VStack(alignment: .leading, spacing: 2) {
            Text(folder.name)
            Text(watched.summary(of: folder)).font(.footnote)
              .foregroundStyle(watched.statuses[folder.id]?.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
          }
          .accessibilityElement(children: .combine)
        }
      }
      Button("Add Folder…", systemImage: "folder.badge.plus") { isPicking = true }
        .disabled(!watched.canAddMore)
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
          guard case .success(let url) = result else { return }
          watched.add(picked: url)
        }
      if watched.folders.contains(where: \.isEnabled) {
        Button("Look Now", systemImage: "arrow.clockwise") { watched.lookAtAll() }
      }
    } header: {
      Text("Watched Folders")
    } footer: {
      Text(
        "iPhone and iPad don’t let apps watch folders in the background. Swirl looks into these folders when you open it, every half minute while it’s open, and now and then when iOS lets it refresh in the background. Text files count when they have magnet links, one per line."
      )
    }
  }
}

/// Everything about one watched folder. Changes apply at once.
private struct WatchedFolderPage: View {
  @Environment(AppModel.self) private var app
  @Environment(\.dismiss) private var dismiss
  @State private var folder: WatchedFolder
  @State private var picksFolder = false
  @State private var picksTarget = false

  init(folder: WatchedFolder) { _folder = State(initialValue: folder) }

  var body: some View {
    let watched = app.watched
    Form {
      Section {
        Button {
          picksFolder = true
        } label: {
          LabeledContent("Folder", value: folder.name)
        }
        .accessibilityHint(Text("Chooses another folder"))
        .fileImporter(isPresented: $picksFolder, allowedContentTypes: [.folder]) { result in
          guard case .success(let url) = result else { return }
          watched.choose(folder.id, picked: url)
          if let chosen = watched.folder(folder.id) { folder = chosen }
        }
        if let problem = watched.statuses[folder.id]?.problem {
          Text(problem).font(.footnote).foregroundStyle(.orange)
        }
        Toggle("Watch this folder", isOn: $folder.isEnabled)
        Toggle("Include subfolders", isOn: $folder.includesSubfolders)
      }
      Section {
        Picker("Category", selection: $folder.category) {
          Text("Chosen by the rules").tag(String?.none)
          // The folder is this device's, so its categories are too, also on a page that shows a server's settings.
          ForEach(app.settings.categories.categories) { category in Text(category.name).tag(String?.some(category.id)) }
        }
        Toggle("Add paused", isOn: $folder.addsPaused)
      } footer: {
        Text("The categories’ rules can also choose by the watched folder something came from.")
      }
      Section {
        Picker("Afterwards", selection: $folder.afterwards) {
          Text("Leave the file").tag(WatchedFileAction.leave)
          Text("Delete the file").tag(WatchedFileAction.delete)
          Text("Move the file to a folder").tag(WatchedFileAction.move)
        }
        if folder.afterwards == .move {
          Picker("Move to", selection: Binding { folder.moveTo == nil } set: { isInside in if isInside { setTarget(nil) } else { picksTarget = true } }) {
            Text("“\(FolderWatch.addedFolderName)” in this folder").tag(true)
            Text(folder.moveTo?.name ?? String(localized: "Choose…")).tag(false)
          }
          .fileImporter(isPresented: $picksTarget, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            setTarget(url)
          }
        }
      } footer: {
        Text(afterwardsNote)
      }
      if let status = watched.statuses[folder.id], !status.recent.isEmpty || !status.setAside.isEmpty || !status.failures.isEmpty {
        Section("Recently") {
          ForEach(status.recent, id: \.self) { name in Label(name, systemImage: "checkmark.circle") }
          ForEach(status.setAside, id: \.self) { aside in
            Label {
              VStack(alignment: .leading, spacing: 2) {
                Text(aside.name)
                Text(aside.reason).font(.footnote).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            .accessibilityElement(children: .combine)
          }
          ForEach(status.failures, id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
        }
      }
      Section {
        Button("Stop Watching", role: .destructive) {
          watched.remove(folder.id)
          dismiss()
        }
      }
    }
    .navigationTitle(folder.name)
    .navigationBarTitleDisplayMode(.inline)
    .onChange(of: folder) { _, new in
      if let stored = watched.folder(new.id), stored != new { watched.save(new) }
    }
  }

  private var afterwardsNote: LocalizedStringKey {
    switch folder.afterwards {
    case .leave: "Swirl remembers the file and doesn’t add it again, also after a restart."
    case .delete: "Once it’s added, the file is deleted. Where the place has Recently Deleted, it goes there."
    case .move: "Once it’s added, the file moves there. A file of the same name is never replaced."
    }
  }

  private func setTarget(_ url: URL?) {
    app.watched.setMoveTarget(folder.id, picked: url)
    if let changed = app.watched.folder(folder.id) { folder.moveTo = changed.moveTo }
  }
}
