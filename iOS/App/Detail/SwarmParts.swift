import SwiftUI
import TorrentEngine

struct PeersPart: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let peers: [PeerSnapshot]
  @State private var isAdding = false
  @State private var address = ""

  var body: some View {
    VStack(spacing: 8) {
      HStack {
        Text("\(peers.count) connected · \(peers.filter(\.isSeed).count) seeds").foregroundStyle(.secondary)
        Spacer()
        Button("Add Peer…") { isAdding = true }.disabled(!torrent.activity.isActive || !store.canControlShown)
      }
      .partHeader()
      // Partial seeds (BEP 21) and super seeding (BEP 16): SeedingItems.swift.
      SeedingNote(torrent: torrent, peers: peers)
      // Counted by the DHT (BEP 33), only while the trackers don't count the swarm.
      if let estimate = torrent.swarmEstimate {
        Text("DHT estimate · Seeds: \(estimate.seeds) · Peers: \(estimate.peers)")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 4)
      }
      if peers.isEmpty {
        ContentUnavailableView(
          "No Peers", systemImage: "person.2",
          description: Text(torrent.activity.isActive ? "Looking for peers…" : "Peers appear while the transfer is active."))
      } else {
        LazyVStack(spacing: 0) {
          ForEach(peers) { peer in
            row(peer)
            if peer.id != peers.last?.id { Divider().padding(.leading, 16) }
          }
        }
        .card(radius: 20)
        Text("D/d downloading · U/u uploading · E encrypted · I incoming · H DHT · X PEX · L local")
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
      }
    }
    .alert("Add Peer", isPresented: $isAdding) {
      TextField("Address", text: $address, prompt: Text("192.168.1.20:51413")).keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never)
      Button("Add", action: add)
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Enter the IP address and port of a peer to connect to.")
    }
  }

  private func row(_ peer: PeerSnapshot) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        if peer.isEncrypted { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Encrypted") }
        Text(peer.client).font(.subheadline.weight(.medium)).lineLimit(1)
        Spacer()
        if peer.downloadRate >= 1 { SpeedLabel(direction: .down, rate: peer.downloadRate) }
        if peer.uploadRate >= 1 { SpeedLabel(direction: .up, rate: peer.uploadRate) }
      }
      HStack {
        Text(peer.address.description).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        Text(verbatim: peer.transportName)
        Text(peer.flags).foregroundStyle(.tertiary)
        Spacer()
        Text(Format.percent(peer.progress))
      }
      .font(.caption.monospaced())
      .foregroundStyle(.secondary)
      ProgressBar(value: peer.progress, tint: peer.isSeed ? .upload : .download, height: 4)
    }
    .font(.caption)
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .accessibilityElement(children: .combine)
    .modifier(PeerBanMenu(address: peer.address.host, torrent: torrent.id))
  }

  private func add() {
    let parts = address.trimmingCharacters(in: .whitespaces).split(separator: ":")
    guard parts.count >= 2, let port = UInt16(parts.last!) else { return Haptics.play(.failure) }
    let host = parts.dropLast().joined(separator: ":").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    store.addPeer(torrent.id, address: PeerAddress(host: host, port: port))
    Haptics.play(.success)
    address = ""
  }
}

struct TrackersPart: View {
  @Environment(TorrentStore.self) private var store
  @Environment(Navigator.self) private var navigator
  let torrent: TorrentSnapshot
  let trackers: [TrackerStatus]
  @State private var isAdding = false
  @State private var address = ""
  /// The tracker whose address is being changed in every transfer.
  @State private var changing: TrackerStatus?

