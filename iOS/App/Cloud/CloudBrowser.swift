import CloudStorage
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One folder in a connection.
struct CloudBrowser: View {
  @Environment(TorrentStore.self) private var store
  @Environment(CloudStore.self) private var cloud
  @Environment(CloudUploads.self) private var uploads
  @Environment(Navigator.self) private var navigator
  let location: CloudLocation
  let edit: (CloudAccount) -> Void

  @State private var folder = CloudFolder()
  @State private var search = ""
  @State private var selected: Set<String> = []
  @State private var isSelecting = false
  @State private var openRow: String?
  @State private var isNaming = false
  @State private var name = ""
  @State private var isPicking = false
  @State private var isPickingPhotos = false
  @State private var photos: [PhotosPickerItem] = []
  @State private var deleting: [CloudItem] = []
  @State private var isDeleting = false
  @State private var problem: PresentedError?
  /// Renaming, moving, copying, links, searching inside folders and the free space: CloudManage.swift.
  @State private var manage = CloudManagement()
  @Environment(\.halves) private var halves
  @Environment(\.isStacked) private var isStacked
  @Environment(\.dynamicTypeSize) private var typeSize

  private var account: CloudAccount? { cloud.account(location.account) }
  private var drive: (any CloudDrive)? { cloud.drive(location.account) }
  private var shown: [CloudItem] {
    if manage.searchesInside, !search.isEmpty { return manage.results }
    return search.isEmpty ? folder.items : folder.items.filter { $0.name.localizedStandardContains(search) }
  }

  var body: some View {
    questions(over: folderPage)
      .onChange(of: deleting.isEmpty) { _, isEmpty in if !isEmpty { Haptics.play(.warning) } }
      .onChange(of: problem?.id) { _, new in if new != nil { Haptics.play(.failure) } }
  }

  /// The folder, and what brings files into it.
  private var folderPage: some View {
    Group {
      if let text = folder.problem { trouble(text) } else { list.softBottomEdge() }
    }
    .onCanvas()
    .pageTitle(location.path.isEmpty ? account?.name ?? "" : CloudPath.name(location.path))
    .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search")
    .cloudSearchScopes(manage, isOffered: drive?.capabilities.contains(.search) == true)
    .toolbar { toolbar }
    .keepsButtons(isSelecting)
    .task {
      await cloud.load()
      load()
      manage.loadSpace(on: drive)
    }
    // A server says what its service can do a moment after its connection shows.
    .onChange(of: drive?.capabilities) { manage.loadSpace(on: drive) }
    .onChange(of: "\(manage.searchesInside) \(search)") {
      if manage.searchesInside { manage.search(search, in: location.path, on: drive) } else { manage.stopSearching() }
    }
    .cloudManagement(manage, location: location, reload: load)
    .refreshable { load() }
    .onChange(of: uploads.finished + cloud.changes) { load() }
    .dropDestination(for: URL.self) { urls, _ in
      upload(urls.filter(\.isFileURL))
      return true
    }
    .fileImporter(isPresented: $isPicking, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
      if case .success(let urls) = result { upload(urls) }
    }
    .photosPicker(isPresented: $isPickingPhotos, selection: $photos)
    .onChange(of: photos) { _, new in if !new.isEmpty { uploadPhotos(new) } }
  }

