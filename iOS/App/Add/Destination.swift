import CloudStorage
import SwiftUI
import UniformTypeIdentifiers

/// Where a download goes: Swirl's folder, another one, or a folder in the cloud.
struct DestinationRow: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(AppSettings.self) private var settings
  var title: LocalizedStringKey = "Save To"
  @Binding var location: SaveLocation
  /// Offers Swirl's own folder instead of the usual one, for choosing which one that is.
  var isForSettings = false
  @State private var isPicking = false
  @State private var browsing: CloudAccount?
  /// Set while the place is a paired server's, whose folders are typed rather than picked (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders

  private var home: URL { isForSettings ? FolderAccess.defaultDownloadsFolder : settings.downloadFolder }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Menu {
        if let serverFolders {
          // The server's own folders, which this device can't browse.
          Section(String(localized: "On “\(serverFolders.name)”")) {
            Button(URL(filePath: serverFolders.suggestion).lastPathComponent, systemImage: "folder") {
              location = .folder(URL(filePath: serverFolders.suggestion, directoryHint: .isDirectory))
            }
            Button("Type a Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
          }
        } else {
          Section(String(localized: "On this \(UIDevice.current.model)")) {
            Button(FilesApp.name(of: home), systemImage: "folder") { location = .folder(home) }
            Button("Choose Folder…", systemImage: "folder.badge.questionmark") { isPicking = true }
          }
        }
        if cloud.canChooseFolders, !cloud.places.isEmpty {
          Section("In the Cloud") {
            ForEach(cloud.places) { account in
              Button { browsing = account } label: { Label { Text("\(account.name)…") } icon: { account.provider.logo } }
            }
          }
        }
      } label: {
        HStack {
          Text(title).foregroundStyle(Color.primary)
          Spacer(minLength: 12)
          LocationLabel(location: location).lineLimit(1).truncationMode(.middle)
          Image(systemName: "chevron.up.chevron.down").imageScale(.small)
        }
        .contentShape(.rect)
      }
      if let place = location.cloud {
        if cloud.account(place.account) == nil {
          NoticeLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
        } else {
          Text("Files go straight there without being saved on this device. Once they’ve arrived, torrents are shared from there only with seeding from the cloud.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
      } else if let note = cloud.folderNote {
        Text(note).font(.footnote).foregroundStyle(.secondary)
      }
    }
    .fileImporter(isPresented: Binding(get: { isPicking && serverFolders == nil }, set: { isPicking = $0 }), allowedContentTypes: [.folder]) { result in
      guard case .success(let url) = result else { return }
      FolderAccess.remember(url)
      location = .folder(url)
    }
    .serverFolderPrompt(isPresented: Binding(get: { isPicking && serverFolders != nil }, set: { isPicking = $0 }), folders: serverFolders, start: location.folder?.path) {
      location = .folder(URL(filePath: $0, directoryHint: .isDirectory))
    }
    .sheet(item: $browsing) { account in
      CloudFolderPicker(account: account, start: location.cloud?.account == account.id ? location.cloud?.path ?? "" : "") {
        location = .cloud(CloudLocation(account: account.id, path: $0))
      }
    }
  }
}

/// A place to save to by its icon and name.
struct LocationLabel: View {
  @Environment(CloudStore.self) private var cloud
  let location: SaveLocation

  var body: some View {
    switch location {
    case .folder(let url): Label(FilesApp.name(of: url), systemImage: "folder").labelStyle(TightLabelStyle())
    case .cloud(let place):
      HStack(spacing: 8) {
        if let provider = cloud.account(place.account)?.provider { CloudIcon(provider: provider, size: 20) } else { Image(systemName: "exclamationmark.icloud") }
        Text(cloud.title(of: place))
      }
    }
  }
}

/// Picks a folder in a cloud service, or makes a new one.
struct CloudFolderPicker: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let account: CloudAccount
  let start: String
  /// What the button says, such as "Move Here".
  var action: LocalizedStringKey = "Save Here"
  /// The connection to browse where it isn't one of the cloud that's shown, such as a paired server's that isn't shown.
  var drive: (any CloudDrive)? = nil
  let choose: (String) -> Void
  @State private var path: [String] = []

  var body: some View {
    NavigationStack(path: $path) {
      page("").navigationDestination(for: String.self) { page($0) }
    }
    .whenOpened {
      // Every folder on the way, so that going back leads to each of them.
      let parts = start.split(separator: "/").map(String.init)
      path = parts.indices.map { parts[...$0].joined(separator: "/") }
    }
  }

  private func page(_ folder: String) -> some View {
    CloudFolderPage(account: account, path: folder, drive: drive) { path.append($0) }
      .navigationTitle(folder.isEmpty ? account.name : CloudPath.name(folder))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(action) {
            choose(folder)
            dismiss()
          }
        }
      }
      .barsOnTop()
  }
}

private struct CloudFolderPage: View {
  @Environment(CloudStore.self) private var cloud
  let account: CloudAccount
  let path: String
  var drive: (any CloudDrive)?
  let open: (String) -> Void
  @State private var folder = CloudFolder()
  @State private var isNaming = false
  @State private var name = ""
  @State private var problem: String?

  var body: some View {
    let folders = folder.items.filter(\.isFolder)
    Group {
      if let text = problem ?? folder.problem {
        ContentUnavailableView {
          Label("Something Went Wrong", systemImage: "exclamationmark.icloud")
        } description: {
          Text(text)
        } actions: {
          Button("Try Again", action: load)
        }
      } else if folders.isEmpty, !folder.isLoading {
        ContentUnavailableView("No Folders Here", systemImage: "folder", description: Text("Save here, or make a new folder."))
      } else if folders.isEmpty {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(folders) { item in
          Button { open(item.path) } label: {
            HStack {
              Label { Text(item.name).foregroundStyle(Color.primary) } icon: { Image(systemName: "folder.fill").foregroundStyle(.tint) }
              Spacer()
              Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
          }
        }
        .canvasForm()
      }
    }
    .toolbar {
      ToolbarItem(placement: .bottomBar) {
        Button("New Folder…", systemImage: "folder.badge.plus") {
          name = ""
          isNaming = true
        }
      }
    }
    .onAppear(perform: load)
    .alert("New Folder", isPresented: $isNaming) {
      TextField("Name", text: $name)
      Button("Create", action: create)
      Button("Cancel", role: .cancel) {}
    }
  }

  private func load() {
    problem = nil
    folder.show(path, on: drive ?? cloud.drive(account.id))
  }

  private func create() {
    let name = name.trimmingCharacters(in: .whitespaces)
    Task {
      do {
        guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
        guard let drive = self.drive ?? cloud.drive(account.id) else { throw CloudError.connectionRemoved }
        try await drive.createFolder(CloudPath.join(path, name))
        load()
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
