import AVFoundation
import CloudStorage
import RemoteKit
import RemoteModel
import SwiftUI
import TorrentCore
import TorrentEngine

// iPhone and iPad as devices of a Swirl server: the switch at the top of the Transfers tab and the iPad's sidebar,
// pairing by QR code or code, adding on a server, moving files there, and Send To. The same screens show a server's
// transfers: TorrentStore+Remote.swift sends what they do there.

/// "This iPhone" or a paired server, with how it is.
struct SourceMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @State private var removing: ServerLink?
  /// The server whose paired devices are listed (ServerDevices.swift).
  @State private var listing: ServerLink?

  @MainActor static var thisDevice: String { UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "This iPad") : String(localized: "This iPhone") }

  var body: some View {
    if let servers = store.servers {
      let shown = servers.shown
      Menu {
        Picker(selection: Binding(get: { shown?.id ?? "" }, set: { id in choose(servers.links.first { $0.id == id }, in: servers) })) {
          Label(Self.thisDevice, systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone").tag("")
          ForEach(servers.links) { link in
            Label {
              Text(link.name)
              Text(verbatim: "\(link.stateText) · \(link.rightsText)")
            } icon: {
              Image(systemName: "server.rack")
            }
            .tag(link.id)
          }
        } label: {
          EmptyView()
        }
        .pickerStyle(.inline)
        Section {
          Button("Pair with a Server…", systemImage: "qrcode.viewfinder") { servers.isPairing = true }
          if let shown, shown.allows("remote.devices") {
            Button("Devices Paired with “\(shown.name)”…", systemImage: "iphone.and.arrow.forward") { listing = shown }
          }
          if let shown { Button("Remove “\(shown.name)”…", systemImage: "minus.circle", role: .destructive) { removing = shown } }
        }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: shown == nil ? (UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone") : "server.rack")
          Text(shown?.name ?? Self.thisDevice)
            .lineLimit(1)
          if let shown, !shown.isCurrent {
            Image(systemName: "exclamationmark.circle.fill")
              .foregroundStyle(.orange)
              .accessibilityHidden(true)
          }
          Image(systemName: "chevron.down")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(.rect)
      }
      .accessibilityLabel("Transfers on")
      .accessibilityValue(shown.map { "\($0.name), \($0.stateText)" } ?? Self.thisDevice)
      .alert(
        "Remove “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
      ) { link in
        Button("Remove", role: .destructive) { Task { await servers.remove(link) } }
        Button("Cancel", role: .cancel) {}
      } message: { _ in
        Text("This device leaves the server, and its transfers stay there. To control it again, pair again.")
      }
      .sheet(item: $listing) { ServerDevicesPage(link: $0) }
    }
  }

  private func choose(_ link: ServerLink?, in servers: RemoteServers) {
    Haptics.play(.tick)
    // Pages of the other one's transfers have nothing to show.
    navigator.transfers = []
    if navigator.isSelecting { navigator.stopSelecting() }
    servers.show(link)
  }
}

/// At the top of a server's transfers while they may be old, or it can't be used any more.
struct ServerBannerCard: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    if let link = store.remote, link.isOld || link.endedError != nil {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: link.endedError == nil ? "wifi.exclamationmark" : "exclamationmark.triangle.fill")
          .font(.title3)
          .foregroundStyle(.orange)
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 4) {
          Text(link.bannerTitle)
            .font(.subheadline.weight(.semibold))
          if let detail = link.advice ?? link.ageText {
            Text(detail)
              .font(.footnote)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          if link.endedError == .removed {
            Button("Pair Again") { store.servers?.isPairing = true }
              .font(.footnote.weight(.semibold))
              .frame(minHeight: 44)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(14)
      .background(.orange.opacity(0.12), in: .rect(cornerRadius: 16))
      .accessibilityElement(children: .combine)
    }
  }
}