  /// A new folder's name, whether to delete, and what went wrong.
  private func questions(over page: some View) -> some View {
    page
      .alert("New Folder", isPresented: $isNaming) {
        TextField("Name", text: $name)
        Button("Create", action: createFolder)
        Button("Cancel", role: .cancel) {}
      }
      .alert(
        deleting.count == 1 ? "Delete “\(deleting[0].name)”?" : "Delete \(deleting.count) Items?",
        isPresented: Binding(get: { !deleting.isEmpty && !isDeleting }, set: { if !$0, !isDeleting { deleting = [] } })
      ) {
        Button("Delete", role: .destructive) { delete() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          deleting.contains(where: \.isFolder)
            ? "Folders are deleted with everything in them. You can’t undo this."
            : "It’s deleted from \(account?.name ?? "") right away. You can’t undo this.")
      }
      .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in
        Button("OK") {}
      } message: {
        Text($0.message)
      }
  }

  private var list: some View {
    Group {
      if isStacked, !shown.isEmpty {
        let above = (shown.count + 1) / 2
        AboveAndBelow {
          UploadList(account: location.account)
          cards(shown.prefix(above))
        } below: {
          cards(shown.dropFirst(above))
          undecrypted
        }
      } else {
        ScrollView {
          LazyVStack(spacing: 8) {
            CloudSpaceRow(manage: manage)
            UploadList(account: location.account)
            if isUploading { nothing.padding(.top, 24) }
            cards(shown[...])
            undecrypted
          }
          .padding(.horizontal, Metrics.margin)
          .padding(.bottom, Metrics.margin)
          .frame(maxWidth: .infinity)
          .moves(with: shown.map(\.id))
        }
      }
    }
    .onScrollPhaseChange { _, phase in if phase == .interacting { openRow = nil } }
    // In the middle of the page, unless uploads are in the list.
    .overlay { if !isUploading { nothing.besideTheFold(.top) } }
  }

  private func cards(_ some: ArraySlice<CloudItem>) -> some View {
    // In two columns, every card has the same room for its name.
    let lines = halves.map { sides in
      TextRoom(typeSize: typeSize, style: .subheadline, weight: .medium)
        .lines(for: shown.map(\.name), in: sides, beside: 12 + 42 + 12 + 24 + 12 + (isSelecting ? 34 : 0), most: 2)
    }
    return CardColumns(halves: halves, spacing: 8) { ForEach(some) { row($0, lines: lines) } }
  }

  /// Items there that this connection's passwords don't decrypt, which aren't shown.
  @ViewBuilder private var undecrypted: some View {
    if folder.hidden > 0, !manage.searchesInside || search.isEmpty { UndecryptedNote(count: folder.hidden) }
  }

  private var isUploading: Bool { !uploads.items(in: location.account).isEmpty || !uploads.done(in: location.account).isEmpty }

  /// What's there instead of items.
  @ViewBuilder private var nothing: some View {
    if shown.isEmpty {
      if folder.isLoading {
        ProgressView()
      } else if search.isEmpty {
        ContentUnavailableView("Empty Folder", systemImage: "folder", description: Text("Downloads you save here appear in this folder."))
      } else {
        ContentUnavailableView.search(text: search)
      }
    }
  }

  private func row(_ item: CloudItem, lines: Int?) -> some View {
    SwipeRow(
      id: item.id, openRow: $openRow, isEnabled: !isSelecting, radius: 18,
      leading: item.isPlayable ? [SwipeAction(id: "play", title: String(localized: "Play"), symbol: "play", tint: .download) { play(item) }] : [],
      trailing: [SwipeAction(id: "delete", title: String(localized: "Delete"), symbol: "trash", tint: .red) { deleting = [item] }]
    ) {
      Button { tap(item) } label: {
        HStack(spacing: 12) {
          if isSelecting {
            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
              .font(.title3)
              .foregroundStyle(selected.contains(item.id) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
              .contentTransition(.symbolEffect(.replace))
              .transition(.pop)
          }
          Image(systemName: item.symbol)
            .font(.system(size: 20))
            .foregroundStyle(item.isFolder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 42, height: 42)
            .background(Color.well, in: .rect(cornerRadius: 12, style: .continuous))
          VStack(alignment: .leading, spacing: 2) {
            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(lines ?? 2, reservesSpace: lines != nil && !item.isFolder).truncationMode(.middle).multilineTextAlignment(.leading)
            if !item.isFolder { Text(caption(item)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
          }
          Spacer(minLength: 0)
          if item.isFolder {
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
          } else if item.isPlayable {
            Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(.tint)
          }
        }
        .padding(12)
        .frame(maxHeight: .infinity)
        .card(radius: 18)
      }
      .buttonStyle(.press)
      .contextMenu {
        if item.isFolder { Button("Open", systemImage: "folder") { open(item) } }
        if item.isPlayable { Button("Play", systemImage: "play") { play(item) } }
        Button("Select", systemImage: "checkmark.circle") {
          Motion.run {
            isSelecting = true
            selected = [item.id]
          }
        }
        CloudItemMenu(items: [item], capabilities: drive?.capabilities ?? [], manage: manage)
        Button("Delete…", systemImage: "trash", role: .destructive) { deleting = [item] }
      }
    }
  }

  private func caption(_ item: CloudItem) -> String {
    [item.size.map { Format.bytes($0) }, item.modified?.formatted(date: .abbreviated, time: .shortened)].compactMap(\.self).joined(separator: " · ")
  }

  @ToolbarContentBuilder private var toolbar: some ToolbarContent {
    if isSelecting {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = shown.filter { selected.contains($0.id) } }
          .disabled(selected.isEmpty)
      }
      ToolbarItem(placement: .topBarTrailing) {
        // Empty on a server whose connection this device may only look into.
        if cloud.canCopyFiles || drive?.capabilities.contains(.move) == true {
          Menu("Move or Copy", systemImage: "folder") {
            CloudItemMenu(items: shown.filter { selected.contains($0.id) }, capabilities: (drive?.capabilities ?? []).subtracting([.rename, .share]), manage: manage)
          }
          .disabled(selected.isEmpty)
        }
      }
      ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { stopSelecting() } }.staysInReach()
    } else {
      ToolbarItem(placement: .topBarTrailing) {
        Menu("Add", systemImage: "plus") {
          Button("New Folder…", systemImage: "folder.badge.plus") {
            name = ""
            isNaming = true
          }
          Button("Upload Files…", systemImage: "square.and.arrow.up") { isPicking = true }
          Button("Upload Photos and Videos…", systemImage: "photo.on.rectangle") { isPickingPhotos = true }
        }
      }
      MoreMenu {
        Button("Select", systemImage: "checkmark.circle") { Motion.run { isSelecting = true } }
        Button("Refresh", systemImage: "arrow.clockwise", action: load)
        Button("Keep in Step…", systemImage: "arrow.triangle.2.circlepath") { manage.sheet = .sync }
        if let account { Button("Edit Connection…", systemImage: "pencil") { edit(account) } }
        if let account, cloud.unfinished.canTidy(account.id) {
          Button("Unfinished Uploads…", systemImage: "icloud.and.arrow.up") { cloud.unfinished.review(account.id) }
        }
      }
    }
  }

  private func trouble(_ text: String) -> some View {
    ContentUnavailableView {
      Label("Couldn’t Open This Folder", systemImage: "exclamationmark.icloud")
    } description: {
      Text(text)
    } actions: {
      Button("Try Again", action: load).buttonStyle(.borderedProminent)
      if let account { Button("Edit Connection…") { edit(account) } }
    }
    .besideTheFold(.bottom, flat: true)
  }

  // MARK: Actions

  private func load() { folder.show(location.path, on: drive) }

  private func tap(_ item: CloudItem) {
    if openRow != nil { return openRow = nil }
    if isSelecting {
      Haptics.play(.tick)
      Motion.run(Motion.light) { selected.formSymmetricDifference([item.id]) }
    } else if item.isFolder {
      open(item)
    } else if item.isPlayable {
      play(item)
    }
  }

  private func open(_ item: CloudItem) { navigator.cloud.append(CloudLocation(account: location.account, path: item.path)) }
  private func play(_ item: CloudItem) { navigator.player = StreamRequest(cloud: item, account: location.account) }

  private func stopSelecting() {
    Motion.run {
      isSelecting = false
      selected = []
    }
  }

  private func upload(_ urls: [URL]) {
    Haptics.play(.success)
    uploads.add(urls, to: location)
  }

  private func uploadPhotos(_ items: [PhotosPickerItem]) {
    photos = []
    Task {
      for item in items {
        guard let file = try? await item.loadTransferable(type: PickedFile.self) else { continue }
        upload([file.url])
      }
    }
  }

  private func createFolder() {
    let name = name.trimmingCharacters(in: .whitespaces)
    Task {
      do {
        guard CloudPath.isValidName(name) else { throw CloudError.invalidName }
        guard !folder.items.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { throw CloudError.alreadyExists(name) }
        guard let drive else { throw CloudError.connectionRemoved }
        try await drive.createFolder(CloudPath.join(location.path, name))
        load()
      } catch {
        problem = PresentedError(title: String(localized: "Couldn’t Create the Folder"), message: error.localizedDescription)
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
        problem = PresentedError(title: String(localized: "Couldn’t Delete Everything"), message: error.localizedDescription)
      }
      isDeleting = false
      deleting = []
      stopSelecting()
      load()
    }
  }
}

