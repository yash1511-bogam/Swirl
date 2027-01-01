#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import OSLog
import Synchronization

/// One of this device's networks that multicast goes out on: its interface's name and number, and for IPv4 its address
/// there, which is how IPv4 names an interface for multicast.
struct MulticastInterface: Sendable, Hashable {
  var name: String
  var index: UInt32
  var address: String?
}

/// Local Peer Discovery (BEP 14): finds peers for the same torrents on the local networks with multicast, over IPv4 and
/// IPv6 and on every network the device is in, so that transfers there run at local speed.
///
/// Announcements only count from local addresses, or from the networks this device is on: with a public IPv6 address, a
/// stranger could otherwise send one from anywhere.
final class LocalPeerDiscovery: Sendable {
  static let group = "239.192.152.143"
  /// BEP 14's group for IPv6.
  static let group6 = "ff15::efc0:988f"
  static let port: UInt16 = 6771
  static let largest = 2048
  /// Info hashes in one announcement, and taken from one.
  static let hashesPerMessage = 8
  static let hashesTaken = 32

  private let sockets: [AddressFamily: MulticastSocket]
  /// The interfaces each socket joined the group on.
  private let joined = Mutex<[AddressFamily: Set<MulticastInterface>]>([:])
  /// The networks this device is on (/24, /64), from which announcements count too.
  private let nearby: Locked<Set<NetworkKey>>
  private let cookie: String
  private let factory: NetworkFactory
  private let logger = Logger(subsystem: "Swirl", category: "LPD")

  /// The way the policy let its sockets be made.
  var route: NetworkDecision.Route { (sockets[.ipv4] ?? sockets[.ipv6])?.route ?? .direct }

  /// - Parameter onPeer: Called with an info hash (20 bytes) and the announcing peer.
  init(factory: NetworkFactory, onPeer: @escaping @Sendable (Data, PeerAddress) -> Void) throws {
    let cookie = Data.random(count: 6).hexString
    let nearby = Locked(Self.nearbyNetworks())
    let handler: @Sendable (Data, PeerAddress) -> Void = { data, from in
      guard LocalPeerDiscovery.isNearby(from, nearby.withLock { $0 }), let found = LocalPeerDiscovery.read(data, from: from, cookie: cookie) else { return }
      for hash in found.hashes { onPeer(hash, found.peer) }
    }
    var sockets: [AddressFamily: MulticastSocket] = [:]
    var joined: [AddressFamily: Set<MulticastInterface>] = [:]
    var failure: (any Error)?
    for family in AddressFamily.allCases {
      let interfaces = Self.interfaces(family, factory: factory)
      do {
        let socket = try factory.multicastSocket(
          group: Self.groupAddress(family), port: Self.port, traffic: .localDiscovery, joiningDefault: interfaces.isEmpty, handler: handler)
        let done = Set(interfaces.filter { socket.join($0) })
        // Joined nowhere: on that kind of address there's no network to call out on.
        guard interfaces.isEmpty || !done.isEmpty else {
          socket.close()
          continue
        }
        sockets[family] = socket
        joined[family] = done
      } catch {
        failure = error
      }
    }
    guard !sockets.isEmpty else { throw failure ?? UDPSocket.SocketError.system("IP_ADD_MEMBERSHIP", EADDRNOTAVAIL) }
    self.sockets = sockets
    self.nearby = nearby
    self.cookie = cookie
    self.factory = factory
    self.joined.withLock { $0 = joined }
  }

  static func groupAddress(_ family: AddressFamily) -> String { family == .ipv4 ? group : group6 }

  /// Joins the group on networks that came since, and notes again which networks this device is on. On networks that
  /// went away, the system has left the group by itself.
  func refreshInterfaces() {
    nearby.withLock { $0 = Self.nearbyNetworks() }
    for (family, socket) in sockets {
      let current = Set(Self.interfaces(family, factory: factory))
      guard !current.isEmpty else { continue }
      let before = joined.withLock { $0[family] ?? [] }
      let added = current.subtracting(before).filter { socket.join($0) }
      joined.withLock { $0[family] = before.intersection(current).union(added) }
    }
  }

  /// Announces info hashes (public torrents only) on every network, over both kinds of address.
  func announce(infoHashes: [Data], listenPort: UInt16) {
    let hashes = infoHashes.filter { $0.count == 20 }
    guard !hashes.isEmpty, listenPort > 0 else { return }
    let joined = self.joined.withLock { $0 }
    for (family, socket) in sockets {
      let destination = PeerAddress(host: Self.groupAddress(family), port: Self.port)
      let interfaces = joined[family] ?? []
      for start in stride(from: 0, to: hashes.count, by: Self.hashesPerMessage) {
        let message = Self.message(Array(hashes[start..<min(start + Self.hashesPerMessage, hashes.count)]), port: listenPort, cookie: cookie, family: family)
        if interfaces.isEmpty {
          socket.send(message, to: destination)
        } else {
          for interface in interfaces { socket.send(message, to: destination, via: interface) }
        }
      }
    }
  }