/// Pairs with a server: its QR code through the camera, its pairing link, or the code it shows, with a server that the home
/// network announces or whose address is typed.
struct PairServerScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var code = ""
  @State private var address = ""
  @State private var chosen: String?
  @State private var isScanning = false
  @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)
  @State private var isPairing = false
  @State private var problem: String?

  var body: some View {
    NavigationStack {
      if let servers = store.servers {
        Form {
          if let invitation = servers.invitation {
            Section {
              LabeledContent("Server", value: invitation.name.isEmpty ? String(localized: "Swirl Server") : invitation.name)
            } footer: {
              Text("This device can then see and change transfers there, as far as the server allows.")
            }
          } else {
            Section {
              if isScanning {
                QRScanner { text in scanned(text, servers) }
                  .frame(height: 280)
                  .clipShape(.rect(cornerRadius: 12))
                  .accessibilityLabel("Camera")
                  .accessibilityHint("Point it at the QR code that the server shows.")
              } else if camera == .denied || camera == .restricted {
                Text("Swirl may not use the camera. You can allow it in Settings, or type the code that the server shows instead.")
                  .foregroundStyle(.secondary)
              } else {
                Button("Scan the Server’s QR Code", systemImage: "qrcode.viewfinder") { Task { await scan() } }
                  .frame(minHeight: 44)
              }
            } footer: {
              Text("On the server, start pairing in its remote control settings. It shows a QR code and a code, which work once, for five minutes.")
            }
            Section("Pairing Code") {
              TextField("Pairing Code", text: $code, prompt: Text(verbatim: "1234 5678"))
                .keyboardType(.numberPad)
                .font(.body.monospacedDigit())
              if let held = servers.heldBack {
                Label(held, systemImage: "antenna.radiowaves.left.and.right.slash")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
              if !servers.found.isEmpty {
                Picker("Server", selection: $chosen) {
                  Text("Typed Address").tag(String?.none)
                  ForEach(servers.found) { found in
                    Text(found.paired == nil ? found.name : String(localized: "\(found.name) (paired)")).tag(Optional(found.id))
                  }
                }
              }
              if chosen == nil {
                TextField("Server’s Address", text: $address, prompt: Text(verbatim: "nas.local"))
                  .textInputAutocapitalization(.never)
                  .autocorrectionDisabled()
                  .keyboardType(.URL)
              }
            }
          }
          if let problem {
            Section {
              Label(problem, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            }
          }
          if let trouble = servers.problem {
            Section { Text(trouble).foregroundStyle(.secondary) }
          }
        }
        .navigationTitle("Pair with a Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
          ToolbarItem(placement: .confirmationAction) {
            if isPairing {
              ProgressView()
            } else {
              Button("Pair") { pair(servers) }
                .disabled(!canPair(servers))
            }
          }
        }
        .task { servers.startBrowsing() }
        .onDisappear { servers.stopBrowsing() }
      }
    }
  }

  private func scan() async {
    if camera == .notDetermined {
      _ = await AVCaptureDevice.requestAccess(for: .video)
      camera = AVCaptureDevice.authorizationStatus(for: .video)
    }
    isScanning = camera == .authorized
  }

  private func scanned(_ text: String, _ servers: RemoteServers) {
    isScanning = false
    guard let invitation = PairingLink(text) else {
      Haptics.play(.failure)
      problem = RemoteError.invalidInvitation.localizedDescription
      return
    }
    Haptics.play(.tick)
    servers.invitation = invitation
    pair(servers)
  }

  private func canPair(_ servers: RemoteServers) -> Bool {
    servers.invitation != nil || (PairingInvitation.normalize(code) != nil && (chosen != nil || RemoteServers.endpoint(typed: address) != nil))
  }

  private func pair(_ servers: RemoteServers) {
    isPairing = true
    problem = nil
    Task {
      defer { isPairing = false }
      do {
        if let invitation = servers.invitation {
          try await servers.pair(invitation)
        } else {
          let endpoint = servers.found.first { $0.id == chosen }?.endpoint ?? RemoteServers.endpoint(typed: address)
          guard let endpoint else { throw RemoteError.unreachable(address) }
          try await servers.pair(code: code, at: endpoint)
        }
        Haptics.play(.success)
        dismiss()
      } catch {
        Haptics.play(.failure)
        problem = error.localizedDescription
      }
    }
  }
}

/// Adds a torrent file or magnet links on a paired server, with its folder and categories.
struct ServerAddScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var draft: ServerAddDraft
  /// The server's connection whose folders are shown, to choose one.
  @State private var browsing: CloudAccount?

  init(link: ServerLink, pending: PendingTorrent? = nil, magnets: String = "") {
    _draft = State(initialValue: ServerAddDraft(link: link, pending: pending, magnets: magnets))
  }

  var body: some View {
    @Bindable var draft = draft
    NavigationStack {
      Form {
        Section {
          if let pending = draft.pending {
            LabeledContent("Name", value: pending.metainfo.info.name)
            LabeledContent("Size", value: Format.bytes(pending.metainfo.info.totalSize))
          } else {
            TextField("Magnet Links", text: $draft.magnets, prompt: Text(verbatim: "magnet:?xt=urn:btih:…"), axis: .vertical)
              .lineLimit(3...8)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
          }
        }
        Section {
          Picker("Save To", selection: $draft.place) {
            Text("Where the Server Puts New Transfers").tag(ServerAddDraft.Place.usual)
            ForEach(draft.choices.categories) { category in
              Text(category.name).tag(ServerAddDraft.Place.category(category.id))
            }
            Text("Another Folder on the Server").tag(ServerAddDraft.Place.folder)
            if draft.canChooseCloud, !draft.accounts.isEmpty {
              Section("In the Cloud") {
                ForEach(draft.accounts) { account in
                  Label { Text(account.name) } icon: { account.provider.logo }.tag(draft.cloudPlace(in: account.id))
                }
              }
            }
          }
          if draft.place == .folder {
            TextField("Folder on the Server", text: $draft.folder, prompt: Text(verbatim: draft.choices.folder ?? "/"))
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
          }
          if case .cloud(let place) = draft.place, let account = draft.accounts.first(where: { $0.id == place.account }) {
            Button { browsing = account } label: {
              LabeledContent("Folder") { Text(draft.title(of: place)).lineLimit(2).truncationMode(.middle) }
            }
            .accessibilityHint(Text("Choose Folder…"))
          }
          // Its pieces wait on the server on their way there, as the server says.
          if let note = draft.spaceNote {
            Label {
              Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } icon: {
              Image(systemName: "internaldrive").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .font(.footnote)
            if let problem = draft.spaceProblem { NoticeLabel(text: problem) }
          }
          Picker("Priority", selection: $draft.priority) {
            ForEach(TransferPriority.ordered) { Text($0.title).tag($0) }
          }
          Toggle("Start transfer immediately", isOn: Binding(get: { !draft.startPaused }, set: { draft.startPaused = !$0 }))
          Toggle("Download sequentially", isOn: $draft.sequential)
        } header: {
          Text("On “\(draft.link.name)”")
        } footer: {
          VStack(alignment: .leading, spacing: 4) {
            if draft.place == .usual, let usual = draft.usualPlace { Text(usual) }
            if let note = draft.cloudNote { Text(note) }
          }
        }
        if draft.files.count > 1 {
          Section("Files") {
            ForEach(draft.files) { file in
              Toggle(isOn: Binding(get: { !draft.skipped.contains(file.index) }, set: { if $0 { draft.skipped.subtract([file.index]) } else { draft.skipped.formUnion([file.index]) } })) {
                VStack(alignment: .leading) {
                  Text(file.path.last ?? "")
                  Text(Format.bytes(file.length))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
              }
            }
          }
        }
        if let problem = draft.problem {
          Section {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle(draft.pending == nil ? Text("Add Magnet Link") : Text("Add Torrent"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          if draft.isAdding {
            ProgressView()
          } else {
            Button("Add") {
              Task {
                if await draft.add(store) {
                  Haptics.play(.success)
                  store.magnetDraft = ""
                  dismiss()
                }
              }
            }
            .disabled(!draft.canAdd)
          }
        }
      }
    }
    .task { await draft.load() }
    .task(id: draft.spaceQuestion) { await draft.measureSpace() }
    // Choosing a connection shows its folders, as choosing one for this device does.
    .onChange(of: draft.place) { old, new in
      guard case .cloud(let place) = new else { return }
      if case .cloud(let before) = old, before.account == place.account { return }
      browsing = draft.accounts.first { $0.id == place.account }
    }
    .sheet(item: $browsing) { account in
      CloudFolderPicker(account: account, start: draft.cloudPlace(in: account.id).cloudPath, drive: draft.drive(for: account.id)) { path in
        draft.place = .cloud(CloudLocation(account: account.id, path: path))
      }
    }
    .onDisappear { store.servers?.magnetTarget = nil }
  }
}

/// A torrent file waiting for its options: on this device, or on the paired server it goes to.
struct PendingTorrentScreen: View {
  @Environment(TorrentStore.self) private var store
  let pending: PendingTorrent

  var body: some View {
    if let id = pending.server, let link = store.servers?.links.first(where: { $0.id == id }) {
      ServerAddScreen(link: link, pending: pending).id(link.id)
    } else {
      AddTorrentSheet(pending: pending)
    }
  }
}

/// Magnet links waiting for their options, the same way.
struct MagnetLinkScreen: View {
  @Environment(TorrentStore.self) private var store

  var body: some View {
    if let link = store.servers?.magnetTarget ?? store.remote {
      ServerAddScreen(link: link, magnets: store.magnetDraft).id(link.id)
    } else {
      AddMagnetSheet()
    }
  }
}

/// In the sheets for adding on this device: another of the person's Swirls to add it on instead, such as for a link that
/// another app shared.
struct AddOnServerPicker: View {
  @Environment(TorrentStore.self) private var store
  /// The torrent file, or nil for the magnet links.
  var pending: UUID?

  var body: some View {
    let links = (store.servers?.links ?? []).filter { $0.allows("torrent.addMagnet") }
    if !links.isEmpty {
      Picker("Add On", selection: Binding<String>(get: { "" }, set: { choose($0) })) {
        Text(SourceMenu.thisDevice).tag("")
        ForEach(links) { Text($0.name).tag($0.id) }
      }
    }
  }

  private func choose(_ id: String) {
    guard let link = store.servers?.links.first(where: { $0.id == id }) else { return }
    if let pending, let index = store.pendingTorrents.firstIndex(where: { $0.id == pending }) {
      store.pendingTorrents[index].server = link.id
    } else if pending == nil {
      store.servers?.magnetTarget = link
    }
  }
}

/// Names a folder on the server for the files of these transfers. Only folders that the server allows devices to name work.
struct ServerFolderScreen: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  @Environment(\.dismiss) private var dismiss
  let ids: [TorrentID]
  @State private var folder = ""
  @State private var isMoving = false
  @State private var problem: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Folder on the Server", text: $folder, prompt: Text(verbatim: "/"))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } footer: {
          Text("The server only moves files into folders that it allows other devices to name.")
        }
        if let problem {
          Section {
            Label(problem, systemImage: "exclamationmark.triangle.fill")
              .foregroundStyle(.red)
          }
        }
      }
      .navigationTitle("Move Files To")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          if isMoving {
            ProgressView()
          } else {
            Button("Move") { move() }
              .disabled(!folder.trimmingCharacters(in: .whitespaces).hasPrefix("/"))
          }
        }
      }
    }
    .onAppear { if folder.isEmpty { folder = store.torrents.first { ids.contains($0.id) }?.savePath ?? "" } }
  }

  private func move() {
    guard store.remote != nil else { return dismiss() }
    let path = folder.trimmingCharacters(in: .whitespacesAndNewlines)
    isMoving = true
    problem = nil
    Task {
      defer { isMoving = false }
      do {
        let batch = try await store.moveOnServer(ids, to: path)
        dismiss()
        // One batch there: how far it got, and Undo once it's done.
        if let batch { await CategoryMoves.following(batch, to: URL(filePath: path).lastPathComponent, store: store, navigator: navigator) }
      } catch {
        problem = error.localizedDescription
      }
    }
  }
}

