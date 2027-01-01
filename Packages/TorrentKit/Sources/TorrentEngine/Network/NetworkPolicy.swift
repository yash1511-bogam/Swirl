import Foundation
import Network

/// The two kinds of address. Each has sockets of its own, so that one can work while the other can't.
public enum AddressFamily: String, Sendable, Hashable, Codable, CaseIterable {
  case ipv4, ipv6
}

extension PeerAddress {
  public var family: AddressFamily { isIPv6 ? .ipv6 : .ipv4 }
}

/// One of this device's network interfaces, such as Wi-Fi, mobile data or a VPN's tunnel.
public struct NetworkInterface: Sendable, Hashable, Codable, CustomStringConvertible {
  public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
    case wifi, cellular, wired, loopback
    /// Anything else, VPNs among them: Apple's systems don't say which ones are VPNs.
    case other
  }

  /// What the system calls it, such as `en0` or `utun3`. Two interfaces never have the same name at the same time.
  public var name: String
  /// The system's number for it, which a socket is bound with.
  public var index: Int
  public var kind: Kind

  public init(name: String, index: Int, kind: Kind) {
    self.name = name
    self.index = index
    self.kind = kind
  }

  public var description: String { name }
}

/// What wants to use the network. `NetworkFactory` asks its policy about each one before anything connects, listens, looks a
/// name up or sends, and about everything that arrives.
struct NetworkRequest: Sendable, Hashable, CustomStringConvertible {
  /// Whom the traffic is for.
  enum Traffic: String, Sendable, Hashable, CaseIterable {
    /// Connections to and from peers, by TCP or uTP.
    case peer
    case dht
    /// UDP trackers, and HTTP trackers over each kind of address by itself (TrackerHTTP.swift). Otherwise those load
    /// through `LimitedLoader`.
    case tracker
    /// Local Peer Discovery's multicast.
    case localDiscovery
    /// Asking the router to open the listening port (PCP, NAT-PMP, UPnP). It only ever goes to a router on the local network.
    case portMapping
  }

  enum Direction: String, Sendable, Hashable {
    /// Connecting, sending or looking a name up.
    case outgoing
    /// Someone connected, or sent something.
    case incoming
    /// Waiting for others on a port of this device.
    case listening
  }

  enum Transport: String, Sendable, Hashable {
    case tcp, udp
  }

  enum Target: Sendable, Hashable, CustomStringConvertible {
    /// A numeric address: a peer, a DHT node, a tracker that was looked up, a multicast group.
    case address(PeerAddress)
    /// A name that's still to be looked up.
    case name(String, port: UInt16)
    /// A port of this device, for one kind of address, or for both if nil.
    case port(UInt16, AddressFamily?)

    var description: String {
      switch self {
      case .address(let address): address.description
      case .name(let name, let port): "\(name):\(port)"
      case .port(let port, let family): "port \(port)" + (family.map { " \($0.rawValue)" } ?? "")
      }
    }
  }

  var traffic: Traffic
  var direction: Direction
  var transport: Transport
  var target: Target
  /// Whether it's for a private torrent (BEP 27). Nil when it's for no torrent in particular, or that isn't known yet.
  var isPrivate: Bool?

  var description: String { "\(traffic.rawValue) \(direction.rawValue) \(transport.rawValue) \(target)" }
}

/// Makes connections to peers that don't go straight there, such as through a proxy.
protocol PeerChannelMaker: Sendable {
  /// The same for two makers that make the same connections, such as a proxy's address with its user name, so that a
  /// connection is only closed when the way it went changed.
  var identity: String { get }
  /// A connection that isn't open yet. `PeerChannel.open(timeout:)` opens it.
  func channel(to address: PeerAddress, for request: NetworkRequest) throws -> any PeerChannel
  /// A way for datagrams through the same place, such as a SOCKS5 proxy's UDP. `receive` hears what comes back, with
  /// whom it came from. Throws when this way carries none, and then they don't go at all.
  func datagrams(receive: @escaping @Sendable (Data, PeerAddress) -> Void) async throws -> any DatagramRelay
}

