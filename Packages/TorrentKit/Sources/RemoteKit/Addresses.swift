#if canImport(Darwin)
import Darwin
#elseif canImport(Android)
import Android
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization

/// A server's address and port, such as 192.168.1.5:7443, [fd00::5]:7443 or nas.local:7443.
public struct RemoteAddress: Sendable, Hashable, Codable, CustomStringConvertible {
  /// An IP address without brackets, or a name.
  public let host: String
  public let port: UInt16

  public init?(host: String, port: UInt16) {
    guard port > 0, Self.isUsable(host) else { return nil }
    self.host = host.lowercased()
    self.port = port
  }

  /// Reads "host:port", with brackets around an IPv6 address.
  public init?(_ text: String) {
    guard text.utf8.count <= 300 else { return nil }
    let host: Substring, port: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return nil }
      host = text[text.index(after: text.startIndex)..<close]
      port = text[text.index(close, offsetBy: 2)...]
    } else {
      guard let colon = text.lastIndex(of: ":"), !text[..<colon].contains(":") else { return nil }
      host = text[..<colon]
      port = text[text.index(after: colon)...]
    }
    guard let number = UInt16(port) else { return nil }
    self.init(host: String(host), port: number)
  }

  public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

  /// The address's bytes: 4 for IPv4, 16 for IPv6, or nil for a name.
  public var bytes: [UInt8]? { Self.bytes(of: host) }

  static func isUsable(_ host: String) -> Bool {
    if bytes(of: host) != nil { return true }
    // A name: letters, digits and hyphens, in parts of at most 63 between dots.
    guard !host.isEmpty, host.utf8.count <= 253 else { return false }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    return parts.allSatisfy { part in
      !part.isEmpty && part.utf8.count <= 63 && !part.hasPrefix("-") && !part.hasSuffix("-")
        && part.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D }
    }
  }

  static func bytes(of host: String) -> [UInt8]? {
    var four = in_addr(), six = in6_addr()
    if inet_pton(AF_INET, host, &four) == 1 { return withUnsafeBytes(of: &four) { [UInt8]($0) } }
    if inet_pton(AF_INET6, host, &six) == 1 { return withUnsafeBytes(of: &six) { [UInt8]($0) } }
    return nil
  }

  public init(from decoder: any Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    guard let address = RemoteAddress(text) else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an address: \(text)"))
    }
    self = address
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(description)
  }
}

/// Where a client connects to.
public enum RemoteEndpoint: Sendable, Hashable, Codable {
  case address(RemoteAddress)
  /// A server that the home network announced by this name (Bonjour, `_swirl._tcp`).
  case service(name: String, domain: String)
}

/// Whom the server lets connect. Remote control starts with the home network, and goes further only when the person chooses it.
public enum RemoteReach: String, Sendable, Hashable, Codable, CaseIterable {
  /// Devices in the same home network: private and link-local addresses, and IPv6 addresses of the same network.
  case homeNetwork
  /// Also devices that come through Tailscale (100.64.0.0/10 and fd7a:115c:a1e0::/48), which is the recommended way from outside.
  case homeAndVPN
  /// Any address, such as through a forwarded port. The app warns before it's chosen.
  case anywhere
}

/// This device's addresses, and who counts as being in the same network.
enum LocalNetwork {
  struct Interface: Sendable, Hashable {
    let address: [UInt8]
    let mask: [UInt8]
  }

