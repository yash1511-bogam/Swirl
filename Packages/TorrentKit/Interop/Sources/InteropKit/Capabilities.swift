import Foundation

/// Where Swirl's engine runs.
public enum Placement: String, Sendable, Codable, CaseIterable {
  /// In a process on this Mac. It reaches the network only through the gateway container, which relays its connections, so
  /// addresses that it learns inside the network (from trackers, the DHT or peer exchange) lead nowhere.
  case host
  /// In a container of the network, with addresses of its own there. Needs the engine on Linux.
  case network
}

/// Why a cell isn't run, written down so that the table says it.
public struct Skip: Sendable, Codable, Hashable {
  public enum Kind: String, Sendable, Codable {
    /// The other client can't do it.
    case unsupported
    /// Swirl can't do it yet; `item` names the planned work that brings it.
    case notYet = "not-yet"
    /// Swirl's engine has to run inside the network for it.
    case placement
    /// The test network has no place for it: a copy of the client where the cell needs one, such as behind a router.
    case network
  }

  public var kind: Kind
  public var reason: String
  public var item: String?

  public init(_ kind: Kind, _ reason: String, item: String? = nil) {
    self.kind = kind
    self.reason = reason
    self.item = item
  }
}

/// What each side can do. Check the clients' rows when their pinned versions change.
public enum Capabilities {
  public struct Client: Sendable {
    public var formats: Set<TorrentFormat>
    public var transports: Set<Transport>
    public var discoveries: Set<Discovery>
    public var ipv6 = true
    /// Whether its DHT works over IPv6 too (BEP 32).
    public var dhtOverIPv6 = true
    /// Whether it can be told to connect to an address.
    public var connectsOnRequest: Bool
    /// What "off" means there, when it can't refuse encryption altogether.
    public var plainestMode: String?
    /// Whether it takes only the files that a magnet link names (BEP 53).
    public var selectsFromLinks = false
    /// Whether it takes a magnet link with a v2 hash alone (BEP 52's `urn:btmh`).
    public var takesV2Links = true
  }

  public static func client(_ kind: ClientKind) -> Client {
    switch kind {
    case .qbittorrent, .deluge:
      // Both are libtorrent 2.0. Deluge reads the hash of a link itself, and only a v1 one (`urn:btih`).
      Client(
        formats: Set(TorrentFormat.allCases), transports: [.tcp, .utp], discoveries: Set(Discovery.allCases), connectsOnRequest: true,
        selectsFromLinks: true, takesV2Links: kind == .qbittorrent)
    case .transmission:
      Client(
        formats: [.v1, .hybrid], transports: [.tcp, .utp],
        discoveries: [.direct, .tracker, .udpTracker, .dht, .pex, .lpd, .webSeed, .privateTracker], connectsOnRequest: false,
        plainestMode: "tolerated: it prefers plain connections but accepts encrypted ones")
    case .rtorrent:
      Client(
        formats: [.v1, .hybrid], transports: [.tcp], discoveries: [.direct, .tracker, .udpTracker, .dht, .pex, .privateTracker],
        dhtOverIPv6: false, connectsOnRequest: false)
    case .biglybt:
      Client(
        formats: Set(TorrentFormat.allCases), transports: [.tcp, .utp],
        discoveries: [.direct, .tracker, .udpTracker, .dht, .pex, .webSeed, .privateTracker], connectsOnRequest: false)
    case .aria2:
      Client(
        formats: [.v1, .hybrid], transports: [.tcp], discoveries: [.direct, .tracker, .udpTracker, .dht, .pex, .lpd, .webSeed, .privateTracker],
        connectsOnRequest: false, plainestMode: "its default: it accepts plain connections and encrypted ones")
    }
  }

  /// What Swirl's engine can't do yet. Whoever builds one of these items removes its line.
  public static let swirlLacks: [(test: @Sendable (Cell) -> Bool, skip: Skip)] = []

  /// Why a cell can't be run, or nil if it can.
  public static func skip(_ cell: Cell, placement: Placement) -> Skip? {
    let other = client(cell.client)
    if !other.formats.contains(cell.format) {
      return Skip(.unsupported, "\(cell.client.displayName) doesn't support BitTorrent \(cell.format.rawValue) torrents.")
    }
    if !other.transports.contains(cell.transport) {
      return Skip(.unsupported, "\(cell.client.displayName) has no uTP.")
    }
    if !other.discoveries.contains(cell.discovery) {
      return Skip(.unsupported, "\(cell.client.displayName) doesn't support \(discoveryName(cell.discovery)).")
    }
    if cell.family == .v6, !other.ipv6 { return Skip(.unsupported, "\(cell.client.displayName) has no IPv6.") }
    if cell.family == .v6, cell.discovery == .dht, !other.dhtOverIPv6 {
      return Skip(.unsupported, "\(cell.client.displayName)'s DHT is IPv4 only.")
    }
    if cell.start == .magnetPart, !other.selectsFromLinks {
      return Skip(.unsupported, "\(cell.client.displayName) doesn't take only the files that a magnet link names (BEP 53).")
    }
    // Only the receiver gets the link: when Swirl receives, the other client seeds from the torrent file.
    if cell.format == .v2, cell.start != .torrentFile, cell.direction == .swirlSends, !other.takesV2Links {
      return Skip(.unsupported, "\(cell.client.displayName) takes magnet links with a v1 hash only.")
    }
    if let lack = swirlLacks.first(where: { $0.test(cell) }) { return lack.skip }
    if placement == .host, let proxy = cell.proxy {
      switch proxy {
      case .stopped:
        return Skip(
          .placement,
          "Swirl on the Mac has no way into the network but the gateway, so a stopped proxy proves nothing there. It needs Swirl inside the network, where going around the proxy would work.")
      case .https:
        return Skip(
          .placement,
          "On the Mac, the system checks the HTTPS proxy's certificate, and it doesn't trust the network's own test authority. Inside the network, Swirl checks it itself, with that authority.")
      case .socks5, .http: break
      }
    }
    if placement == .host {
      switch cell.discovery {
      case .dht, .pex, .lpd, .holepunch:
        return Skip(
          .placement,
          "Swirl runs on the Mac, outside the network, and can't reach the addresses that \(discoveryName(cell.discovery)) finds. It needs Swirl inside the network.")
      case .direct, .tracker, .udpTracker, .webSeed, .privateTracker:
        break
      }
    }
    // Inside the network, both sides are behind routers that let nothing in, so that only the helper's introduction brings
    // them together: Swirl behind router1, and the other client's copy behind router2 (Addresses.home), where only
    // qBittorrent has one, as qbittorrent-home.
    if cell.discovery == .holepunch, placement == .network, Addresses.home(cell.client) == nil {
      return Skip(
        .network,
        "Holepunching needs a copy of \(cell.client.displayName) behind the network's second router, and only qBittorrent has one there.")
    }
    return nil
  }

  static func discoveryName(_ discovery: Discovery) -> String {
    switch discovery {
    case .direct: "direct connections"
    case .tracker: "HTTP trackers"
    case .udpTracker: "UDP trackers"
    case .dht: "the DHT"
    case .pex: "peer exchange"
    case .lpd: "Local Peer Discovery"
    case .webSeed: "web seeds"
    case .holepunch: "holepunching"
    case .privateTracker: "a private torrent's tracker"
    }
  }
}