  func close() {
    for socket in sockets.values { socket.close() }
  }

  // MARK: Messages

  /// An announcement of BEP 14, with the group's address in its `Host` line.
  static func message(_ hashes: [Data], port: UInt16, cookie: String, family: AddressFamily) -> Data {
    let host = family == .ipv4 ? "\(group):\(Self.port)" : "[\(group6)]:\(Self.port)"
    var text = "BT-SEARCH * HTTP/1.1\r\nHost: \(host)\r\nPort: \(port)\r\n"
    for hash in hashes { text += "Infohash: \(hash.hexString)\r\n" }
    text += "cookie: \(cookie)\r\n\r\n\r\n"
    return Data(text.utf8)
  }

  /// What an announcement says, if it's one: its info hashes, and the peer at the sender's address with the port it
  /// names. This device's own, which some systems hand back, carry its cookie.
  static func read(_ data: Data, from sender: PeerAddress, cookie: String) -> (hashes: [Data], peer: PeerAddress)? {
    guard data.count <= largest, let text = String(data: data, encoding: .utf8), text.hasPrefix("BT-SEARCH") else { return nil }
    var port: UInt16?
    var hashes: [Data] = []
    var theirCookie: String?
    for line in text.components(separatedBy: "\r\n").prefix(64) {
      let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      guard parts.count == 2 else { continue }
      switch parts[0].lowercased() {
      case "port": port = UInt16(parts[1])
      case "infohash":
        if hashes.count < hashesTaken, let hash = Data(hexString: parts[1]), hash.count == 20, !hashes.contains(hash) { hashes.append(hash) }
      case "cookie": theirCookie = parts[1]
      default: break
      }
    }
    guard theirCookie != cookie, let port, port > 0, !hashes.isEmpty else { return nil }
    let peer = PeerAddress(host: sender.host, port: port)
    guard peer.isValidPeer else { return nil }
    return (hashes, peer)
  }

  // MARK: Networks

  /// Whether an announcement may come from `sender`: a local address, or one on a network this device is on.
  static func isNearby(_ sender: PeerAddress, _ networks: Set<NetworkKey>) -> Bool {
    if sender.isLocalNetwork { return true }
    guard let network = NetworkKey(sender.host) else { return false }
    return networks.contains(network)
  }

  /// The networks of this device's public addresses, such as its IPv6 ones.
  static func nearbyNetworks() -> Set<NetworkKey> { Set(LocalAddresses.all().compactMap { NetworkKey($0.host) }) }

  /// The interfaces to call out on for one kind of address: those that are up and take multicast, without loopback and the
  /// ends of tunnels, and only the one the policy keeps traffic to, if it keeps it to one. None where the policy doesn't
  /// let Local Peer Discovery go.
  static func interfaces(_ family: AddressFamily, factory: NetworkFactory) -> [MulticastInterface] {
    let request = NetworkRequest(traffic: .localDiscovery, direction: .listening, transport: .udp, target: .port(port, family), isPrivate: nil)
    let only: String?
    switch factory.decide(request) {
    case .direct: only = nil
    case .bound(let interface): only = interface.name
    case .proxied, .refused, .wait: return []
    }
    return systemInterfaces(family).filter { only == nil || $0.name == only }
  }

  static func systemInterfaces(_ family: AddressFamily) -> [MulticastInterface] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    // IFF_UP, IFF_LOOPBACK and IFF_POINTOPOINT have these values everywhere; IFF_MULTICAST doesn't.
    let up: UInt32 = 0x1, loopback: UInt32 = 0x8, pointToPoint: UInt32 = 0x10
    #if os(Android) || os(Linux)
    let multicast: UInt32 = 0x1000
    #else
    let multicast: UInt32 = 0x8000
    #endif
    var found: [String: MulticastInterface] = [:]
    var cursor = list
    while let entry = cursor, found.count < 32 {
      cursor = entry.pointee.ifa_next
      let flags = UInt32(entry.pointee.ifa_flags)
      guard flags & up != 0, flags & multicast != 0, flags & (loopback | pointToPoint) == 0, let raw = entry.pointee.ifa_addr,
        let rawName = entry.pointee.ifa_name, let address = PeerAddress(socketAddress: raw), address.family == family
      else { continue }
      let name = String(cString: rawName)
      guard found[name] == nil else { continue }
      let index = if_nametoindex(name)
      guard index != 0 else { continue }
      found[name] = MulticastInterface(name: name, index: UInt32(index), address: family == .ipv4 ? address.host : nil)
    }
    return found.values.sorted { $0.index < $1.index }
  }
}
