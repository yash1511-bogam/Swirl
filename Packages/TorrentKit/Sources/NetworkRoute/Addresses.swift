#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// An IPv4 or IPv6 address in numbers. An IPv4 address inside an IPv6 one (`::ffff:192.0.2.1`) is that IPv4 address, so that
/// both ways of writing it compare equal.
public struct NumericAddress: Sendable, Hashable, Codable, CustomStringConvertible {
  public enum Family: String, Sendable, Hashable, Codable {
    case ipv4, ipv6
  }

  /// 4 bytes for IPv4, 16 for IPv6, in network order.
  public let bytes: [UInt8]

  public init?(bytes: [UInt8]) {
    if bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
      self.bytes = Array(bytes[12...])
    } else if bytes.count == 4 || bytes.count == 16 {
      self.bytes = bytes
    } else {
      return nil
    }
  }

  /// Reads `192.0.2.1`, `2001:db8::1`, `[2001:db8::1]` and `fe80::1%en0`, whose zone is left out. A name is no address.
  public init?(_ text: String) {
    var text = Substring(text)
    if text.hasPrefix("["), text.hasSuffix("]") { text = text.dropFirst().dropLast() }
    if let zone = text.firstIndex(of: "%") { text = text[..<zone] }
    // Longer than the longest address, or with other characters than an address has, it's none.
    guard !text.isEmpty, text.utf8.count <= 45, text.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == "." || $0 == ":") }) else {
      return nil
    }
    let string = String(text)
    var parsed: [UInt8]?
    if string.contains(":") {
      var six = in6_addr()
      if inet_pton(AF_INET6, string, &six) == 1 { parsed = withUnsafeBytes(of: six) { Array($0) } }
    } else {
      var four = in_addr()
      if inet_pton(AF_INET, string, &four) == 1 { parsed = withUnsafeBytes(of: four) { Array($0) } }
    }
    guard let parsed else { return nil }
    self.init(bytes: parsed)
  }

  /// The address in a socket address of either kind.
  init?(socketAddress: UnsafePointer<sockaddr>) {
    switch Int32(socketAddress.pointee.sa_family) {
    case AF_INET:
      let address = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      self.init(bytes: withUnsafeBytes(of: address) { Array($0) })
    case AF_INET6:
      let address = socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
      self.init(bytes: withUnsafeBytes(of: address) { Array($0) })
    default:
      return nil
    }
  }

  static let anyIPv4 = NumericAddress(bytes: [0, 0, 0, 0])!

  public var family: Family { bytes.count == 4 ? .ipv4 : .ipv6 }

  public var description: String {
    if bytes.count == 4 { return bytes.map(String.init).joined(separator: ".") }
    var address = in6_addr()
    withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return "::" }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  public var isLoopback: Bool { bytes.count == 4 ? bytes[0] == 127 : bytes == Self.ipv6Loopback }
  public var isUnspecified: Bool { bytes.allSatisfy { $0 == 0 } }
  public var isLinkLocal: Bool { bytes.count == 4 ? bytes[0] == 169 && bytes[1] == 254 : bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 }
  public var isMulticast: Bool { bytes.count == 4 ? (224..<240).contains(bytes[0]) : bytes[0] == 0xFF }

  /// Ranges that only mean something on one local network: 10/8, 172.16/12, 192.168/16, IPv6's unique local fc00::/7, and
  /// link-local addresses.
  public var isPrivate: Bool {
    if isLinkLocal { return true }
    if bytes.count == 16 { return bytes[0] & 0xFE == 0xFC }
    return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] & 0xF0 == 16) || (bytes[0] == 192 && bytes[1] == 168)
  }

  /// One that reaches beyond the link it's on. An interface with none of these can't carry traffic to anywhere else.
  public var isRoutable: Bool { !isLoopback && !isUnspecified && !isLinkLocal && !isMulticast }

  /// Somewhere on the internet: not this device, a local network or something that isn't one machine. These are the ranges
  /// DownloadKit keeps links from elsewhere away from (`AddressGuard`), and IPv4 inside IPv6 counts as that IPv4 address.
  public var isPublic: Bool {
    let b = bytes
    guard b.count == 16 else { return Self.isPublicIPv4(b) }
    // ::, ::1 and the old IPv4-compatible form. A mapped one is IPv4 already.
    if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
    // NAT64 (64:ff9b::/96) carries an IPv4 address, and 64:ff9b:1::/48 is for use inside one network.
    if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B {
      if b[4..<12].allSatisfy({ $0 == 0 }) { return Self.isPublicIPv4(Array(b[12...])) }
      return !(b[4] == 0 && b[5] == 1)
    }
    if b[0] == 0x20, b[1] == 0x02 { return Self.isPublicIPv4(Array(b[2..<6])) }  // 6to4
    if b[0] == 0xFF { return false }  // multicast
    if b[0] & 0xFE == 0xFC { return false }  // unique local, fc00::/7
    if b[0] == 0xFE, b[1] & 0xC0 == 0x80 || b[1] & 0xC0 == 0xC0 { return false }  // link-local and the old site-local
    if b[0] == 0x01, b[1] == 0x00, b[2..<8].allSatisfy({ $0 == 0 }) { return false }  // discard-only, 100::/64
    return true
  }

  static func isPublicIPv4(_ b: [UInt8]) -> Bool {
    guard b.count == 4 else { return false }
    switch (b[0], b[1]) {
    case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168), (100, 64...127), (198, 18...19): return false
    case (192, 0) where b[2] == 0: return false
    case (224..., _): return false  // multicast, reserved, and 255.255.255.255
    default: return true
    }
  }

  private static let ipv6Loopback: [UInt8] = Array(repeating: 0, count: 15) + [1]

  public init(from decoder: any Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    guard let address = NumericAddress(text) else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not an IP address"))
    }
    self = address
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(description)
  }
}

