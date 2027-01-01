#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation
import Network

/// A router that may be asked to open the port: the one of the network that's really in use, or the VPN's server inside its tunnel.
struct RouterChoice: Sendable, Hashable {
  /// The router's IPv4 address on this network.
  var address: String
  /// This device's IPv4 address toward it, which the router forwards to.
  var localAddress: String
  /// The interface it's reached through, as the system names it.
  var interface: NetworkInterface?
  /// The IPv6 router, link-local with its interface after a `%`, and this device's IPv6 address that others see.
  var ipv6Router: String?
  var ipv6Address: String?
  /// It's the VPN's server inside the tunnel, not a router at home.
  var isInsideVPN = false

  /// What a port that worked is remembered by: another router, or another address of this device, is another network.
  var key: String { "\(address)/\(localAddress)" }
}

/// Finds the router to ask, and never one outside the local network.
enum Gateways {
  /// The router of the network in use. `wanted` is the interface the policy binds to, if any, and `system` the system's own
  /// description of it, which the socket that finds this device's address is bound with. Nil if there's no router that may be asked.
  static func router(in state: NetworkState, through wanted: NetworkInterface?, system: NWInterface?) -> RouterChoice? {
    let used = wanted ?? state.interfaces.first
    // Traffic that's kept to one interface takes that network's router, never another's. The path's routers are those of the
    // network the system prefers.
    let isPreferred = wanted == nil || wanted?.name == state.interfaces.first?.name
    var candidates: [String] = []
    #if canImport(Darwin)
    // Several networks can have a default route, such as Ethernet and Wi-Fi. The one the system sends traffic through is
    // the one that isn't scoped to its interface, or the interface the system prefers.
    let routes = SystemRoutes.defaultRoutes(.ipv4)
    let ordered =
      routes.filter { $0.interfaceIndex == used?.index }
      + (wanted == nil ? routes.filter { !$0.isScoped && $0.interfaceIndex != used?.index } + routes.filter(\.isScoped) : [])
    candidates = ordered.map(\.gateway)
    #endif
    // Android says which routers its network has, and Apple's path says it too, should the table not.
    if isPreferred { candidates += state.gateways.filter { !$0.contains(":") } }
    guard let gateway = candidates.first(where: { isLocalRouter($0) }),
      let local = LocalSource.address(toward: gateway, interface: system), isLocalRouter(local)
    else { return nil }
    var choice = RouterChoice(address: gateway, localAddress: local, interface: used)
    // IPv6 needs no forwarding, only a firewall that lets others in, and that's the router's on the same link.
    if isPreferred, let outgoing = state.outgoing[.ipv6], isGlobalIPv6(outgoing) {
      var routers: [String] = []
      #if canImport(Darwin)
      let routes6 = SystemRoutes.defaultRoutes(.ipv6)
      routers = (routes6.filter { $0.interfaceIndex == used?.index } + (wanted == nil ? routes6.filter { !$0.isScoped } : [])).map(\.gateway)
      #endif
      routers += state.gateways.filter { $0.contains(":") }.map { scoped($0, on: used) }
      if let router = routers.first(where: { isLinkLocalIPv6($0) && $0.contains("%") }) {
        choice.ipv6Router = router
        choice.ipv6Address = outgoing
      }
    }
    return choice
  }

  /// The VPN's server inside the tunnel `interface`, which some VPN services let open a port by NAT-PMP.
  static func tunnelServer(in state: NetworkState, through interface: NetworkInterface, system: NWInterface?) -> RouterChoice? {
    var own = state.addresses.filter { $0.interface == interface.name && $0.family == .ipv4 }.map(\.host).sorted()
    if let routed = LocalSource.address(toward: "10.0.0.1", interface: system) { own.append(routed) }
    guard let local = own.first(where: isTunnelAddress) else { return nil }
    var candidates: [String] = []
    #if canImport(Darwin)
    candidates += SystemRoutes.defaultRoutes(.ipv4).filter { $0.interfaceIndex == interface.index }.map(\.gateway)
    candidates += TunnelPeers.destinations(of: interface.name)
    #endif
    if state.interfaces.first?.name == interface.name { candidates += state.gateways.filter { !$0.contains(":") } }
    // VPN services that open ports this way have their server first in the tunnel's network, such as 10.2.0.1 for 10.2.0.2.
    if let bytes = IPv4Bytes(local), bytes[3] != 1 { candidates.append("\(bytes[0]).\(bytes[1]).\(bytes[2]).1") }
    guard let server = candidates.first(where: { $0 != local && isTunnelAddress($0) }) else { return nil }
    return RouterChoice(address: server, localAddress: local, interface: interface, isInsideVPN: true)
  }

