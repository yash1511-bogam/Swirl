import CloudStorage
import SwiftUI

/// Chooses where downloads go: a folder on this Mac, or one in a connected cloud service.
struct LocationMenu<Label: View>: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(AppSettings.self) private var settings
  @Binding var location: SaveLocation
  @ViewBuilder var label: Label
  @State private var choosing: CloudAccount?
  /// Set while the place is a paired server's (ServerFolders.swift).
  @Environment(\.serverFolders) private var serverFolders

  var body: some View {
    Menu {
      if let serverFolders {
        // The server's own folders, which this Mac can't browse.
        Section("On “\(serverFolders.name)”") {
          Button(URL(filePath: serverFolders.suggestion).lastPathComponent, systemImage: "folder") {
            location = .folder(URL(filePath: serverFolders.suggestion, directoryHint: .isDirectory))
          }
          Button("Type a Folder…", systemImage: "folder.badge.questionmark") {
            let start = if case .folder(let url) = location { url.path } else { serverFolders.suggestion }
            if let path = ServerFolderPrompt.ask(serverFolders, message: String(localized: "Where its files go."), start: start) {
              location = .folder(URL(filePath: path, directoryHint: .isDirectory))
            }
          }
        }
      } else {
        Section("On This Mac") {
          Button(FileManager.default.displayName(atPath: settings.downloadFolder.path), systemImage: "folder") { location = .folder(settings.downloadFolder) }
          Button("Choose Folder…", systemImage: "folder.badge.questionmark") {
            let start = if case .folder(let url) = location { url } else { settings.downloadFolder }
            if let url = FolderAccess.choose(startingAt: start) { location = .folder(url) }
          }
        }
      }
      if cloud.canChooseFolders, !cloud.places.isEmpty {
        Section("In the Cloud") {
          ForEach(cloud.places) { account in
            Button { choosing = account } label: { SwiftUI.Label { Text("\(account.name)…") } icon: { account.provider.logo } }
          }
        }
      }
    } label: {
      label
    }
    .appSheet(item: $choosing) { account in
      CloudFolderPicker(account: account, start: location.cloud?.account == account.id ? location.cloud?.path ?? "" : "") {
        location = .cloud(CloudLocation(account: account.id, path: $0))
      }
    }
  }
}

/// Shows a place to save to by its icon and name.
struct LocationLabel: View {
  @Environment(CloudStore.self) private var cloud
  let location: SaveLocation

  var body: some View {
    switch location {
    case .folder(let url): Label(FileManager.default.displayName(atPath: url.path), systemImage: "folder")
    case .cloud(let place):
      Label { Text(cloud.title(of: place)) } icon: { cloud.account(place.account)?.provider.logo ?? Image(systemName: "exclamationmark.icloud") }
    }
  }
}

/// The place downloads go to, in a form.
struct DestinationPicker: View {
  @Environment(CloudStore.self) private var cloud
  var title: LocalizedStringKey = "Save To"
  @Binding var location: SaveLocation

  var body: some View {
    LabeledContent(title) {
      LocationMenu(location: $location) {
        LocationLabel(location: location).lineLimit(1).truncationMode(.middle)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: 260, alignment: .trailing)
    }
    .help(help)
    if let place = location.cloud {
      if cloud.account(place.account) == nil {
        ProblemLabel(text: String(localized: "This cloud connection was removed. Choose another place."))
      } else {
        Text("Files go straight there without being saved on this Mac. Once they’ve arrived, torrents are shared from there only with seeding from the cloud.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
    } else if let note = cloud.folderNote {
      Text(note).font(.callout).foregroundStyle(.secondary)
    }
  }

  private var help: String {
    switch location {
    case .folder(let url): url.path
    case .cloud(let place): cloud.title(of: place)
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
  @State private var folder = CloudFolder()
  @State private var isNaming = false
  @State private var name = ""
  @State private var problem: String?

  var body: some View {
    let folders = folder.items.filter(\.isFolder)
    // Its own title and buttons: a sheet's toolbar is tinted by the desktop picture, unlike the windows around it.
    VStack(spacing: 0) {
      Text("Choose a Folder")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
      Divider()
      HStack {
        CloudPathBar(root: account.name, path: folder.path, open: show).frame(maxWidth: .infinity, alignment: .leading)
        if folder.isLoading { ProgressView().controlSize(.small) }
        Button("New Folder…", systemImage: "folder.badge.plus") {
          name = ""
          isNaming = true
        }
      }
      .padding(14)
      Divider()
      Group {
        if let text = problem ?? folder.problem {
          ContentUnavailableView {
            Label("Something Went Wrong", systemImage: "exclamationmark.icloud")
          } description: {
            Text(text)
          } actions: {
            Button("Try Again") { show(folder.path) }
          }
        } else if folders.isEmpty, !folder.isLoading {
          ContentUnavailableView("No Folders Here", systemImage: "folder", description: Text("Save here, or make a new folder."))
        } else {
          List(folders) { item in
            Button { show(item.path) } label: {
              HStack {
                Label(item.name, systemImage: "folder").lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
              }
              .contentShape(.rect)
            }
            .buttonStyle(.plain)
          }
          .scrollContentBackground(.hidden)
        }
      }
      // A message is only as tall as its text. Without this, everything would move to the middle of the sheet.
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button(action) {
          choose(folder.path)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(folder.problem != nil)
      }
      .padding(14)
    }
    .frame(width: 480, height: 420)
    .onAppear { show(start) }
    .alert("New Folder", isPresented: $isNaming) {
      TextField("Name", text: $name)
      Button("Create", action: create)
      Button("Cancel", role: .cancel) {}
    }
  }

  private func show(_ path: String) {
    problem = nil
    folder.show(path, on: drive ?? cloud.drive(account.id))
  }

  private func create() {
    let name = name.trimmingCharacters(in: .whitespaces)
    let path = CloudPath.join(folder.path, name)
    Task {
      do {
        guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
        guard let drive = self.drive ?? cloud.drive(account.id) else { throw CloudError.connectionRemoved }
        try await drive.createFolder(path)
        show(path)
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
