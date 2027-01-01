import CloudStorage
import SwiftUI

/// What the browser's menus offer for one item beyond opening, playing and deleting: renaming, moving, copying and links.
/// Only what the connection's service can do.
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
    }
  }
}

/// The free space, where the service says it.
struct CloudSpaceRow: View {
  let manage: CloudManagement

  var body: some View {
    if let summary = manage.space?.summary {
      Label(summary, systemImage: "internaldrive")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(Text("Space in this storage: \(summary)"))
    }
  }
}

extension View {
  /// This folder only, or every folder inside it too, with the service's own search.
  @ViewBuilder func cloudSearchScopes(_ manage: CloudManagement, isOffered: Bool) -> some View {
    if isOffered {
      searchScopes(Binding(get: { manage.searchesInside }, set: { manage.searchesInside = $0 }), activation: .onSearchPresentation) {
        Text("This Folder").tag(false)
        Text("Folders Inside Too").tag(true)
      }
    } else {
      self
    }
  }

  /// The sheets and messages of renaming, moving, copying, links and keeping folders in step.
  func cloudManagement(_ manage: CloudManagement, location: CloudLocation, reload: @escaping () -> Void) -> some View {
    modifier(CloudManagementSheets(manage: manage, location: location, reload: reload))
  }
}

private struct CloudManagementSheets: ViewModifier {
  @Environment(CloudStore.self) private var cloud
  @Environment(CloudUploads.self) private var uploads
  @Bindable var manage: CloudManagement
  let location: CloudLocation
  let reload: () -> Void
  @State private var name = ""

  private var drive: (any CloudDrive)? { cloud.drive(location.account) }

  func body(content: Content) -> some View {
    content
      .onChange(of: manage.renaming?.id) { if let item = manage.renaming { name = item.name } }
      .alert("Rename", isPresented: Binding(get: { manage.renaming != nil }, set: { if !$0 { manage.renaming = nil } }), presenting: manage.renaming) { item in
        TextField("Name", text: $name)
        Button("Rename") {
          let new = name.trimmingCharacters(in: .whitespacesAndNewlines)
          guard new != item.name else { return }
          manage.rename(item, to: new, on: drive, done: reload)
        }
        Button("Cancel", role: .cancel) {}
      }
      .sheet(item: $manage.sheet) { sheet in
        switch sheet {
        case .move(let items):
          if let account = cloud.account(location.account) {
            CloudFolderPicker(account: account, start: location.path, action: "Move Here") { manage.move(items, to: $0, on: drive, done: reload) }
          }
        case .copy(let items):
          CopyDestinationSheet(items: items, location: location) { place in
            manage.copy(items, from: location.account, to: place, uploads: uploads, cloud: cloud, done: reload)
          }
        case .share(let item):
          ShareLinkSheet(item: item, lifetimes: drive?.linkLifetimes ?? []) { try await manage.shareLink(for: item, lasting: $0, on: drive) }
        case .sync:
          CloudSyncScreen(location: location)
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
      .onChange(of: manage.problem?.title) { _, new in if new != nil { Haptics.play(.failure) } }
  }
}

/// Chooses a connection, then a folder in it.
private struct CopyDestinationSheet: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dismiss) private var dismiss
  let items: [CloudItem]
  let location: CloudLocation
  let copy: (CloudLocation) -> Void
  @State private var target: CloudAccount?

  var body: some View {
    NavigationStack {
      List {
        Section {
          ForEach(cloud.places) { account in
            Button { target = account } label: {
              HStack {
                Text(account.name).foregroundStyle(Color.primary)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
              }
            }
          }
        } footer: {
          if cloud.server != nil {
            Text("Between connections, and where the service can’t copy by itself, files go through the server as uploads. Nothing that’s there is replaced.")
          } else {
            Text("Between connections, and where the service can’t copy by itself, files go through this device as uploads. Nothing that’s there is replaced.")
          }
        }
      }
      .canvasForm()
      .navigationTitle(items.count == 1 ? String(localized: "Copy “\(items[0].name)” To") : String(localized: "Copy \(items.count) Items To"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
    .sheet(item: $target) { account in
      CloudFolderPicker(account: account, start: account.id == location.account ? location.path : "", action: "Copy Here") { path in
        copy(CloudLocation(account: account.id, path: path))
        dismiss()
      }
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

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if !lifetimes.isEmpty {
            Picker("Lasts", selection: $lifetime) {
              ForEach(lifetimes) { Text($0.title).tag(Optional($0)) }
            }
            .onChange(of: lifetime) { link = nil }
          }
          if let link {
            Text(link.absoluteString).font(.footnote.monospaced()).textSelection(.enabled).lineLimit(3)
            ShareLink(item: link) { Label("Share Link", systemImage: "square.and.arrow.up") }
            Button("Copy Link", systemImage: "doc.on.doc") {
              UIPasteboard.general.url = link
              Haptics.play(.success)
            }
          } else {
            Button {
              makeLink()
            } label: {
              HStack {
                Text("Make Link")
                if isMaking {
                  Spacer()
                  ProgressView()
                }
              }
            }
            .disabled(isMaking)
          }
        } footer: {
          Text("Anyone who has the link can open it, without signing in.")
        }
        if let problem { Section { Text(problem).foregroundStyle(.red) } }
      }
      .canvasForm()
      .navigationTitle(item.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
    .onAppear { lifetime = lifetimes.first }
    .presentationDetents([.medium, .large])
  }

  private func makeLink() {
    isMaking = true
    problem = nil
    Task {
      do { link = try await make(lifetime) } catch { problem = error.localizedDescription }
      isMaking = false
    }
  }
}
