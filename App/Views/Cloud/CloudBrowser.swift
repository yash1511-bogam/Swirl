import AVFoundation
import CloudStorage
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One cloud folder, as the browser and the folder picker show it.
@Observable
@MainActor
final class CloudFolder {
  private(set) var path = ""
  private(set) var items: [CloudItem] = []
  private(set) var isLoading = false
  /// In an encrypted connection, how many items the service has here that its passwords don't decrypt, which aren't shown.
  private(set) var hidden = 0
  var problem: String?
  @ObservationIgnored private var loading: Task<Void, Never>?
  /// Folders that were already seen show at once while they're looked at again.
  @ObservationIgnored private var seen: [String: [CloudItem]] = [:]

  func show(_ path: String, on drive: (any CloudDrive)?) {
    loading?.cancel()
    self.path = path
    items = seen[path] ?? []
    problem = nil
    hidden = 0
    guard let drive else {
      problem = CloudError.connectionRemoved.localizedDescription
      return
    }
    hidden = (drive as? CryptDrive)?.hiddenCount(in: path) ?? 0
    isLoading = true
    loading = Task {
      do {
        let found = try await drive.list(path).sorted {
          $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        guard !Task.isCancelled else { return }
        seen[path] = found
        items = found
        hidden = (drive as? CryptDrive)?.hiddenCount(in: path) ?? 0
      } catch {
        guard !Task.isCancelled else { return }
        problem = error.localizedDescription
      }
      isLoading = false
    }
  }

  func reload(on drive: (any CloudDrive)?) { show(path, on: drive) }
}

/// The way to a folder, each part of which leads back there.
struct CloudPathBar: View {
  let root: String
  let path: String
  let open: (String) -> Void

  var body: some View {
    let parts = path.split(separator: "/").map(String.init)
    ScrollView(.horizontal) {
      HStack(spacing: 4) {
        Button(root) { open("") }.fontWeight(parts.isEmpty ? .semibold : .regular)
        ForEach(parts.indices, id: \.self) { index in
          Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).accessibilityHidden(true)
          Button(parts[index]) { open(parts[...index].joined(separator: "/")) }.fontWeight(index == parts.count - 1 ? .semibold : .regular)
        }
      }
      .buttonStyle(.plain)
      .lineLimit(1)
    }
    .scrollIndicators(.never)
    // A long path shows its end, and a short one starts on the left.
    .defaultScrollAnchor(.trailing)
    .defaultScrollAnchor(.leading, for: .alignment)
  }
}

