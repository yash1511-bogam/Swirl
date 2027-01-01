import CloudStorage
import SwiftUI

/// What the browser's menu offers for what's chosen, beyond opening, playing and deleting.
struct CloudItemMenu: View {
  @Environment(CloudStore.self) private var cloud
  let items: [CloudItem]
  let capabilities: CloudCapabilities
  let manage: CloudManagement

  var body: some View {
    if items.count == 1, let item = items.first {
      if capabilities.contains(.rename) { Button("Rename…", systemImage: "pencil") { manage.renaming = item } }
      if capabilities.contains(.share), !item.isFolder || capabilities.contains(.shareFolders) {
        Button("Share Link…", systemImage: "link") { manage.sheet = .share(item) }
      }
    }
    if !items.isEmpty {
      if capabilities.contains(.move) { Button("Move To…", systemImage: "folder") { manage.sheet = .move(items) } }
      // On a server, only with the right to manage it.
      if cloud.canCopyFiles { Button("Copy To…", systemImage: "doc.on.doc") { manage.sheet = .copy(items) } }
      Divider()
    }
  }
}

/// The free space, where the service says it.
struct CloudSpaceLabel: View {
  let manage: CloudManagement

  var body: some View {
    if let summary = manage.space?.summary {
      Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize().help("Space in this storage")
    }
  }
}

/// While something is typed in the search field: this folder only, or every folder inside it too.
struct CloudSearchScope: View {
  @Bindable var manage: CloudManagement
  let isSearching: Bool
  let canSearchInside: Bool

  var body: some View {
    if isSearching, canSearchInside {
      HStack {
        Picker("Search", selection: $manage.searchesInside) {
          Text("This Folder").tag(false)
          Text("Folders Inside Too").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        if manage.isSearching { ProgressView().controlSize(.small) }
        Spacer()
      }
      .padding(.horizontal, 18)
      .padding(.bottom, 8)
    }
  }
}

/// What the service found inside the folder, with where each is.
struct CloudSearchResults: View {
  let manage: CloudManagement
  let text: String
  let open: (String) -> Void
  let play: (CloudItem) -> Void
  @Binding var selection: Set<String>

  var body: some View {
    if let problem = manage.searchProblem {
      ContentUnavailableView("Couldn’t Search", systemImage: "exclamationmark.magnifyingglass", description: Text(problem))
    } else if manage.results.isEmpty {
      if manage.isSearching { ProgressView() } else { ContentUnavailableView.search(text: text) }
    } else {
      Table(manage.results, selection: $selection) {
        TableColumn("Name") { item in
          HStack(spacing: 8) {
            Image(nsImage: item.icon).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
              Text(item.name).lineLimit(1).truncationMode(.middle)
              let parent = CloudPath.parent(item.path)
              if !parent.isEmpty { Text(parent.replacingOccurrences(of: "/", with: " › ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
          }
        }
        .width(min: 200, ideal: 420)
        TableColumn("Size") { Text($0.size.map(Format.bytes) ?? "—").monospacedDigit().foregroundStyle(.secondary) }.width(min: 70, ideal: 90)
      }
      .tableStyle(.inset(alternatesRowBackgrounds: false))
      .scrollContentBackground(.hidden)
      .contextMenu(forSelectionType: String.self) { ids in
        if let item = manage.results.first(where: { ids.contains($0.id) }) {
          if item.isFolder {
            Button("Open", systemImage: "folder") { open(item.path) }
          } else {
            Button("Show in Folder", systemImage: "folder") { open(CloudPath.parent(item.path)) }
          }
          if item.isPlayable { Button("Play", systemImage: "play") { play(item) } }
        }
      } primaryAction: { ids in
        guard let item = manage.results.first(where: { ids.contains($0.id) }) else { return }
        if item.isFolder { open(item.path) } else if item.isPlayable { play(item) } else { open(CloudPath.parent(item.path)) }
      }
    }
  }
}

extension View {
  /// The sheets and messages of renaming, moving, copying and links.
  func cloudManagement(_ manage: CloudManagement, account: CloudAccount, folder: String, reload: @escaping () -> Void) -> some View {
    modifier(CloudManagementSheets(manage: manage, account: account, folder: folder, reload: reload))
  }
}

private struct CloudManagementSheets: ViewModifier {
  @Environment(CloudStore.self) private var cloud
  @Environment(CloudUploads.self) private var uploads
  @Bindable var manage: CloudManagement
  let account: CloudAccount
  let folder: String
  let reload: () -> Void

  private var drive: (any CloudDrive)? { cloud.drive(account.id) }

  func body(content: Content) -> some View {
    content
      .appSheet(item: $manage.renaming) { item in
        RenameSheet(item: item) { name in manage.rename(item, to: name, on: drive, done: reload) }
      }
      .appSheet(item: $manage.sheet) { sheet in
        switch sheet {
        case .move(let items):
          CloudFolderPicker(account: account, start: folder, action: "Move Here") { target in manage.move(items, to: target, on: drive, done: reload) }
        case .copy(let items):
          CopyDestinationSheet(items: items, account: account, folder: folder) { place in
            manage.copy(items, from: account.id, to: place, uploads: uploads, cloud: cloud, done: reload)
          }
        case .share(let item):
          ShareLinkSheet(item: item, lifetimes: drive?.linkLifetimes ?? []) { lifetime in try await manage.shareLink(for: item, lasting: lifetime, on: drive) }
        case .sync:
          CloudSyncSheet(location: CloudLocation(account: account.id, path: folder))
        }
      }
      .alert(manage.problem?.title ?? "", isPresented: Binding(get: { manage.problem != nil }, set: { if !$0 { manage.problem = nil } })) {
        Button("OK") {}
      } message: {
        Text(manage.problem?.message ?? "")
      }
      .alert("Copying", isPresented: Binding(get: { manage.notice != nil }, set: { if !$0 { manage.notice = nil } })) {
        Button("OK") {}
      } message: {
        Text(manage.notice ?? "")
      }
  }
}

private struct RenameSheet: View {
  @Environment(\.dismiss) private var dismiss
  let item: CloudItem
  let rename: (String) -> Void
  @State private var name = ""

  private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Rename “\(item.name)”").font(.headline).accessibilityAddTraits(.isHeader)
      TextField("Name", text: $name).textFieldStyle(.roundedBorder).onSubmit(done)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Rename", action: done).keyboardShortcut(.defaultAction).disabled(!CloudPath.isValidName(trimmed) || trimmed == item.name)
      }
    }
    .padding(18)
    .frame(width: 380)
    .onAppear { name = item.name }
  }

