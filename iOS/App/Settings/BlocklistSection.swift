import SwiftUI
import TorrentEngine
import UniformTypeIdentifiers

/// Blocklists and lasting bans on the Privacy page: the lists and how they're loaded, whether servers are checked too,
/// the rules for clients that only take, and the bans to see and lift.
struct BlocklistSections: View {
  @Environment(AppSettings.self) private var settings
  @Environment(TorrentStore.self) private var store
  @State private var addsList = false
  @State private var importsFile = false

  var body: some View {
    @Bindable var settings = settings
    let status = store.statistics.blocklist
    let lists = settings.blocklists.lists
    // While a server is shown, its lists and bans: the lists are its settings, which the page's copy sends there.
    let mirror = store.remote == nil ? nil : store.servers?.mirror
    Section {
      ForEach(lists) { BlocklistRow(source: $0) }
      if status.isPreparing {
        Label("Getting the lists ready…", systemImage: "hourglass")
          .foregroundStyle(.secondary)
      }
      if status.ipv4Ranges + status.ipv6Ranges > 0 {
        Text("Ranges kept away: \(status.ipv4Ranges + status.ipv6Ranges)")
      }
      Button("Add from the Web…", systemImage: "link") { addsList = true }
        .disabled(lists.count >= BlocklistSettings.largestLists)
        .sheet(isPresented: $addsList) { AddBlocklistSheet() }
      // A file is read on this device, and a server loads its lists by itself: neither works from afar.
      Button("Import File…", systemImage: "doc.badge.plus") { if let mirror { mirror.notHere(.notFromAfar) } else { importsFile = true } }
        .disabled(lists.count >= BlocklistSettings.largestLists)
        .fileImporter(isPresented: $importsFile, allowedContentTypes: [.item]) { result in
          guard case .success(let url) = result else { return }
          Task { @MainActor in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            await store.importBlocklist(from: url)
          }
        }
      if lists.contains(where: { !$0.isImported }) {
        Picker("Load again", selection: $settings.blocklists.updateHours) {
          ForEach(AppSettings.blocklistIntervals, id: \.self) { Text(AppSettings.blocklistIntervalName($0)).tag($0) }
        }
        // A shown server loads its lists itself, when this device may ask it to.
        Button("Load Now", systemImage: "arrow.clockwise") { store.updateBlocklists() }
          .disabled(status.lists.contains(where: \.isUpdating) || !store.allowsShown("blocklist.update"))
        if status.waitsForWiFi {
          Text("Waits for Wi-Fi or a wired network").foregroundStyle(.secondary)
        }
      }
      if !lists.isEmpty {
        Toggle("Also for trackers and web seeds", isOn: $settings.blocklists.appliesToServers)
      }
    } header: {
      Text("Blocklists")
    } footer: {
      Text(
        "A blocklist keeps away addresses that someone collected, such as those of companies that watch swarms. It doesn’t make you anonymous: whoever watches can use addresses no list knows, and still sees yours. Lists load the way you chose for the web, and never apply to your home network."
      )
    }
    Section {
      Toggle("Ban clients that only take", isOn: $settings.blocklists.bansTakers)
      // A shown server's bans are its own, which it sends (Blocklists.swift).
      NavigationLink {
        BansPage()
      } label: {
        Text("Banned now: \(status.bans)")
      }
    } header: {
      Text("Bans")
    } footer: {
      Text(
        "Bans hold for every transfer, also after Swirl starts again. Peers that send wrong data are banned automatically, for a day at first and longer each time it happens again, but an address that many people share is only banned for an hour. With the rule on, peers are also banned for what they do, not for the name they give: for taking a lot and giving nothing back, and for lying about what they have."
      )
    }
  }
}

/// One list: on or off, how many entries it has and from when, or why it didn't load.
private struct BlocklistRow: View {
  @Environment(TorrentStore.self) private var store
  /// The page's settings: this device's, or the shown server's copy, which sends a change there.
  @Environment(AppSettings.self) private var settings
  let source: BlocklistSource