  var body: some View {
    VStack(spacing: 8) {
      HStack {
        Button("Add Tracker", systemImage: "plus") { isAdding = true }
          .disabled(!store.canControlShown)
        Spacer()
        Button("Reannounce", systemImage: "arrow.clockwise") {
          store.reannounce([torrent.id])
        }
        .disabled(!torrent.activity.isActive || !store.canControlShown)
      }
      .partHeader()
      if trackers.isEmpty {
        ContentUnavailableView(
          "No Trackers", systemImage: "antenna.radiowaves.left.and.right",
          description: Text(torrent.isPrivate ? "" : "Peers are found through DHT, peer exchange and the local network."))
      } else {
        LazyVStack(spacing: 0) {
          ForEach(trackers) { tracker in
            row(tracker)
            if tracker.id != trackers.last?.id { Divider().padding(.leading, 40) }
          }
        }
        .card(radius: 20)
        .clipShape(.rect(cornerRadius: 20))
      }
    }
    .alert("Add Tracker", isPresented: $isAdding) {
      TextField("Add Tracker", text: $address, prompt: Text("udp://tracker.example.org:1337/announce")).keyboardType(.URL).textInputAutocapitalization(.never)
      Button("Add", action: add)
      Button("Cancel", role: .cancel) {}
    }
    .sheet(item: $changing) { tracker in TrackerAddressSheet(tracker: tracker) }
  }

  private func row(_ tracker: TrackerStatus) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Circle().fill(color(tracker.state)).frame(width: 10, height: 10).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(URL(string: tracker.url)?.host ?? tracker.url).font(.subheadline.weight(.medium)).lineLimit(1)
          if tracker.hasLogin {
            Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Has a login")
          }
          Spacer()
          Text("Tier \(tracker.tier + 1)").font(.caption).foregroundStyle(.tertiary)
        }
        Text(([summary(tracker)] + tracker.familyLines).joined(separator: "\n")).font(.caption)
          .foregroundStyle(tracker.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(5)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, minHeight: Metrics.touch, alignment: .leading)
    .background(Color.cardFill)
    .accessibilityElement(children: .combine)
    .contextMenu {
      Button("Copy URL", systemImage: "link") {
        UIPasteboard.general.string = tracker.url
        Haptics.play(.success)
        navigator.say(String(localized: "Copied"), symbol: "document.on.document")
      }
      // It changes every transfer that has it, which on a server needs the right to manage.
      if store.allowsShown("trackers.replace") { Button("Change Address…", systemImage: "pencil") { changing = tracker } }
      if store.canControlShown {
        Button("Remove Tracker", systemImage: "trash", role: .destructive) { store.removeTracker(torrent.id, url: tracker.url) }
      }
    }
  }

  private func add() {
    let url = address.trimmingCharacters(in: .whitespaces)
    guard TrackerURL.isSupported(url) else {
      Haptics.play(.failure)
      return
    }
    store.addTracker(torrent.id, url: url)
    Haptics.play(.success)
    address = ""
  }

  private func color(_ state: TrackerStatus.State) -> Color {
    switch state {
    case .working: .green
    case .updating: .yellow
    case .failed: .red
    case .notContacted, .disabled: .secondary
    }
  }

  private func summary(_ t: TrackerStatus) -> String {
    // A paused transfer's trackers were only asked for numbers.
    if t.hasCountsOnly { return t.countWords.joined(separator: " · ") }
    switch t.state {
    case .notContacted: return String(localized: "Not contacted yet")
    case .updating: return String(localized: "Announcing…")
    case .disabled: return String(localized: "Disabled")
    case .failed: return t.message ?? String(localized: "Couldn’t reach the tracker")
    case .working:
      var parts = t.countWords
      parts.append(String(localized: "\(t.peersReceived) peers received"))
      if let r = t.responseTime { parts.append(String(localized: "\(Int(r * 1000)) ms")) }
      if let next = t.nextAnnounce, next > Date() { parts.append(String(localized: "next \(next.formatted(.relative(presentation: .named)))")) }
      // What the tracker warns about is its own words.
      if let warning = t.warning { parts.append(warning) }
      return parts.joined(separator: " · ")
    }
  }
}
