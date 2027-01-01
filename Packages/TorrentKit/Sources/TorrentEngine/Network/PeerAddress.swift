#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Network

/// A numeric IPv4 or IPv6 address and port.
public struct PeerAddress: Hashable, Sendable, Codable, CustomStringConvertible {
  public var host: String
  public var port: UInt16

  public init(host: String, port: UInt16) {
    self.host = host
    self.port = port
  }

  public var isIPv6: Bool { host.contains(":") }
  public var description: String { isIPv6 ? "[\(host)]:\(port)" : "\(host):\(port)" }

  var endpoint: NWEndpoint {
    .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
  }

  /// Whether the address is usable as a peer (not unspecified, multicast or port 0).
  public var isValidPeer: Bool {
    guard port != 0 else { return false }
    if isIPv6 { return host != "::" && !host.lowercased().hasPrefix("ff") }
    guard let bytes = IPv4Bytes(host) else { return false }
    return bytes[0] != 0 && bytes[0] < 224 && host != "255.255.255.255"
  }

  public var isLoopback: Bool { host.hasPrefix("127.") || host == "::1" }

  /// Private, link-local or loopback ranges (used for Local Peer Discovery and display).
  public var isLocalNetwork: Bool {
    if isIPv6 { return host.lowercased().hasPrefix("fe80") || host.lowercased().hasPrefix("fd") || host == "::1" }
    guard let b = IPv4Bytes(host) else { return false }
    return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
      || (b[0] == 169 && b[1] == 254)
  }

  // MARK: Compact encoding (BEP 23 / BEP 7)

  public static func parseCompact(_ data: Data) -> [PeerAddress] {
    var result: [PeerAddress] = []
    let bytes = [UInt8](data)
    var i = 0
    while i + 6 <= bytes.count {
      let host = "\(bytes[i]).\(bytes[i + 1]).\(bytes[i + 2]).\(bytes[i + 3])"
      let port = UInt16(bytes[i + 4]) << 8 | UInt16(bytes[i + 5])
      result.append(PeerAddress(host: host, port: port))
      i += 6
    }
    return result
  }

  public static func parseCompact6(_ data: Data) -> [PeerAddress] {
    var result: [PeerAddress] = []
    let bytes = [UInt8](data)
    var i = 0
    while i + 18 <= bytes.count {
      var addr = in6_addr()
      withUnsafeMutableBytes(of: &addr) { raw in
        for j in 0..<16 { raw[j] = bytes[i + j] }
      }
      var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN))
      let host = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      let port = UInt16(bytes[i + 16]) << 8 | UInt16(bytes[i + 17])
      result.append(PeerAddress(host: host, port: port))
      i += 18
    }
    return result
  }

  /// 6-byte (IPv4) or 18-byte (IPv6) compact form.
  public var compact: Data? {
    if isIPv6 {
      var addr = in6_addr()
      guard inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
      var data = withUnsafeBytes(of: &addr) { Data($0) }
      data.append(UInt8(port >> 8))
      data.append(UInt8(port & 0xFF))
      return data
    }
    guard let bytes = IPv4Bytes(host) else { return nil }
    return Data(bytes + [UInt8(port >> 8), UInt8(port & 0xFF)])
  }

  /// Builds an address from an `NWEndpoint`, keeping only numeric hosts.
  init?(endpoint: NWEndpoint) {
    guard case .hostPort(let host, let port) = endpoint else { return nil }
    switch host {
    case .ipv4(let address):
      self.init(host: address.rawValue.map(String.init).joined(separator: "."), port: port.rawValue)
    case .ipv6(let address):
      if let mapped = address.asIPv4 {
        self.init(host: mapped.rawValue.map(String.init).joined(separator: "."), port: port.rawValue)
      } else {
        var addr = in6_addr()
        withUnsafeMutableBytes(of: &addr) { raw in
          for (j, b) in address.rawValue.enumerated() where j < 16 { raw[j] = b }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN))
        let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        self.init(host: text, port: port.rawValue)
      }
    case .name(let name, _):
      self.init(host: name, port: port.rawValue)
    @unknown default:
      return nil
    }
  }
}

extension PeerAddress {
  /// Makes an address from the system's own form of it, for either kind of address. An IPv6 address that only counts on
  /// one network (`fe80::…`) gets that network's number behind a `%`, so that an answer finds its way back.
  init?(socketAddress: UnsafePointer<sockaddr>) {
    switch Int32(socketAddress.pointee.sa_family) {
    case AF_INET:
      let address = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
      let ip = UInt32(bigEndian: address.sin_addr.s_addr)
      self.init(host: "\(ip >> 24).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)", port: UInt16(bigEndian: address.sin_port))
    case AF_INET6:
      let address = socketAddress.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
      let bytes = withUnsafeBytes(of: address.sin6_addr) { [UInt8]($0) }
      guard var host = Self.ipv6Text(bytes) else { return nil }
      if Self.isLinkLocal(bytes), address.sin6_scope_id != 0 { host += "%\(address.sin6_scope_id)" }
      self.init(host: host, port: UInt16(bigEndian: address.sin6_port))
    default:
      return nil
    }
  }

  /// The usual way to write the 16 bytes of an IPv6 address.
  static func ipv6Text(_ bytes: [UInt8]) -> String? {
    guard bytes.count == 16 else { return nil }
    var address = in6_addr()
    withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  /// Whether these 16 bytes are an address that only counts on one network (fe80::/10).
  static func isLinkLocal(_ bytes: [UInt8]) -> Bool { bytes.count == 16 && bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 }

  /// A host that's written in numbers, the way the system writes it, or nil if it's a name. Addresses are compared as
  /// text, so everything that's looked up or received is written the same way. An IPv4 address inside an IPv6 one
  /// (`::ffff:192.0.2.1`) is that IPv4 address.
  static func numericHost(_ host: String) -> String? {
    if let bytes = IPv4Bytes(host) { return bytes.map(String.init).joined(separator: ".") }
    var address = in6_addr()
    guard host.contains(":"), inet_pton(AF_INET6, host, &address) == 1 else { return nil }
    let bytes = withUnsafeBytes(of: address) { [UInt8]($0) }
    if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
      return bytes[12...].map(String.init).joined(separator: ".")
    }
    return ipv6Text(bytes)
  }
}

func IPv4Bytes(_ host: String) -> [UInt8]? {
  let parts = host.split(separator: ".", omittingEmptySubsequences: false)
  guard parts.count == 4 else { return nil }
  var bytes: [UInt8] = []
  for part in parts {
    guard let value = UInt8(part) else { return nil }
    bytes.append(value)
  }
  return bytes
}

extension Data {
  func uint32BE(at offset: Int) -> UInt32 {
    let i = startIndex + offset
    return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
  }

  func uint16BE(at offset: Int) -> UInt16 {
    let i = startIndex + offset
    return UInt16(self[i]) << 8 | UInt16(self[i + 1])
  }

  func uint64BE(at offset: Int) -> UInt64 {
    UInt64(uint32BE(at: offset)) << 32 | UInt64(uint32BE(at: offset + 4))
  }

  mutating func appendBE(_ value: UInt32) {
    append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
  }

  mutating func appendBE(_ value: UInt16) {
    append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xFF)])
  }

  mutating func appendBE(_ value: UInt64) {
    appendBE(UInt32(value >> 32))
    appendBE(UInt32(value & 0xFFFF_FFFF))
  }

  static func random(count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
  }
}