  private func done() {
    guard CloudPath.isValidName(trimmed), trimmed != item.name else { return }
    rename(trimmed)
    dismiss()
  }
}

/// Chooses a connection, then a folder in it.
private struct CopyDestinationSheet: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let items: [CloudItem]
  let account: CloudAccount
  let folder: String
  let copy: (CloudLocation) -> Void
  @State private var target: CloudAccount?

  var body: some View {
    if let target {
      CloudFolderPicker(account: target, start: target.id == account.id ? folder : "", action: "Copy Here") { path in
        copy(CloudLocation(account: target.id, path: path))
      }
    } else {
      VStack(alignment: .leading, spacing: 0) {
        Group {
          if items.count == 1 { Text("Copy “\(items[0].name)” To") } else { Text("Copy \(items.count) Items To") }
        }
        .font(.headline).accessibilityAddTraits(.isHeader).padding(14)
        Divider()
        List(cloud.places) { account in
          Button { target = account } label: {
            HStack {
              Label { Text(account.name) } icon: { account.provider.logo }
              Spacer()
              Image(systemName: "chevron.right").foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
        }
        .scrollContentBackground(.hidden)
        Divider()
        Group {
          if cloud.server != nil {
            Text("Between connections, and where the service can’t copy by itself, files go through the server as uploads. Nothing that’s there is replaced.")
          } else {
            Text("Between connections, and where the service can’t copy by itself, files go through this Mac as uploads. Nothing that’s there is replaced.")
          }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(14)
        HStack {
          Spacer()
          Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding([.horizontal, .bottom], 14)
      }
      .frame(width: 480, height: 420)
    }
  }
}

private struct ShareLinkSheet: View {
  @Environment(\.dismiss) private var dismiss
  let item: CloudItem
  let lifetimes: [CloudLinkLifetime]
  let make: (CloudLinkLifetime?) async throws -> URL
  @State private var lifetime: CloudLinkLifetime?
  @State private var link: URL?
  @State private var problem: String?
  @State private var isMaking = false
  @State private var isCopied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Link to “\(item.name)”").font(.headline).accessibilityAddTraits(.isHeader)
      Text("Anyone who has the link can open it, without signing in.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !lifetimes.isEmpty {
        Picker("Lasts", selection: $lifetime) {
          ForEach(lifetimes) { Text($0.title).tag(Optional($0)) }
        }
        .onChange(of: lifetime) { link = nil }
      }
      if let link {
        HStack {
          Text(link.absoluteString).textSelection(.enabled).lineLimit(2).truncationMode(.middle).font(.callout.monospaced())
          Spacer()
          Button(isCopied ? "Copied" : "Copy Link", systemImage: isCopied ? "checkmark" : "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.absoluteString, forType: .string)
            isCopied = true
          }
          ShareLink(item: link) { Label("Share", systemImage: "square.and.arrow.up") }
        }
      }
      if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
      HStack {
        if isMaking { ProgressView().controlSize(.small) }
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        if link == nil { Button("Make Link", action: makeLink).keyboardShortcut(.defaultAction).disabled(isMaking) }
      }
    }
    .padding(18)
    .frame(width: 460)
    .onAppear { lifetime = lifetimes.first }
  }

  private func makeLink() {
    isMaking = true
    problem = nil
    isCopied = false
    Task {
      do { link = try await make(lifetime) } catch { problem = error.localizedDescription }
      isMaking = false
    }
  }
}