extension PeerChannelMaker {
  func datagrams(receive: @escaping @Sendable (Data, PeerAddress) -> Void) async throws -> any DatagramRelay {
    throw NetworkRefusal.unsupported
  }
}

/// Datagrams that go through someone else, such as a SOCKS5 proxy, which also looks up the names they're sent to.
protocol DatagramRelay: AnyObject, Sendable {
  /// Hands a datagram on. False when it can't go: too large, or the way is closed.
  func send(_ data: Data, to address: PeerAddress) -> Bool
  /// False once the way closed, such as when the proxy hung up.
  var isOpen: Bool { get }
  func close()
}

/// Which way something may go.
enum NetworkDecision: Sendable {
  /// Straight there, the way the system chooses.
  case direct
  /// Only through this interface, such as a VPN's. If it isn't there, nothing goes.
  case bound(NetworkInterface)
  /// Through someone else, who makes the connection and looks names up. Datagrams go this way when it carries them, as a
  /// SOCKS5 proxy's UDP does. Listeners never do.
  case proxied(any PeerChannelMaker)
  /// Not at all, and why, in words people can read.
  case refused(String)
  /// Not yet: the policy isn't ready. It says when it changed, and then it's asked again.
  case wait

  /// What can be compared: a connection, listener or socket is made again when the way it was made isn't the one anymore.
  enum Route: Sendable, Hashable {
    case direct
    case bound(NetworkInterface)
    case proxied(String)
    case refused
    case waiting
  }

  var route: Route {
    switch self {
    case .direct: .direct
    case .bound(let interface): .bound(interface)
    case .proxied(let maker): .proxied(maker.identity)
    case .refused: .refused
    case .wait: .waiting
    }
  }
}

/// Decides which way traffic takes. Routes, proxies, interfaces and blocklists are policies.
///
/// It's asked about every connection, listener, socket, name and datagram, so an answer has to come at once: whatever it
/// depends on is known before it's asked. Something it hasn't decided yet is `wait`, never `direct` "just this once".
protocol NetworkPolicy: Sendable {
  func decide(_ request: NetworkRequest) -> NetworkDecision
  /// Called once, when a factory starts to use this policy. The policy calls `changed` whenever an answer it gave could be
  /// different now. The factory then asks again about everything that's open, closes what may not stay, and wakes whoever waits.
  func watch(_ changed: @escaping @Sendable () -> Void)
  /// The system's interface that a `bound` answer means, which sockets are bound with. Nil leaves it to the factory's monitor.
  func systemInterface(for interface: NetworkInterface) -> NWInterface?
  /// The addresses of a name, looked up the way this policy says for `request`: with the system's name service when it's
  /// `direct`, with only the interface's name servers when it's `bound`. Throws `NetworkRefusal.namesAtProxy` when a
  /// proxy looks names up, and `unsupported` when the policy has no way to look it up.
  func lookUp(_ name: String, for request: NetworkRequest, timeout: Duration) async throws -> [PeerAddress]
}

extension NetworkPolicy {
  func watch(_ changed: @escaping @Sendable () -> Void) {}
}

/// Everything straight there, as it always was.
struct OpenNetworkPolicy: NetworkPolicy {
  func decide(_ request: NetworkRequest) -> NetworkDecision { .direct }
}

/// Why the network wasn't used.
enum NetworkRefusal: Error, LocalizedError, Sendable, Equatable {
  /// The policy said no.
  case refused(String)
  /// The policy said not yet, and it didn't change in time.
  case waiting
  /// The interface the policy asks for isn't there.
  case missingInterface(String)
  /// It can't go the way the policy asks for, such as datagrams through a proxy that only takes connections.
  case unsupported
  /// The proxy looks names up, so that they don't leave this device: whoever wants to reach a name hands it the name.
  case namesAtProxy

  var errorDescription: String? {
    switch self {
    case .refused(let why): why
    case .waiting: String(localized: "Waiting until the network may be used.")
    case .missingInterface(let name): String(localized: "The network “\(name)” isn’t there.")
    case .unsupported: String(localized: "This can’t go the way the network settings ask for.")
    case .namesAtProxy: String(localized: "The proxy looks this name up, so it isn’t looked up on this device.")
    }
  }
}
