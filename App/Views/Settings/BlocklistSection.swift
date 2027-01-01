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
  @State private var showsBans = false

  var body: some View {
    @Bindable var settings = settings
    let status = store.statistics.blocklist
    let lists = settings.blocklists.lists
    // While a server is shown, its lists and bans: the lists are its settings, which the page's copy sends there.
    let mirror = store.remote == nil ? nil : store.servers?.mirror
    CardSection {
      ForEach(lists) { BlocklistRow(source: $0) }
      if status.isPreparing {
        Label("Getting the lists ready…", systemImage: "hourglass")
          .foregroundStyle(.secondary)
      }
      LabeledContent {
        HStack {
          Button("Add from the Web…") { addsList = true }
          // A file is read on this Mac, and a server loads its lists by itself: neither works from afar.
          Button("Import File…") { if let mirror { mirror.notHere(.notFromAfar) } else { importsFile = true } }
        }
        .disabled(lists.count >= BlocklistSettings.largestLists)
        .appSheet(isPresented: $addsList) { AddBlocklistSheet() }
        .fileImporter(isPresented: $importsFile, allowedContentTypes: [.item]) { result in
          guard case .success(let url) = result else { return }
          Task { @MainActor in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            await store.importBlocklist(from: url)
          }
        }
      } label: {
        if status.ipv4Ranges + status.ipv6Ranges > 0 {
          Text("Ranges kept away: \(status.ipv4Ranges + status.ipv6Ranges)")
        }
      }
      if lists.contains(where: { !$0.isImported }) {
        Picker("Load again", selection: $settings.blocklists.updateHours) {
          ForEach(AppSettings.blocklistIntervals, id: \.self) { Text(AppSettings.blocklistIntervalName($0)).tag($0) }
        }
        LabeledContent {
          // A shown server loads its lists itself, when this Mac may ask it to.
          Button("Load Now") { store.updateBlocklists() }
            .disabled(status.lists.contains(where: \.isUpdating) || !store.allowsShown("blocklist.update"))
        } label: {
          if status.waitsForWiFi { Text("Waits for Wi-Fi or a wired network") }
        }
      }
      if !lists.isEmpty {
        Toggle("Also for trackers and web seeds", isOn: $settings.blocklists.appliesToServers)
      }
    } header: {
      Text("Blocklists")
    } footer: {
      Text("A blocklist keeps away addresses that someone collected, such as those of companies that watch swarms. It doesn’t make you anonymous: whoever watches can use addresses no list knows, and still sees yours. Lists load the way you chose for the web, and never apply to your home network.").foregroundStyle(.secondary)
    }
    CardSection {
      Toggle("Ban clients that only take", isOn: $settings.blocklists.bansTakers)
      LabeledContent("Banned now: \(status.bans)") {
        // A shown server's bans are its own, which it sends (Blocklists.swift).
        Button("Show Bans…") { showsBans = true }
          .appSheet(isPresented: $showsBans) { BansSheet() }
      }
    } header: {
      Text("Bans")
    } footer: {
      Text("Bans hold for every transfer, also after Swirl starts again. Peers that send wrong data are banned automatically, for a day at first and longer each time it happens again, but an address that many people share is only banned for an hour. With the rule on, peers are also banned for what they do, not for the name they give: for taking a lot and giving nothing back, and for lying about what they have.").foregroundStyle(.secondary)
    }
  }

}

/// One list: on or off, how many entries it has and from when, or why it didn't load.
private struct BlocklistRow: View {
  @Environment(TorrentStore.self) private var store
  /// The page's settings: this Mac's, or the shown server's copy, which sends a change there.
  @Environment(AppSettings.self) private var settings
  let source: BlocklistSource

  var body: some View {
    let problem = store.statistics.blocklist.list(source.id)?.problem
    HStack {
      Toggle(isOn: Binding { source.isEnabled } set: { isOn in
        if let index = settings.blocklists.lists.firstIndex(where: { $0.id == source.id }) { settings.blocklists.lists[index].isEnabled = isOn }
      }) {
        VStack(alignment: .leading, spacing: 2) {
          Text(source.name)
          Text(store.blocklistSummary(source))
            .font(.caption)
            .foregroundStyle(problem == nil ? Color.secondary : Color.orange)
          if let url = source.url {
            Text(url.absoluteString)
              .font(.caption.monospaced())
              .foregroundStyle(.tertiary)
              .lineLimit(1)
              .truncationMode(.middle)
              .textSelection(.enabled)
          }
        }
      }
      Button(role: .destructive) {
        settings.blocklists.lists.removeAll { $0.id == source.id }
      } label: {
        Image(systemName: "minus.circle")
      }
      .buttonStyle(.borderless)
      .help("Remove")
      .accessibilityLabel("Remove")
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
    VStack(spacing: 0) {
      Form {
        Section {
          TextField("Name", text: $name)
          TextField("Address", text: $address, prompt: Text(verbatim: "https://example.com/level1.gz"))
        } header: {
          Text("Add a Blocklist")
        } footer: {
          Text("Lists in the P2P, DAT or CIDR form, as text or packed with gzip, xz or ZIP.")
            .foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Add") {
          if add() { dismiss() }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!isLoadable)
      }
      .padding()
    }
    .frame(width: 460)
  }

  /// Into the settings of the page it came from, as `TorrentStore.addBlocklist` does for this Mac's: a server's copy sends
  /// it there, and the list is loaded where it's used. False if the address can't be one.
  private func add() -> Bool {
    let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: text), BlocklistSettings.isLoadable(url), settings.blocklists.lists.count < BlocklistSettings.largestLists else { return false }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    settings.blocklists.lists.append(BlocklistSource(name: trimmed.isEmpty ? url.host ?? text : trimmed, url: url))
    return true
  }
}

/// The bans that hold now, with why, until when and where, and a way to lift each one or all.
private struct BansSheet: View {
  @Environment(TorrentStore.self) private var store
  @Environment(\.dismiss) private var dismiss
  @State private var list = BanList()

  var body: some View {
    VStack(spacing: 0) {
      if list.bans.isEmpty {
        ContentUnavailableView("No Bans", systemImage: "hand.raised", description: Text("Addresses you ban, and those banned for what they did, appear here."))
      } else {
        List(list.bans) { ban in
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(ban.address)
                .font(.body.monospaced())
                .textSelection(.enabled)
              Text([ban.reasonText, ban.context].compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
              Text(ban.endText)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Lift") { store.liftBan(ban.address) }
              .disabled(!store.allowsShown("ban.lift"))
          }
        }
        .listStyle(.inset)
      }
      Divider()
      HStack {
        Button("Lift All") { store.liftAllBans() }
          .disabled(list.bans.isEmpty || !store.allowsShown("ban.liftAll"))
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
      .padding()
    }
    .frame(width: 520, height: 420)
    .onAppear { list.follow(store) }
    .onChange(of: store.statistics.blocklist) { list.follow(store) }
  }
}

/// "Ban for a Day" and "Ban for Good" in the menu of a peer.
struct PeerBanMenu: View {
  @Environment(TorrentStore.self) private var store
  let address: String
  let torrent: TorrentID

  var body: some View {
    // A shown server's peers are banned there, where this Mac may control its transfers.
    if store.allowsShown("ban.add") {
      Button("Ban for a Day", systemImage: "hand.raised") { store.ban(address, forADay: true, in: torrent) }
      Button("Ban for Good", systemImage: "hand.raised.fill", role: .destructive) { store.ban(address, forADay: false, in: torrent) }
    }
  }
}