/// A range of addresses, such as `192.168.1.0/24` or `fd00::/8`.
public struct IPNetwork: Sendable, Hashable, Codable, CustomStringConvertible {
  /// With the bits outside the prefix set to zero.
  public let address: NumericAddress
  public let prefix: Int

  public init?(address: NumericAddress, prefix: Int) {
    guard (0...address.bytes.count * 8).contains(prefix) else { return nil }
    var bytes = address.bytes
    for index in bytes.indices {
      let kept = max(0, min(8, prefix - index * 8))
      bytes[index] &= UInt8(0xFF) << (8 - kept)
    }
    guard let masked = NumericAddress(bytes: bytes) else { return nil }
    self.address = masked
    self.prefix = prefix
  }

  /// Reads `10.0.0.0/8`, `fd00::/8`, or one address alone, which is a range of one.
  public init?(_ text: String) {
    let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard let first = parts.first, let address = NumericAddress(String(first)) else { return nil }
    var prefix = address.bytes.count * 8
    if parts.count == 2 {
      guard parts[1].count <= 3, parts[1].allSatisfy(\.isASCII), let number = Int(parts[1]) else { return nil }
      prefix = number
      // An IPv4 range written as IPv6 (::ffff:10.0.0.0/104) counts the IPv6 bits.
      if first.contains(":"), address.family == .ipv4 {
        guard number >= 96 else { return nil }
        prefix = number - 96
      }
    }
    self.init(address: address, prefix: prefix)
  }

  public func contains(_ other: NumericAddress) -> Bool {
    guard other.bytes.count == address.bytes.count else { return false }
    return IPNetwork(address: other, prefix: prefix)?.address == address
  }

  public var description: String { "\(address)/\(prefix)" }

  public init(from decoder: any Decoder) throws {
    let text = try decoder.singleValueContainer().decode(String.self)
    guard let network = IPNetwork(text) else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a network"))
    }
    self = network
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(description)
  }
}

/// Where a connection goes: an address in numbers, or a name that's still to be looked up.
public enum RouteHost: Sendable, Hashable, CustomStringConvertible {
  case address(NumericAddress)
  /// In small letters, without a dot at the end.
  case name(String)

  /// An address, or a name that could be one. Anything else, such as text with spaces, slashes or letters beyond ASCII, is
  /// nil: names reach other programs and servers as they are.
  public init?(_ text: String) {
    if let address = NumericAddress(text) {
      self = .address(address)
    } else if let name = Self.normalizedName(text) {
      self = .name(name)
    } else {
      return nil
    }
  }

  /// A name as RFC 1123 allows it, with underscores, which some servers have.
  static func normalizedName(_ text: String) -> String? {
    guard text.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
    var name = text.lowercased()
    if name.hasSuffix(".") { name.removeLast() }
    guard (1...253).contains(name.utf8.count) else { return nil }
    for label in name.split(separator: ".", omittingEmptySubsequences: false) {
      guard (1...63).contains(label.utf8.count), label.utf8.allSatisfy({ allowed.contains($0) }), label.first != "-", label.last != "-"
      else { return nil }
    }
    return name
  }

  private static let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

  /// The address, if it's one in numbers.
  public var numeric: NumericAddress? {
    if case .address(let address) = self { address } else { nil }
  }

  /// Traffic to it never leaves the device. Of the names only `localhost` itself: the systems look names under `.localhost` up
  /// with the network's name server, which may answer with any address, so a stranger's `x.localhost` takes the route too.
  public var isLoopback: Bool {
    switch self {
    case .address(let address): address.isLoopback
    case .name(let name): name == "localhost"
    }
  }

  /// On the local network by its address, or by a name that only a local network has, such as `nas` or `printer.local`.
  public var isLocalNetwork: Bool {
    switch self {
    case .address(let address): address.isPrivate || address.isLoopback
    case .name(let name): !name.contains(".") || Self.localEndings.contains { name.hasSuffix($0) }
    }
  }

  private static let localEndings = [".local", ".lan", ".home", ".internal", ".home.arpa", ".localdomain"]

  public var description: String {
    switch self {
    case .address(let address): address.description
    case .name(let name): name
    }
  }

  /// How a URL or a CONNECT request writes it with a port: IPv6 in brackets.
  public func authority(_ port: UInt16) -> String {
    if case .address(let address) = self, address.family == .ipv6 { return "[\(address)]:\(port)" }
    return "\(self):\(port)"
  }
}