/// Hands the transfers to another of the person's Swirls, in their menus.
struct SendToMenu: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let ids: [TorrentID]

  var body: some View {
    let targets = store.sendTargets()
    if !targets.isEmpty {
      Menu("Send To", systemImage: "paperplane") {
        ForEach(Array(targets.enumerated()), id: \.offset) { _, target in
          let name = target?.name ?? SourceMenu.thisDevice
          Button(name) {
            Task {
              if await store.send(ids, to: target) > 0 { navigator.say(String(localized: "Sent to “\(name)”"), symbol: "paperplane") }
            }
          }
        }
      }
    }
  }
}

/// What remote control opens over the tabs.
struct RemoteScreens: ViewModifier {
  @Environment(TorrentStore.self) private var store

  func body(content: Content) -> some View {
    if let model = store.servers {
      @Bindable var servers = model
      content
        .sheet(isPresented: $servers.isPairing, onDismiss: { servers.invitation = nil }) { PairServerScreen() }
        .sheet(item: Binding(get: { servers.moveTarget.map(ServerMove.init) }, set: { servers.moveTarget = $0?.ids })) { ServerFolderScreen(ids: $0.ids) }
    } else {
      content
    }
  }

  private struct ServerMove: Identifiable {
    let ids: [TorrentID]
    var id: String { ids.map(\.rawValue).joined(separator: ",") }
  }
}

extension View {
  func remoteScreens() -> some View { modifier(RemoteScreens()) }
}