  var body: some View {
    let problem = store.statistics.blocklist.list(source.id)?.problem
    Toggle(isOn: Binding { source.isEnabled } set: { isOn in
      if let index = settings.blocklists.lists.firstIndex(where: { $0.id == source.id }) { settings.blocklists.lists[index].isEnabled = isOn }
    }) {
      VStack(alignment: .leading, spacing: 2) {
        Text(source.name)
        Text(store.blocklistSummary(source))
          .font(.footnote)
          .foregroundStyle(problem == nil ? Color.secondary : Color.orange)
        if let url = source.url {
          Text(url.absoluteString)
            .font(.caption.monospaced())
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
    }
    .swipeActions {
      Button("Remove", systemImage: "trash", role: .destructive) { settings.blocklists.lists.removeAll { $0.id == source.id } }
    }
  }
}

/// A list from the web: its name and address.
private struct AddBlocklistSheet: View {
  @Environment(AppSettings.self) private var settings
  @Environment(\.dismiss) private var dismiss
  @State private var name = ""
  @State private var address = ""

  private var isLoadable: Bool { URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)).map(BlocklistSettings.isLoadable) ?? false }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Name", text: $name)
          TextField("Address", text: $address, prompt: Text(verbatim: "https://example.com/level1.gz"))
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } footer: {
          Text("Lists in the P2P, DAT or CIDR form, as text or packed with gzip, xz or ZIP.")
        }
      }
      .navigationTitle("Add a Blocklist")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Add") { if add() { dismiss() } }
            .disabled(!isLoadable)
        }
      }
    }
  }

  /// Into the settings of the page it came from, as `TorrentStore.addBlocklist` does for this device's: a server's copy sends
  /// it there, and the list is loaded where it's used. False if the address can't be one.
  private func add() -> Bool {
    let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: text), BlocklistSettings.isLoadable(url), settings.blocklists.lists.count < BlocklistSettings.largestLists else { return false }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    settings.blocklists.lists.append(BlocklistSource(name: trimmed.isEmpty ? url.host ?? text : trimmed, url: url))
    return true
  }
}

/// The bans that hold now, with why, until when and where; each can be lifted, or all at once.
private struct BansPage: View {
  @Environment(TorrentStore.self) private var store
  @State private var list = BanList()

  var body: some View {
    List {
      ForEach(list.bans) { ban in
        VStack(alignment: .leading, spacing: 4) {
          Text(ban.address)
            .font(.body.monospaced())
            .textSelection(.enabled)
          Text([ban.reasonText, ban.context].compactMap { $0 }.joined(separator: " · "))
            .font(.footnote)
            .foregroundStyle(.secondary)
          Text(ban.endText)
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .swipeActions {
          if store.allowsShown("ban.lift") {
            Button("Lift", systemImage: "hand.raised.slash") { store.liftBan(ban.address) }
          }
        }
        .accessibilityActions {
          if store.allowsShown("ban.lift") {
            Button("Lift") { store.liftBan(ban.address) }
          }
        }
      }
    }
    .overlay {
      if list.bans.isEmpty {
        ContentUnavailableView("No Bans", systemImage: "hand.raised", description: Text("Addresses you ban, and those banned for what they did, appear here."))
      }
    }
    .navigationTitle("Bans")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Lift All") { store.liftAllBans() }
          .disabled(list.bans.isEmpty || !store.allowsShown("ban.liftAll"))
      }
    }
    .onAppear { list.follow(store) }
    .onChange(of: store.statistics.blocklist) { list.follow(store) }
  }
}

/// "Ban for a Day" and "Ban for Good" in the menu of a peer, and as actions for VoiceOver.
struct PeerBanMenu: ViewModifier {
  @Environment(TorrentStore.self) private var store
  let address: String
  let torrent: TorrentID

  func body(content: Content) -> some View {
    // A shown server's peers are banned there, where this device may control its transfers.
    if !store.allowsShown("ban.add") {
      content
    } else {
      content
        .contextMenu {
          Button("Ban for a Day", systemImage: "hand.raised") { store.ban(address, forADay: true, in: torrent) }
          Button("Ban for Good", systemImage: "hand.raised.fill", role: .destructive) { store.ban(address, forADay: false, in: torrent) }
        }
        .accessibilityAction(named: "Ban for a Day") { store.ban(address, forADay: true, in: torrent) }
        .accessibilityAction(named: "Ban for Good") { store.ban(address, forADay: false, in: torrent) }
    }
  }
}
