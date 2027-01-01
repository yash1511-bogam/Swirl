import Foundation

/// What a transfer has of the DHT: its estimate of the swarm (BEP 33), and whether the torrent's own nodes were handed over.
struct TransferDHT: Sendable {
  var estimate: SwarmEstimate?
  var gaveNodes = false
}

/// How a transfer uses the DHT: searches on both kinds of address, its estimate of the swarm, the torrent's own nodes and
/// the nodes that peers name. Never for private torrents (BEP 27): the caller checks before a search, and these check too.
extension TorrentController {
  /// Asks the DHT for peers, on both kinds of address at once, and announces the transfer on each with the port that peers of
  /// that kind reach, `ports`: over IPv4 the router's while it forwards one, over IPv6 the local one, or the one the
  /// nodes see where that's right (`dhtImpliesPort(_:)`). Without ports, it only looks. Without counts from trackers, the DHT
  /// estimates the swarm (BEP 33) in the same search. A torrent's own nodes go to the DHT the first time.
  func searchDHT(_ dht: MainlineDHT, announcing ports: [AddressFamily: UInt16]) {
    guard !isPrivate else { return }
    let hash = infoHashes.wire
    // BEP 33's seed flag only with every piece: one that skipped files is a partial seed, and nodes would hand it out as a seed.
    let isSeed = hasEverything
    var announcements: [AddressFamily: DHTAnnouncement] = [:]
    for (family, port) in ports { announcements[family] = DHTAnnouncement(port: port, isSeed: isSeed, impliesPort: dhtImpliesPort(family)) }
    let announcing = announcements
    let wantsEstimate = swarm.seeders == nil && swarm.leechers == nil
    let nodes = dhtUse.gaveNodes ? [] : Array((trackersFromMetainfo?.dhtNodes ?? []).prefix(16))
    // A torrent from afar may only name nodes on the internet, as for its trackers (DHTNode+Internet.swift). One from before
    // that mark is known by its trackers from afar.
    let keepsToTheInternet = resume.internetOnlyNodes == true || resume.internetOnlyTrackers != nil
    dhtUse.gaveNodes = true
    Task { [weak self] in
      if !nodes.isEmpty { await dht.addTorrentNodes(nodes, keepingToTheInternet: keepsToTheInternet) }
      let estimate = await dht.search(infoHash: hash, announcing: announcing, scrape: wantsEstimate) { [weak self] found in
        await self?.addCandidates(found, source: .dht)
      }
      if wantsEstimate { await self?.dhtEstimated(estimate) }
    }
  }

  /// What the DHT counted. A search that counted nothing keeps the estimate from before: nodes come and go.
  func dhtEstimated(_ estimate: SwarmEstimate?) {
    guard let estimate else { return }
    dhtUse.estimate = estimate
    environment.stateChanged()
  }

  /// The estimate people see: only while trackers don't count the swarm themselves.
  var swarmEstimate: SwarmEstimate? {
    guard swarm.seeders == nil, swarm.leechers == nil else { return nil }
    return dhtUse.estimate
  }

  /// A peer says where its DHT node answers (BEP 5's PORT, over the kind of address of the connection, BEP 32). The DHT
  /// asks it whether it's there, and takes it in if it answers.
  func receivedDHTPort(_ port: UInt16, from address: PeerAddress) {
    guard port > 0, !isPrivate, environment.configuration().dhtEnabled, let dht = environment.dht else { return }
    let node = PeerAddress(host: address.host, port: port)
    Task { await dht.ping(node) }
  }

  /// A link's metadata says that its torrent is private: the peers that the DHT, peer exchange or the local network
  /// brought go, connected or not, and so do those still on their way from a search that began before (BEP 27).
  func leavePublicSwarm() {
    for (key, peer) in peers where peer.source.isPublicDiscovery { disconnect(key, reason: "private torrent") }
    // After disconnecting, which keeps where peers can be reached as candidates.
    candidates = candidates.filter { !$0.value.source.isPublicDiscovery }
  }
}

extension PeerSource {
  /// The ways of finding peers that a private torrent doesn't use: it only meets those its trackers name (BEP 27).
  var isPublicDiscovery: Bool { self == .dht || self == .pex || self == .lpd }
}
