import Foundation

/// A host and a port, as Swirl is told to connect to them.
public struct PeerEndpoint: Sendable, Hashable {
  public var host: String
  public var port: UInt16

  public init(host: String, port: UInt16) {
    self.host = host
    self.port = port
  }
}

/// The fixed addresses and ports of the network, as in Network/compose.yaml and Network/gateway.json. A test reads both
/// files and checks that they say the same.
public enum Addresses {
  public static let gatewayV4 = "10.66.0.2"
  public static let gatewayV6 = "fd66::2"
  public static let trackerV4 = "10.66.0.20"
  public static let trackerV6 = "fd66::21"
  public static let webSeedV4 = "10.66.0.26"
  public static let webSeedV6 = "fd66::26"
  public static let trackerPort: UInt16 = 6969
  public static let peerPort: UInt16 = 6881
  /// The gateway's own interface, on this computer's loopback.
  public static let controlPort: UInt16 = 47000
  /// Published ports of the gateway that lead to the trackers and the web server.
  public static let doorTrackerV4: UInt16 = 47010
  public static let doorTrackerV6: UInt16 = 47011
  public static let doorWebSeed: UInt16 = 47012
  /// The published range ends here: lanes have to fit below it.
  public static let lastDoorPort: UInt16 = 47063

  public struct Client: Sendable, Hashable {
    public var v4: String
    public var v6: String
    /// The interface's port inside the network.
    public var apiPort: UInt16
    /// The gateway's published port that leads to it.
    public var doorAPIPort: UInt16
  }

  public static func client(_ kind: ClientKind) -> Client {
    switch kind {
    case .qbittorrent: Client(v4: "10.66.0.11", v6: "fd66::11", apiPort: 8080, doorAPIPort: 47001)
    case .transmission: Client(v4: "10.66.0.12", v6: "fd66::12", apiPort: 9091, doorAPIPort: 47002)
    case .deluge: Client(v4: "10.66.0.13", v6: "fd66::13", apiPort: 8112, doorAPIPort: 47003)
    case .rtorrent: Client(v4: "10.66.0.14", v6: "fd66::14", apiPort: 5000, doorAPIPort: 47004)
    case .biglybt: Client(v4: "10.66.0.15", v6: "fd66::15", apiPort: 9091, doorAPIPort: 47005)
    case .aria2: Client(v4: "10.66.0.16", v6: "fd66::16", apiPort: 6800, doorAPIPort: 47006)
    }
  }

  /// A second qBittorrent that only introduces peers to each other, for peer exchange. It has no data, and hardly any
  /// bandwidth, so the data has to come from the other side.
  public static let helper = Client(v4: "10.66.0.17", v6: "fd66::17", apiPort: 8080, doorAPIPort: 47007)

  /// The compose service, and its line shaper's.
  public static func service(_ kind: ClientKind) -> String { kind.rawValue }
  public static func linkService(_ kind: ClientKind) -> String { "link-\(kind.rawValue)" }

  /// Each client is a lane, and cells of different lanes run at the same time.
  public static func lane(_ kind: ClientKind) -> Int { ClientKind.allCases.firstIndex(of: kind)! }

  /// The gateway's ports of a lane: the way to the client's peer port over IPv4 and over IPv6.
  public static func lanePorts(_ lane: Int) -> (v4: UInt16, v6: UInt16) {
    let first = UInt16(47020 + lane * 4)
    return (first, first + 1)
  }

  /// Swirl's listening port in a lane, which is also its face's port on the gateway.
  public static func swirlPort(_ lane: Int) -> UInt16 { UInt16(46000 + lane) }

  /// Swirl's own addresses in a lane, once it runs inside the network.
  public static func swirlInside(_ lane: Int) -> (v4: String, v6: String) { ("10.66.0.\(30 + lane)", "fd66::\(30 + lane)") }

  /// The home routers (profile "routers"): their address in the interop network, and in the home network behind them.
  public static let router1WAN = "10.66.0.41"
  public static let router1LAN = "10.67.1.1"
  public static let router2WAN = "10.66.0.42"
  public static let router2LAN = "10.67.2.1"

  /// Swirl's address in a lane behind the first router, for holepunching.
  public static func swirlBehindRouter(_ lane: Int) -> String { "10.67.1.\(30 + lane)" }

  /// The copy of a client behind the second router, where there is one: only qBittorrent has one. It has no IPv6, as the
  /// home networks don't; peers see it at the router's address.
  public static func home(_ kind: ClientKind) -> Client? {
    kind == .qbittorrent ? Client(v4: "10.67.2.11", v6: "", apiPort: 8080, doorAPIPort: 47008) : nil
  }

  /// The compose services of that copy and its line shaper.
  public static func homeService(_ kind: ClientKind) -> String { "\(kind.rawValue)-home" }

  /// An address in the interop network that nobody has: the clients' default route leads there, and so nowhere.
  public static let nowhereV4 = "10.66.0.254"
  public static let nowhereV6 = "fd66::fffe"

  /// A proxy of the network (profile "proxy"), with the gateway's published port that leads to it for Swirl on the Mac.
  public struct Proxy: Sendable, Hashable {
    /// Its compose service.
    public var service: String
    /// `ProxyServer.Kind`'s name: socks5, http or https.
    public var kind: String
    public var v4: String
    public var v6: String
    public var port: UInt16
    public var doorPort: UInt16
    /// Whether it wants `proxyLogin`.
    public var signsIn: Bool
  }

  /// Dante for SOCKS5, tinyproxy for HTTP CONNECT and Squid for HTTPS. A stopped proxy is the SOCKS5 one, stopped.
  public static func proxy(_ choice: ProxyChoice) -> Proxy {
    switch choice {
    case .socks5, .stopped: Proxy(service: "socks", kind: "socks5", v4: "10.66.0.27", v6: "fd66::27", port: 1080, doorPort: 47014, signsIn: true)
    case .http: Proxy(service: "webproxy", kind: "http", v4: "10.66.0.28", v6: "fd66::28", port: 8888, doorPort: 47015, signsIn: true)
    case .https: Proxy(service: "httpsproxy", kind: "https", v4: "10.66.0.29", v6: "fd66::29", port: 3129, doorPort: 47016, signsIn: false)
    }
  }

  /// The name and password of the proxies that want one (images/socks, images/webproxy).
  public static let proxyLogin = (username: "interop", password: "interop")
  /// Where the HTTPS proxy leaves its test authority's certificate, in the work folder (images/httpsproxy/start.sh).
  public static let proxyAuthority = "proxy-authority/ca.pem"
}