  /// The addresses of this device's network interfaces.
  static func interfaces() -> [Interface] {
    #if canImport(Darwin) || canImport(Glibc)
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var result: [Interface] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ifa_next
      guard let address = entry.pointee.ifa_addr, let bytes = Self.bytes(address) else { continue }
      let mask = entry.pointee.ifa_netmask.flatMap { Self.bytes($0) } ?? [UInt8](repeating: 0xFF, count: bytes.count)
      result.append(Interface(address: bytes, mask: mask.count == bytes.count ? mask : [UInt8](repeating: 0xFF, count: bytes.count)))
    }
    return result
    #else
    // Android's app says the addresses of the network it uses (`OwnPeer.report`). It only connects to servers, so that's all it needs.
    return OwnPeer.reported.withLock { $0 }
    #endif
  }

  #if canImport(Darwin) || canImport(Glibc)
  private static func bytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8]? {
    switch Int32(address.pointee.sa_family) {
    case AF_INET:
      return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
        var value = pointer.pointee.sin_addr
        return withUnsafeBytes(of: &value) { [UInt8]($0) }
      }
    case AF_INET6:
      return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
        var value = pointer.pointee.sin6_addr
        return withUnsafeBytes(of: &value) { [UInt8]($0) }
      }
    default: return nil
    }
  }
  #endif

  /// The addresses that other devices can use to reach this one, for its QR code and its welcome: IPv4 first.
  static func addresses(port: UInt16, reach: RemoteReach, interfaces: [Interface] = LocalNetwork.interfaces()) -> [RemoteAddress] {
    var four: [RemoteAddress] = [], six: [RemoteAddress] = []
    for interface in interfaces {
      let address = interface.address
      if address.count == 4 {
        // Loopback and link-local addresses only work on this device, or with the name of one of its interfaces.
        guard address[0] != 127, !(address[0] == 169 && address[1] == 254) else { continue }
        guard isPrivate(address) || (isVPN(address) && reach != .homeNetwork) || reach == .anywhere else { continue }
        if let remote = RemoteAddress(host: address.map { String($0) }.joined(separator: "."), port: port) { four.append(remote) }
      } else if address.count == 16 {
        guard !isLinkLocal(address), address != loopback, address.prefix(10).contains(where: { $0 != 0 }) else { continue }
        guard reach != .homeNetwork || !isVPN(address) else { continue }
        if let remote = RemoteAddress(host: text(ofIPv6: address), port: port) { six.append(remote) }
      }
    }
    var seen = Set<RemoteAddress>()
    return Array((four + six).filter { seen.insert($0).inserted }.prefix(PairingLink.maximumAddresses))
  }

  /// The same for a listener bound to these addresses, each with its own port: an interface's address is named where one of
  /// them is that address, or is every address of its kind (0.0.0.0, ::). A server bound to one address names only that one.
  static func addresses(listening: [RemoteAddress], reach: RemoteReach, interfaces: [Interface] = LocalNetwork.interfaces()) -> [RemoteAddress] {
    var found: [RemoteAddress] = []
    for bound in listening {
      guard let bytes = bound.bytes else { continue }
      let isEvery = bytes.allSatisfy { $0 == 0 }
      found += addresses(port: bound.port, reach: reach, interfaces: interfaces.filter { $0.address.count == bytes.count && (isEvery || $0.address == bytes) })
    }
    var seen = Set<RemoteAddress>()
    let ordered = found.filter { $0.bytes?.count == 4 } + found.filter { $0.bytes?.count != 4 }
    return Array(ordered.filter { seen.insert($0).inserted }.prefix(PairingLink.maximumAddresses))
  }

  /// Whether the reach allows a connection from this address.
  static func allows(_ address: [UInt8], reach: RemoteReach, interfaces: [Interface]) -> Bool {
    if reach == .anywhere { return true }
    let address = unmapped(address)
    if isVPN(address) { return reach == .homeAndVPN }
    if address.count == 4 { return isPrivate(address) }
    guard address.count == 16 else { return false }
    if address == loopback || isLinkLocal(address) || address[0] & 0xFE == 0xFC { return true }
    // Devices in the same home network often use global IPv6 addresses, which share the network's first 64 bits.
    return interfaces.contains { interface in
      interface.address.count == 16 && !isLinkLocal(interface.address) && interface.address != loopback
        && sharesPrefix(address, interface.address, bits: max(64, prefixLength(interface.mask)))
    }
  }

  static let loopback: [UInt8] = [UInt8](repeating: 0, count: 15) + [1]

  /// 10/8, 172.16/12, 192.168/16, 169.254/16 and 127/8.
  static func isPrivate(_ address: [UInt8]) -> Bool {
    guard address.count == 4 else { return false }
    switch (address[0], address[1]) {
    case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): return true
    default: return false
    }
  }

  /// Tailscale's addresses.
  static func isVPN(_ address: [UInt8]) -> Bool {
    if address.count == 4 { return address[0] == 100 && (64...127).contains(address[1]) }
    return address.count == 16 && address.prefix(6).elementsEqual([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
  }

  static func isLinkLocal(_ address: [UInt8]) -> Bool { address.count == 16 && address[0] == 0xFE && address[1] & 0xC0 == 0x80 }

  /// An IPv4 address in an IPv6 one (::ffff:a.b.c.d), which is how a socket for both sees IPv4.
  static func unmapped(_ address: [UInt8]) -> [UInt8] {
    guard address.count == 16, address.prefix(10).allSatisfy({ $0 == 0 }), address[10] == 0xFF, address[11] == 0xFF else { return address }
    return Array(address.suffix(4))
  }

  static func prefixLength(_ mask: [UInt8]) -> Int {
    var length = 0
    for byte in mask {
      // The ones at the start of the byte.
      length += (~byte).leadingZeroBitCount
      if byte != 0xFF { break }
    }
    return length
  }

  static func sharesPrefix(_ a: [UInt8], _ b: [UInt8], bits: Int) -> Bool {
    guard a.count == b.count, bits <= a.count * 8 else { return false }
    for index in 0..<(bits / 8) where a[index] != b[index] { return false }
    let rest = bits % 8
    guard rest > 0 else { return true }
    let mask = UInt8(0xFF) << (8 - rest)
    return a[bits / 8] & mask == b[bits / 8] & mask
  }

  static func text(ofIPv6 address: [UInt8]) -> String {
    var groups: [String] = []
    for index in stride(from: 0, to: 16, by: 2) { groups.append(String(UInt16(address[index]) << 8 | UInt16(address[index + 1]), radix: 16)) }
    // The longest run of zeros becomes "::" (RFC 5952).
    var best: Range<Int>?
    var start: Int?
    for index in 0...groups.count {
      if index < groups.count, groups[index] == "0" {
        if start == nil { start = index }
      } else if let first = start {
        if index - first > 1, index - first > (best?.count ?? 0) { best = first..<index }
        start = nil
      }
    }
    guard let best else { return groups.joined(separator: ":") }
    return groups[..<best.lowerBound].joined(separator: ":") + "::" + groups[best.upperBound...].joined(separator: ":")
  }
}