  // MARK: Kinds of address

  /// A router on a local network: an address from RFC 1918. Never one of the provider's shared addresses or the internet.
  static func isLocalRouter(_ host: String, acceptsLoopback: Bool = false) -> Bool {
    guard let bytes = IPv4Bytes(host) else { return false }
    if acceptsLoopback, bytes[0] == 127 { return true }
    return isPrivateIPv4(bytes)
  }

  /// RFC 1918's ranges.
  static func isPrivateIPv4(_ bytes: [UInt8]) -> Bool {
    bytes.count == 4 && (bytes[0] == 10 || bytes[0] == 172 && (16...31).contains(bytes[1]) || bytes[0] == 192 && bytes[1] == 168)
  }

  /// RFC 6598's range, which providers share between customers.
  static func isSharedIPv4(_ bytes: [UInt8]) -> Bool { bytes.count == 4 && bytes[0] == 100 && (64...127).contains(bytes[1]) }

  /// Inside a tunnel, VPN services use either.
  static func isTunnelAddress(_ host: String) -> Bool {
    guard let bytes = IPv4Bytes(host) else { return false }
    return isPrivateIPv4(bytes) || isSharedIPv4(bytes)
  }

  /// fe80::/10.
  static func isLinkLocalIPv6(_ host: String) -> Bool {
    let lower = host.lowercased()
    return ["fe8", "fe9", "fea", "feb"].contains { lower.hasPrefix($0) }
  }

  /// An address others on the internet can reach: 2000::/3.
  static func isGlobalIPv6(_ host: String) -> Bool {
    guard let first = host.split(separator: ":").first, first.count == 4, let value = UInt16(first, radix: 16) else { return false }
    return value & 0xE000 == 0x2000
  }

  /// What the router's outside address says about the way to the internet beyond it.
  /// `ipv6` is what the router said about IPv6, which a shared address leaves as the only way in.
  static func notice(forOutside address: String?, ipv6: PortMappingIPv6? = nil) -> PortMappingNotice? {
    guard let address, let bytes = IPv4Bytes(address) else { return nil }
    if isSharedIPv4(bytes) { return .sharedAddress(address, ipv6: ipv6) }
    if isPrivateIPv4(bytes) { return .anotherRouter(address) }
    return nil
  }

  /// A link-local address with the interface it belongs to, which it needs to be reached.
  private static func scoped(_ host: String, on interface: NetworkInterface?) -> String {
    guard !host.contains("%"), isLinkLocalIPv6(host), let interface else { return host }
    return "\(host)%\(interface.name)"
  }
}

/// This device's address toward a host, without sending anything: connecting a datagram socket only chooses the route.
enum LocalSource {
  /// - Parameter interface: The only interface the socket may use, as the policy asks, or nil for the system's choice.
  static func address(toward host: String, interface: NWInterface?) -> String? {
    let family: AddressFamily = host.contains(":") ? .ipv6 : .ipv4
    let fd = socket(family == .ipv6 ? AF_INET6 : AF_INET, Int32(SOCK_DGRAM), Int32(IPPROTO_UDP))
    guard fd >= 0 else { return nil }
    defer { _ = close(fd) }
    if let interface, UDPSocket.keep(fd, to: interface, family: family) != 0 { return nil }
    guard let (target, length) = UDPSocket.socketAddress(family, host: host, port: 5351) else { return nil }
    let connected = withUnsafePointer(to: target) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) } }
    guard connected == 0 else { return nil }
    var local = sockaddr_storage()
    var size = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let found = withUnsafeMutablePointer(to: &local) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) == 0 ? PeerAddress(socketAddress: $0)?.host : nil }
    }
    guard let found, found != "0.0.0.0", found != "::" else { return nil }
    return found
  }
}

#if canImport(Darwin)
/// The routes of Apple's systems, read with `sysctl` as `netstat -rn` does. iOS has no headers for them, so the layout of
/// `rt_msghdr` (92 bytes, little-endian) and the flags are written out here, as they are in XNU's `net/route.h`.
enum SystemRoutes {
  struct Route: Sendable, Hashable {
    var gateway: String
    var interfaceIndex: Int
    /// Only for its own interface, which isn't the one the system sends everything through.
    var isScoped: Bool
  }

  private static let version: UInt8 = 5
  private static let headerSize = 92
  private static let up: UInt32 = 0x1, gateway: UInt32 = 0x2, host: UInt32 = 0x4, scoped: UInt32 = 0x100_0000

