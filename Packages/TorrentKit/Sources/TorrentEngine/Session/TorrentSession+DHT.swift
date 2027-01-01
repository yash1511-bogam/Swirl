import Foundation

/// The session's DHT: a node for IPv4 and one for IPv6 on the shared UDP sockets (`MainlineDHT`), what it keeps for its
/// next start, and when it only asks (BEP 43).
extension TorrentSession {
  static let dhtStateKey = "dht.state"
  /// Where earlier versions kept the addresses of the nodes they knew, without IDs. Still read, never written.
  static let earlierDHTNodesKey = "dht.nodes"

  /// The DHT runs on both shared UDP sockets while it's on. Turned off, it saves what it knows, for a quick start later.
  func arrangeDHT(_ config: SessionConfiguration) async {
    let v4 = network.multiplexer(.ipv4)
    let v6 = network.multiplexer(.ipv6)
    if config.dhtEnabled {
      if let dht = network.dht {
        await dht.showVersion(!config.privacy.lessToRecognize)
        await dht.attach(ipv4: v4, ipv6: v6)
      } else if v4 != nil || v6 != nil {
        let dht = MainlineDHT(routers: network.dhtRouters.withLock { $0 })
        await dht.showVersion(!config.privacy.lessToRecognize)
        await dht.setReadOnly(dhtIsReadOnlyNow())
        await dht.start(ipv4: v4, ipv6: v6, saved: await savedDHTState())
        _ = network.replaceDHT(dht)
      }
    } else if let dht = network.replaceDHT(nil) {
      await saveDHT(dht)
      await dht.stop()
    }
  }

  /// What the DHT knew at its last stop: nodes with their IDs for both kinds of address, or, from earlier versions, bare
  /// addresses, which the first search starts from.
  func savedDHTState() async -> DHTState? {
    if let data = try? await database.value(for: Self.dhtStateKey), let state = try? JSONDecoder().decode(DHTState.self, from: data) {
      return state
    }
    guard let data = try? await database.value(for: Self.earlierDHTNodesKey), let nodes = try? JSONDecoder().decode([PeerAddress].self, from: data)
    else { return nil }
    return DHTState(ipv4: DHTFamilyState(seeds: nodes.filter { !$0.isIPv6 }), ipv6: DHTFamilyState(seeds: nodes.filter(\.isIPv6)))
  }

  /// Keeps what the DHT knows for its next start. A DHT that knows no nodes leaves what was saved before.
  func saveDHT(_ dht: MainlineDHT, state: DHTState? = nil) async {
    let current: DHTState
    if let state { current = state } else { current = await dht.exportState() }
    guard !current.isEmpty, let data = try? JSONEncoder().encode(current) else { return }
    try? await database.setValue(data, for: Self.dhtStateKey)
  }

  /// Whether the DHT should only ask now (BEP 43): on mobile data, when the system is asked to save data, and in battery
  /// saving mode. Answering others costs data and keeps the radio awake, and nodes that only ask cost others nothing.
  func dhtIsReadOnlyNow() -> Bool {
    connectionFacts().isMobile || network.factory.monitor.current.isConstrained || isSavingPower
  }

  /// The system's battery saving mode, as the app says: Low Power Mode on Apple's systems, Battery Saver on Android.
  var isSavingPower: Bool { queue.device.isSavingPower ?? false }

  /// With every refresh: whether the DHT only asks, the outside address that the router knows, which the ID follows
  /// (BEP 42), and what it knows, saved every 15 minutes so that a crash costs little.
  func tendDHT() async {
    guard let dht = network.dht else { return }
    await dht.setReadOnly(dhtIsReadOnlyNow())
    if let outside = network.portMapper.status.outsideAddress { await dht.noteOutsideAddress(outside) }
    if let state = await dht.stateIfDue() { await saveDHT(dht, state: state) }
  }

  /// The DHT's nodes for each kind of address, and whether it only asks.
  func fillDHTStatistics(_ stats: inout SessionStatistics) async {
    guard let dht = network.dht else {
      stats.dhtNodes = 0
      stats.dhtNodesIPv4 = 0
      stats.dhtNodesIPv6 = 0
      stats.dhtReadOnly = false
      return
    }
    let counts = await dht.nodeCounts()
    stats.dhtNodesIPv4 = counts.ipv4
    stats.dhtNodesIPv6 = counts.ipv6
    stats.dhtNodes = counts.ipv4 + counts.ipv6
    stats.dhtReadOnly = dht.isReadOnly
  }
}
