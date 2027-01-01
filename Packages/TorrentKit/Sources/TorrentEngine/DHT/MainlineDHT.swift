import Foundation
import Synchronization

/// How many seeds and other peers the DHT counts for a torrent (BEP 33), roughly: from the bloom filters of the nodes that
/// keep its peers, on both kinds of address. Only for torrents whose trackers don't count them.
public struct SwarmEstimate: Sendable, Hashable, Codable {
  public var seeds: Int
  public var peers: Int

  public init(seeds: Int, peers: Int) {
    self.seeds = seeds
    self.peers = peers
  }
}

/// What the DHT keeps for its next start, for both kinds of address.
struct DHTState: Sendable, Codable, Hashable {
  var ipv4: DHTFamilyState?
  var ipv6: DHTFamilyState?

  func family(_ family: AddressFamily) -> DHTFamilyState? { family == .ipv4 ? ipv4 : ipv6 }

  /// Whether it knows no node at all, which is no reason to replace what was saved before.
  var isEmpty: Bool { [ipv4, ipv6].allSatisfy { ($0?.nodes.isEmpty ?? true) && ($0?.seeds.isEmpty ?? true) } }
}

/// The Mainline DHT on both kinds of address (BEP 32): a node for IPv4 and one for IPv6, each with its own table, its own
/// ID (BEP 42 and 45: one for each address it's used from) and the shared UDP socket of its kind.
///
/// They tell each other about nodes when a question wants the other kind (`want`), and while they fill their tables.
/// Searches run on both at once and hand over peers as either finds them, so the faster one wins; each announces for its
/// own kind of address, with tokens of its own. Through a proxy, one relay carries both, and each node hears what comes
/// from its own kind of address.
actor MainlineDHT {
  let ipv4: DHTNode
  let ipv6: DHTNode
  let clock: DHTClock
  private var links: [AddressFamily: any DHTLink] = [:]
  private let readOnly = Mutex(false)
  private var lastSave: Duration
  private var routerAddress: String?
  /// The DHT's state is saved this often while it runs, so that a crash costs little.
  static let saveInterval: Duration = .seconds(15 * 60)

  init(routers: [(String, UInt16)] = DHTNode.bootstrapHosts, clock: DHTClock = .continuous) {
    ipv4 = DHTNode(family: .ipv4, routers: routers, clock: clock)
    ipv6 = DHTNode(family: .ipv6, routers: routers, clock: clock)
    self.clock = clock
    lastSave = clock.now()
  }

  func node(_ family: AddressFamily) -> DHTNode { family == .ipv4 ? ipv4 : ipv6 }

  /// Whether the DHT only asks now, and answers no one (BEP 43).
  nonisolated var isReadOnly: Bool { readOnly.withLock { $0 } }

  // MARK: Starting and stopping

  /// Starts both nodes from what they knew before, on the sockets there are; one without a socket waits for one.
  func start(ipv4 v4: (any DHTLink)?, ipv6 v6: (any DHTLink)?, saved: DHTState?) async {
    await ipv4.setSibling(ipv6)
    await ipv6.setSibling(ipv4)
    let readOnly = isReadOnly
    await ipv4.setReadOnly(readOnly)
    await ipv6.setReadOnly(readOnly)
    links = Self.links(v4, v6)
    register()
    await ipv4.start(on: v4, saved: saved?.ipv4, receivesItself: false)
    await ipv6.start(on: v6, saved: saved?.ipv6, receivesItself: false)
  }

  /// Uses these sockets from now on, nil where there's none of that kind now, such as while the port changes.
  func attach(ipv4 v4: (any DHTLink)?, ipv6 v6: (any DHTLink)?) async {
    let new = Self.links(v4, v6)
    // Sockets that neither node uses anymore stop handing messages over.
    for old in links.values where !new.values.contains(where: { $0 === old }) { old.receiveDHT(nil) }
    links = new
    register()
    await ipv4.move(to: v4, receivesItself: false)
    await ipv6.move(to: v6, receivesItself: false)
  }

  /// The socket of one kind isn't there anymore.
  func detach(_ family: AddressFamily) async {
    await attach(ipv4: family == .ipv4 ? nil : links[.ipv4], ipv6: family == .ipv6 ? nil : links[.ipv6])
  }

  func stop() async {
    for link in links.values { link.receiveDHT(nil) }
    links = [:]
    await ipv4.stop()
    await ipv6.stop()
    await ipv4.setSibling(nil)
    await ipv6.setSibling(nil)
  }

  private static func links(_ v4: (any DHTLink)?, _ v6: (any DHTLink)?) -> [AddressFamily: any DHTLink] {
    var links: [AddressFamily: any DHTLink] = [:]
    if let v4 { links[.ipv4] = v4 }
    if let v6 { links[.ipv6] = v6 }
    return links
  }

  /// Each socket hands what arrives to the node of the sender's kind of address. A socket of one kind only hears that
  /// kind; a proxy's relay hears both.
  private func register() {
    let (v4, v6) = (ipv4, ipv6)
    var done = Set<ObjectIdentifier>()
    for link in links.values where done.insert(ObjectIdentifier(link)).inserted {
      link.receiveDHT { data, from in (from.isIPv6 ? v6 : v4).deliver(data, from: from) }
    }
  }

  // MARK: Settings

  func showVersion(_ shows: Bool) async {
    await ipv4.showVersion(shows)
    await ipv6.showVersion(shows)
  }

  /// BEP 43: only asks, and answers no one, such as on mobile data.
  func setReadOnly(_ value: Bool) async {
    let changed = readOnly.withLock { current -> Bool in
      defer { current = value }
      return current != value
    }
    guard changed else { return }
    await ipv4.setReadOnly(value)
    await ipv6.setReadOnly(value)
  }

  /// This device has other addresses now: both nodes ask around from them.
  func networkChanged() async {
    await ipv4.networkChanged()
    await ipv6.networkChanged()
  }

  /// The router says where this device is seen from outside, which the IPv4 node's ID follows (BEP 42).
  func noteOutsideAddress(_ host: String) async {
    // A provider's shared address (RFC 6598) is only the router's way out, not where others see this device.
    if let bytes = IPv4Bytes(host), Gateways.isSharedIPv4(bytes) { return }
    guard host != routerAddress else { return }
    routerAddress = host
    await node(PeerAddress(host: host, port: 1).family).follow(outsideAddress: host)
  }

  // MARK: Searching

  /// Finds peers for a torrent on both kinds of address at once, and hands them over as either finds them. Each node
  /// announces for its own kind with what `announcements` has for that kind, if anything: the port that peers of that kind
  /// reach this device on, which over IPv4 can be the router's, or with `impliesPort` the port its packets come from.
  /// With `scrape`, it also returns the DHT's estimate of the swarm (BEP 33): the union of what the nodes nearest to the
  /// torrent keep, on both.
  func search(
    infoHash: Data, announcing announcements: [AddressFamily: DHTAnnouncement] = [:], scrape: Bool = false,
    found: @escaping @Sendable ([PeerAddress]) async -> Void
  ) async -> SwarmEstimate? {
    let parts = AddressFamily.allCases.filter { links[$0] != nil }.map { (node: node($0), announcement: announcements[$0]) }
    guard !parts.isEmpty else { return nil }
    let lookups = await withTaskGroup(of: DHTLookup.self) { group in
      for part in parts {
        group.addTask { await part.node.search(infoHash, announce: part.announcement, scrape: scrape, found: found) }
      }
      return await group.reduce(into: [DHTLookup]()) { $0.append($1) }
    }
    guard scrape else { return nil }
    var seeds = BloomFilter()
    var downloaders = BloomFilter()
    var counted = false
    for lookup in lookups {
      if let filter = lookup.seeds {
        seeds.formUnion(filter)
        counted = true
      }
      if let filter = lookup.downloaders {
        downloaders.formUnion(filter)
        counted = true
      }
    }
    guard counted, let seedCount = seeds.count, let peerCount = downloaders.count else { return nil }
    return SwarmEstimate(seeds: seedCount, peers: peerCount)
  }

  /// A peer's DHT node, from its PORT message: the node of its kind of address asks it whether it's there.
  func ping(_ address: PeerAddress) async {
    await node(address.family).ping(address)
  }

  /// A torrent's own nodes, which may be names: each node looks them up for its kind of address.
  func addTorrentNodes(_ nodes: [(host: String, port: UInt16)]) async {
    for family in AddressFamily.allCases where links[family] != nil { await node(family).addNodes(nodes) }
  }

  // MARK: Reading and saving

  func nodeCounts() async -> (ipv4: Int, ipv6: Int) { (await ipv4.nodeCount, await ipv6.nodeCount) }

  var nodeCount: Int {
    get async { await ipv4.nodeCount + ipv6.nodeCount }
  }

  func exportState() async -> DHTState { DHTState(ipv4: await ipv4.exportState(), ipv6: await ipv6.exportState()) }

  /// What to save, if it's time again.
  func stateIfDue() async -> DHTState? {
    let now = clock.now()
    guard now - lastSave >= Self.saveInterval else { return nil }
    lastSave = now
    return await exportState()
  }
}