  /// The default routes of one kind of address, at most 32.
  static func defaultRoutes(_ family: AddressFamily) -> [Route] {
    // CTL_NET, PF_ROUTE, 0, the family, NET_RT_FLAGS, RTF_GATEWAY.
    var mib: [Int32] = [4, 17, 0, family == .ipv6 ? AF_INET6 : AF_INET, 2, Int32(gateway)]
    var size = 0
    guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0, size < 8 << 20 else { return [] }
    // The table can grow between the two calls.
    size += 4096
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 6, &buffer, &size, nil, 0) == 0 else { return [] }
    return parse(Array(buffer.prefix(size)), family: family)
  }

  /// Reads what `sysctl` returned. Whatever doesn't fit is skipped, so a table of another layout gives nothing rather than nonsense.
  static func parse(_ bytes: [UInt8], family: AddressFamily) -> [Route] {
    var routes: [Route] = []
    var offset = 0
    while offset + headerSize <= bytes.count, routes.count < 32 {
      let length = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
      guard length >= headerSize, offset + length <= bytes.count else { break }
      defer { offset += length }
      guard bytes[offset + 2] == version else { continue }
      let index = Int(bytes[offset + 4]) | Int(bytes[offset + 5]) << 8
      let flags = word(bytes, offset + 8), present = word(bytes, offset + 12)
      guard flags & up != 0, flags & gateway != 0, flags & host == 0 else { continue }
      var cursor = offset + headerSize
      var parts: [Int: [UInt8]] = [:]
      for bit in 0..<8 where present & (1 << UInt32(bit)) != 0 {
        guard cursor < offset + length else { break }
        let size = Int(bytes[cursor])
        parts[bit] = Array(bytes[cursor..<min(cursor + size, offset + length)])
        // Each address takes a multiple of four bytes, and one of no length takes four.
        cursor += size == 0 ? 4 : (size + 3) & ~3
      }
      guard let destination = parts[0], isDefault(destination, mask: parts[2], family: family), let through = parts[1],
        let address = Self.address(through, family: family)
      else { continue }
      routes.append(Route(gateway: address, interfaceIndex: index, isScoped: flags & scoped != 0))
    }
    return routes
  }

  private static func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
    UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
  }

  /// Whether a destination and its mask mean everything: all zeros, where missing bytes count as zeros.
  private static func isDefault(_ destination: [UInt8], mask: [UInt8]?, family: AddressFamily) -> Bool {
    let start = family == .ipv6 ? 8 : 4, size = family == .ipv6 ? 16 : 4
    func zero(_ bytes: [UInt8]) -> Bool { bytes.dropFirst(start).prefix(size).allSatisfy { $0 == 0 } }
    if destination.count > 1, Int32(destination[1]) != (family == .ipv6 ? AF_INET6 : AF_INET) { return false }
    return zero(destination) && (mask.map(zero) ?? true)
  }

  /// A gateway's address. A link-local IPv6 one carries its interface inside its second pair of bytes, as BSD's kernels write it.
  private static func address(_ sockaddr: [UInt8], family: AddressFamily) -> String? {
    guard sockaddr.count > 1 else { return nil }
    switch family {
    case .ipv4:
      guard Int32(sockaddr[1]) == AF_INET, sockaddr.count >= 8 else { return nil }
      return sockaddr[4..<8].map(String.init).joined(separator: ".")
    case .ipv6:
      guard Int32(sockaddr[1]) == AF_INET6, sockaddr.count >= 24 else { return nil }
      var bytes = Array(sockaddr[8..<24])
      guard PeerAddress.isLinkLocal(bytes) else { return PeerAddress.ipv6Text(bytes) }
      var scope = sockaddr.count >= 28 ? word(sockaddr, 24) : 0
      if scope == 0 { scope = UInt32(bytes[2]) << 8 | UInt32(bytes[3]) }
      bytes[2] = 0
      bytes[3] = 0
      guard let text = PeerAddress.ipv6Text(bytes), scope != 0 else { return nil }
      return "\(text)%\(scope)"
    }
  }
}

/// The other end of point-to-point interfaces, such as a VPN's tunnel, from `getifaddrs`.
enum TunnelPeers {
  static func destinations(of name: String) -> [String] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    // IFF_POINTOPOINT.
    let pointToPoint: UInt32 = 0x10
    var found: [String] = []
    var cursor = list
    while let entry = cursor, found.count < 8 {
      cursor = entry.pointee.ifa_next
      guard UInt32(entry.pointee.ifa_flags) & pointToPoint != 0, let raw = entry.pointee.ifa_name, String(cString: raw) == name,
        let destination = entry.pointee.ifa_dstaddr, let address = PeerAddress(socketAddress: destination), !address.isIPv6
      else { continue }
      found.append(address.host)
    }
    return found
  }
}
#endif