/// The files in one connection.
struct CloudBrowser: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(CloudUploads.self) private var uploads
  @Environment(\.openWindow) private var openWindow
  let account: CloudAccount
  @State private var folder = CloudFolder()
  @State private var selection: Set<String> = []
  @State private var isNamingFolder = false
  @State private var folderName = ""
  @State private var deleting: [CloudItem] = []
  @State private var isDeleting = false
  @State private var problem: (title: String, message: String)?
  /// Renaming, moving, copying, links, searching inside folders and the free space: CloudManage.swift.
  @State private var manage = CloudManagement()

  private var drive: (any CloudDrive)? { cloud.drive(account.id) }
  private var shown: [CloudItem] {
    store.searchText.isEmpty ? folder.items : folder.items.filter { $0.name.localizedStandardContains(store.searchText) }
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      CloudSearchScope(manage: manage, isSearching: !store.searchText.isEmpty, canSearchInside: drive?.capabilities.contains(.search) == true)
      // A message is only as tall as its text. Without this, the header would move down to it in an empty folder.
      content.frame(maxWidth: .infinity, maxHeight: .infinity)
      if folder.hidden > 0, folder.problem == nil, !manage.searchesInside || store.searchText.isEmpty { UndecryptedNote(count: folder.hidden) }
      if !uploads.items(in: account.id).isEmpty || !uploads.done(in: account.id).isEmpty { UploadList(account: account.id) }
      UnfinishedUploadsBar(account: account)
    }
    .onAppear { open(cloud.shownFolder?.account == account.id ? cloud.shownFolder?.path ?? "" : "") }
    .onChange(of: cloud.shownFolder) { _, new in if let new, new.account == account.id { open(new.path) } }
    .onChange(of: uploads.finished + cloud.changes) { folder.reload(on: drive) }
    .onChange(of: "\(manage.searchesInside) \(folder.path) \(store.searchText)") {
      if manage.searchesInside { manage.search(store.searchText, in: folder.path, on: drive) } else { manage.stopSearching() }
    }
    .task(id: account.id) { manage.loadSpace(on: drive) }
    // A server says what its service can do a moment after its connection shows.
    .onChange(of: drive?.capabilities) { manage.loadSpace(on: drive) }
    .cloudManagement(manage, account: account, folder: folder.path) { folder.reload(on: drive) }
    .dropDestination(for: URL.self) { urls, _ in
      let files = urls.filter(\.isFileURL)
      uploads.add(files, to: CloudLocation(account: account.id, path: folder.path))
      return !files.isEmpty
    }
    .alert("New Folder", isPresented: $isNamingFolder) {
      TextField("Name", text: $folderName)
      Button("Create") { createFolder() }
      Button("Cancel", role: .cancel) {}
    }
    .confirmationDialog(
      deleting.count == 1 ? "Delete “\(deleting[0].name)”?" : "Delete \(deleting.count) Items?",
      isPresented: Binding(get: { !deleting.isEmpty && !isDeleting }, set: { if !$0, !isDeleting { deleting = [] } })
    ) {
      Button("Delete", role: .destructive) { delete() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(deleting.contains(where: \.isFolder)
        ? "Folders are deleted with everything in them. You can’t undo this."
        : "It’s deleted from \(account.name) right away. You can’t undo this.")
    }
    .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") {}
    } message: {
      Text(problem?.message ?? "")
    }
  }

  private var header: some View {
    HStack(spacing: 10) {
      Button("Back", systemImage: "chevron.left") { open(CloudPath.parent(folder.path)) }
        .disabled(folder.path.isEmpty)
        .foregroundStyle(folder.path.isEmpty ? .tertiary : .primary)
        .help("Go to the enclosing folder")
      CloudPathBar(root: account.name, path: folder.path, open: open)
        .frame(maxWidth: .infinity, alignment: .leading)
      if folder.isLoading || isDeleting || manage.isWorking { ProgressView().controlSize(.small) }
      CloudSpaceLabel(manage: manage)
      Button("Keep in Step…", systemImage: "arrow.triangle.2.circlepath") { manage.sheet = .sync }.help("Keep a folder on this Mac in step with this one")
      Button("New Folder", systemImage: "folder.badge.plus") {
        folderName = ""
        isNamingFolder = true
      }
      .help("New Folder")
      Button("Upload Files…", systemImage: "square.and.arrow.up", action: chooseFiles).help("Upload files from this Mac")
      Button("Delete", systemImage: "trash") { deleting = folder.items.filter { selection.contains($0.id) } }
        .disabled(selection.isEmpty || isDeleting)
        .foregroundStyle(selection.isEmpty || isDeleting ? .tertiary : .primary)
        .help("Delete")
      Button("Refresh", systemImage: "arrow.clockwise") { folder.reload(on: drive) }.help("Refresh")
      ConnectionMenu(account: account)
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
    .foregroundStyle(.primary)
    .imageScale(.large)
    .padding(.horizontal, 18)
    .padding(.vertical, 8)
  }

  @ViewBuilder private var content: some View {
    if manage.searchesInside, !store.searchText.isEmpty {
      CloudSearchResults(manage: manage, text: store.searchText, open: open, play: play, selection: $selection)
    } else if let text = folder.problem {
      ContentUnavailableView {
        Label("Couldn’t Open This Folder", systemImage: "exclamationmark.icloud")
      } description: {
        Text(text)
      } actions: {
        Button("Try Again") { folder.reload(on: drive) }
        Button("Edit Connection…") { store.editConnection(account.id) }
      }
    } else if shown.isEmpty {
      if folder.isLoading {
        ProgressView()
      } else if store.searchText.isEmpty {
        ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text("Downloads you save here appear in this folder. You can also drop files to upload them."))
      } else {
        ContentUnavailableView.search(text: store.searchText)
      }
    } else {
      Table(shown, selection: $selection) {
        TableColumn("Name") { item in
          HStack(spacing: 8) {
            Image(nsImage: item.icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            Text(item.name).lineLimit(1).truncationMode(.middle)
          }
        }
        .width(min: 200, ideal: 420)
        TableColumn("Size") { Text($0.size.map(Format.bytes) ?? "—").monospacedDigit().foregroundStyle(.secondary) }
          .width(min: 70, ideal: 90)
        TableColumn("Changed") { Text($0.modified?.formatted(date: .abbreviated, time: .shortened) ?? "—").foregroundStyle(.secondary) }
          .width(min: 110, ideal: 160)
      }
      .tableStyle(.inset(alternatesRowBackgrounds: false))
      .scrollContentBackground(.hidden)
      .contextMenu(forSelectionType: String.self) { ids in
        let chosen = folder.items.filter { ids.contains($0.id) }
        if chosen.count == 1, let item = chosen.first {
          if item.isFolder { Button("Open", systemImage: "folder") { open(item.path) } }
          if item.isPlayable { Button("Play", systemImage: "play") { play(item) } }
        }
        CloudItemMenu(items: chosen, capabilities: drive?.capabilities ?? [], manage: manage)
        if !chosen.isEmpty { Button("Delete…", systemImage: "trash", role: .destructive) { deleting = chosen } }
      } primaryAction: { ids in
        guard let item = folder.items.first(where: { ids.contains($0.id) }) else { return }
        if item.isFolder { open(item.path) } else if item.isPlayable { play(item) }
      }
      .onDeleteCommand { deleting = folder.items.filter { selection.contains($0.id) } }
    }
  }

  private func open(_ path: String) {
    selection = []
    folder.show(path, on: drive)
  }

  private func play(_ item: CloudItem) { openWindow(id: "player", value: StreamRequest(cloud: item, account: account.id)) }

  private func createFolder() {
    let name = folderName.trimmingCharacters(in: .whitespaces)
    Task {
      do {
        guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
        guard !folder.items.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { throw CloudError.alreadyExists(name) }
        guard let drive else { throw CloudError.connectionRemoved }
        try await drive.createFolder(CloudPath.join(folder.path, name))
        folder.reload(on: drive)
      } catch {
        problem = (String(localized: "Couldn’t Create the Folder"), error.localizedDescription)
      }
    }
  }

  private func delete() {
    let items = deleting
    isDeleting = true
    Task {
      do {
        guard let drive else { throw CloudError.connectionRemoved }
        for item in items { try await drive.delete(item) }
      } catch {
        problem = (String(localized: "Couldn’t Delete Everything"), error.localizedDescription)
      }
      isDeleting = false
      deleting = []
      selection = []
      folder.reload(on: drive)
    }
  }

  private func chooseFiles() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = true
    panel.prompt = String(localized: "Upload")
    guard panel.runModal() == .OK else { return }
    uploads.add(panel.urls, to: CloudLocation(account: account.id, path: folder.path))
  }
}

