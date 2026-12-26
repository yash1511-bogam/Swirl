import SwiftUI
import TorrentEngine

struct PeersPart: View {
  @Environment(TorrentStore.self) private var store
  let torrent: TorrentSnapshot
  let peers: [PeerSnapshot]
  @State private var isAdding = false
  @State private var address = ""

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Text("\(peers.count) connected · \(peers.filter(\.isSeed).count) seeds").foregroundStyle(.secondary)
        Spacer()
        Button("Add Peer…") { isAdding = true }.disabled(!torrent.activity.isActive)
      }
      .font(.subheadline)
      .frame(minHeight: Metrics.touch)
      .padding(.horizontal, 4)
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
  }

  private func add() {
    let parts = address.trimmingCharacters(in: .whitespaces).split(separator: ":")
    guard parts.count >= 2, let port = UInt16(parts.last!) else { return Haptics.play(.failure) }
    let host = parts.dropLast().joined(separator: ":").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    let session = store.session, id = torrent.id
    Task { await session.addPeer(id, address: PeerAddress(host: host, port: port)) }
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

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        Button("Add Tracker", systemImage: "plus") { isAdding = true }
        Spacer()
        Button("Reannounce", systemImage: "arrow.clockwise") {
          store.reannounce([torrent.id])
        }
        .disabled(!torrent.activity.isActive)
      }
      .font(.subheadline)
      .frame(minHeight: Metrics.touch)
      .padding(.horizontal, 4)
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
  }

  private func row(_ tracker: TrackerStatus) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Circle().fill(color(tracker.state)).frame(width: 10, height: 10).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Text(URL(string: tracker.url)?.host ?? tracker.url).font(.subheadline.weight(.medium)).lineLimit(1)
          Spacer()
          Text("Tier \(tracker.tier + 1)").font(.caption).foregroundStyle(.tertiary)
        }
        Text(summary(tracker)).font(.caption).foregroundStyle(tracker.state == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).lineLimit(3)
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
      Button("Remove Tracker", systemImage: "trash", role: .destructive) {
        let session = store.session, id = torrent.id
        Task { await session.removeTracker(id, url: tracker.url) }
      }
    }
  }

  private func add() {
    let url = address.trimmingCharacters(in: .whitespaces)
    guard TrackerURL.isSupported(url) else {
      Haptics.play(.failure)
      return
    }
    let session = store.session, id = torrent.id
    Task { await session.addTracker(id, url: url) }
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
    switch t.state {
    case .notContacted: return String(localized: "Not contacted yet")
    case .updating: return String(localized: "Announcing…")
    case .disabled: return String(localized: "Disabled")
    case .failed: return t.message ?? String(localized: "Couldn’t reach the tracker")
    case .working:
      var parts: [String] = []
      if let s = t.seeders { parts.append(String(localized: "\(s) seeds")) }
      if let l = t.leechers { parts.append(String(localized: "\(l) leechers")) }
      parts.append(String(localized: "\(t.peersReceived) peers received"))
      if let r = t.responseTime { parts.append(String(localized: "\(Int(r * 1000)) ms")) }
      if let next = t.nextAnnounce, next > Date() { parts.append(String(localized: "next \(next.formatted(.relative(presentation: .named)))")) }
      return parts.joined(separator: " · ")
    }
  }
}