/// A photo or video from the library, copied so that it can be uploaded.
private struct PickedFile: Transferable {
  let url: URL

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .item) { received in
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let copy = folder.appending(path: received.file.lastPathComponent)
      try FileManager.default.copyItem(at: received.file, to: copy)
      return PickedFile(url: copy)
    }
  }
}

private struct UploadList: View {
  @Environment(CloudUploads.self) private var uploads
  let account: UUID

  var body: some View {
    let items = uploads.items(in: account)
    if !items.isEmpty {
      InfoCard(title: "Uploads") {
        ForEach(items) { item in
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
              Text(item.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
              if let problem = item.problem {
                Text(problem).font(.caption).foregroundStyle(.red)
              } else {
                ProgressBar(value: item.size > 0 ? Double(item.sent) / Double(item.size) : 0, tint: .upload, height: 5)
              }
            }
            if item.problem != nil { button("Try Again", "arrow.clockwise.circle") { uploads.retry(item.id) } }
            button("Cancel", "xmark.circle") { uploads.remove(item.id) }
          }
        }
        BackgroundUploadNote(account: account)
      }
      .padding(.bottom, 12)
    }
    FinishedUploadsCard(account: account)
    UnfinishedUploadsCard(account: account)
  }

  private func button(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
    Button(action: action) { Label(title, systemImage: symbol).fingerSized(width: 40, height: Metrics.touch) }
      .labelStyle(.iconOnly)
      .font(.title3)
      .buttonStyle(.pressSmall)
  }
}