extension UTType {
  /// Whether a file is video or sound by its name. macOS doesn't know all of the kinds that Swirl can play.
  static func isPlayable(_ name: String) -> Bool {
    let ext = (name as NSString).pathExtension.lowercased()
    return UTType(filenameExtension: ext)?.conforms(to: .audiovisualContent) == true
      || ["mkv", "mka", "webm", "flv", "ogg", "ogv", "oga", "opus", "avi", "ts", "m2ts", "mts", "wmv", "wma", "mpg", "mpeg", "vob", "3gp", "divx", "rmvb", "ape"].contains(ext)
  }
}

extension CloudItem {
  var icon: NSImage {
    NSWorkspace.shared.icon(for: isFolder ? .folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data)
  }

  /// Video and sound, including kinds only other apps can play.
  var isPlayable: Bool {
    !isFolder && (size ?? 0) > 0 && UTType.isPlayable(name)
  }
}

private struct UploadList: View {
  @Environment(CloudUploads.self) private var uploads
  let account: UUID

  var body: some View {
    VStack(spacing: 0) {
      Divider()
      ScrollView {
        VStack(spacing: 8) {
          ForEach(uploads.items(in: account)) { item in
            HStack(spacing: 10) {
              VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if let problem = item.problem {
                  Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else {
                  ProgressBar(value: item.size > 0 ? Double(item.sent) / Double(item.size) : 0, tint: .upload, height: 4)
                }
              }
              if item.problem != nil {
                Button("Try Again", systemImage: "arrow.clockwise.circle") { uploads.retry(item.id) }.help("Try Again")
              }
              Button("Cancel", systemImage: "xmark.circle") { uploads.remove(item.id) }.help("Cancel")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
          }
          if uploads.isHeld, !uploads.items(in: account).isEmpty {
            Label("Uploads wait until the conditions you chose for transfers allow them.", systemImage: "pause.circle")
              .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
          }
          FinishedUploadRows(account: account)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
      }
      .frame(maxHeight: 130)
      .fixedSize(horizontal: false, vertical: true)
    }
  }
}
