import CloudStorage
import SwiftUI
import TorrentEngine

/// Every connected cloud service, and those that can be added.
struct CloudScreen: View {
  @Environment(CloudStore.self) private var cloud
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @State private var adding: CloudProvider?
  @State private var editing: CloudAccount?
  @State private var halves: Halves?
  @Environment(\.isStacked) private var isStacked

  var body: some View {
    @Bindable var navigator = navigator
    NavigationStack(path: $navigator.cloud) {
      Group {
        if isStacked {
          AboveAndBelow { connected } below: { addable }
        } else {
          ScrollView {
            VStack(spacing: 24) {
              connected
              addable
            }
            .padding(.horizontal, Metrics.margin)
            .padding(.bottom, Metrics.margin)
            .frame(maxWidth: .infinity)
            .moves(with: cloud.accounts.map(\.id))
          }
          .softBottomEdge()
        }
      }
      .onCanvas()
      .tabTitle(AppTab.cloud.title)
      .navigationDestination(for: CloudLocation.self) { CloudBrowser(location: $0) { editing = $0 } }
    }
    .bottomRow(halves: $halves)
    .asColumn()
    #if DEBUG
    .onAppear {
      if Demo.value("-screen") == "connect" { adding = Demo.value("-provider").flatMap(CloudProvider.init) ?? .backblaze }
      if Demo.value("-screen") == "connection-edit" { editing = cloud.accounts.first }
    }
    #endif
    .sheet(item: $adding) { provider in
      ConnectionForm(provider: provider) { navigator.cloud = [CloudLocation(account: $0.id, path: "")] }
    }
    .sheet(item: $editing) { ConnectionForm(changing: $0) { _ in } }
    // Code shared with the Mac asks for a connection's form by its identifier.
    .onChange(of: cloud.openForms) { _, open in
      guard let account = cloud.accounts.first(where: { open.contains($0.id.uuidString) }) else { return }
      cloud.openForms = []
      editing = account
    }
  }

  @ViewBuilder private var connected: some View {
    if let problem = cloud.vaultProblem {
      NoticeLabel(text: problem.localizedDescription + " " + String(localized: "Add your connections again to use them."))
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(radius: 20)
    }
    if cloud.accounts.isEmpty {
      introduction
    } else {
      VStack(spacing: 8) {
        GroupTitle("Connected")
        LazyVGrid(columns: halves?.columns() ?? [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 8) {
          ForEach(cloud.accounts) { ConnectionCard(account: $0) { editing = $0 } }
        }
      }
    }
  }

  @ViewBuilder private var addable: some View {
    VStack(spacing: 8) {
      GroupTitle("Add Storage")
      let narrowest: CGFloat = typeSize.isAccessibilitySize ? 280 : 150
      LazyVGrid(columns: halves?.columns(minimum: narrowest) ?? [GridItem(.adaptive(minimum: narrowest), spacing: 12)], spacing: 12) {
        ForEach(CloudProvider.allCases) { provider in
          Button {
            adding = provider
          } label: {
            HStack(spacing: 8) {
              CloudIcon(provider: provider, size: 36)
              // Every card has room for two lines.
              Text(verbatim: "\n").font(.subheadline.weight(.semibold)).lineLimit(2, reservesSpace: true).frame(maxWidth: .infinity)
                .overlay(alignment: .leading) {
                  Text(provider.title).font(.subheadline.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.7).multilineTextAlignment(.leading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 60)
            .card(radius: 22)
          }
          .buttonStyle(.press)
          .accessibilityLabel("Add \(provider.title)")
          .accessibilityIdentifier("storage")
        }
      }
    }
    Label("Your keys are saved on this device only, protected by post-quantum encryption and its Secure Enclave.", systemImage: "lock.shield")
      .font(.footnote)
      .foregroundStyle(.secondary)
      .besideCards()
      .keepsToTheFirstSide()
  }

  private var introduction: some View {
    VStack(spacing: 8) {
      Image(systemName: "externaldrive.badge.icloud").font(.system(size: 46)).foregroundStyle(.tint).padding(.bottom, 4).accessibilityHidden(true)
      Text("Download Straight to the Cloud").font(.title2.weight(.bold))
      Text("Connect your own storage, and torrents, videos and music go there without taking up space on this device.").foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .padding(.top, 8)
  }
}

extension CloudAccount {
  /// Which part of the service it is, without anything secret.
  var detail: String {
    let place = [CloudField.bucket, .host].map { self[$0] }.first { !$0.isEmpty }
    return [name == provider.title ? nil : provider.title, place].compactMap { $0 }.joined(separator: " · ")
  }
}

private struct ConnectionCard: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let account: CloudAccount
  let edit: (CloudAccount) -> Void
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    Button {
      navigator.cloud = [CloudLocation(account: account.id, path: "")]
    } label: {
      HStack(spacing: 12) {
        CloudIcon(provider: account.provider, size: 46)
        VStack(alignment: .leading, spacing: 2) {
          Text(account.name).font(.headline).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
          Text(active > 0 ? String(localized: "\(active) downloads on their way") : account.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).padding(.trailing, 40)
      }
      .padding(16)
      .frame(maxHeight: .infinity)
      .card(radius: 22)
    }
    .buttonStyle(.press)
    .accessibilityIdentifier("connection")
    .overlay(alignment: .trailing) { ConnectionMenu(account: account, edit: edit).frame(width: 52).padding(.trailing, 4) }
  }
}

/// What can be done with a connection as a whole.
struct ConnectionMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let account: CloudAccount
  let edit: (CloudAccount) -> Void
  @State private var isRemoving = false
  @State private var problem: String?

  var body: some View {
    let active = store.unfinished(in: account.id).count + (store.media?.unfinished(in: account.id).count ?? 0)
    Menu {
      Button("Edit Connection…", systemImage: "pencil") { edit(account) }
      Divider()
      Button("Remove Connection…", systemImage: "trash", role: .destructive) {
        Haptics.play(.warning)
        isRemoving = true
      }
    } label: {
      Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).frame(width: Metrics.touch, height: Metrics.touch).contentShape(.rect)
    }
    .confirmationDialog("Remove “\(account.name)”?", isPresented: $isRemoving, titleVisibility: .visible) {
      Button(active > 0 ? "Stop Downloads and Remove" : "Remove", role: .destructive, action: remove)
      Button("Cancel", role: .cancel) {}
    } message: {
      if active > 0 {
        Text("\(active) downloads are still being saved there. They’ll stop, and unfinished files can’t be continued. Finished files stay in your storage.")
      } else {
        Text("Its keys are deleted from this device. Your files stay in your storage.")
      }
    }
    .alert("Couldn’t Remove the Connection", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("OK") {}
    } message: {
      Text(problem ?? "")
    }
  }

  private func remove() {
    Task {
      do {
        try await store.removeConnection(account.id)
        navigator.cloud = []
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}
