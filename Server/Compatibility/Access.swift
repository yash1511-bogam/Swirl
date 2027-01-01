#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import ServerCore

/// An address as bytes: 4 for IPv4, 16 for IPv6. IPv4 in IPv6 form (`::ffff:a.b.c.d`), which is how a socket for both sees
/// IPv4, counts as IPv4, and a zone (`%eth0`) is left out.
public enum IPAddress {
  public static func bytes(_ text: String) -> [UInt8]? {
    var host = Substring(text)
    if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
    if let percent = host.firstIndex(of: "%") { host = host[..<percent] }
    guard !host.isEmpty, host.utf8.count <= 45 else { return nil }
    var four = in_addr()
    var six = in6_addr()
    if inet_pton(AF_INET, String(host), &four) == 1 { return withUnsafeBytes(of: &four) { Array($0) } }
    guard inet_pton(AF_INET6, String(host), &six) == 1 else { return nil }
    let bytes = withUnsafeBytes(of: &six) { Array($0) }
    if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return Array(bytes.suffix(4)) }
    return bytes
  }
}

/// Who may use an interface at all, decided from the connection and the head before anything else is read: the home network
/// (remote control's rules, Docs/REMOTE.md "Who can connect"), or anyone behind an encrypted address that the owner set up, a
/// reverse proxy with TLS that says who it's for; and only by the names the interface has, so that a website can't give its
/// own name to the server's address (DNS rebinding).
public struct Gate: Sendable {
  /// One of the server's own networks: an address of an interface and the length of its prefix.
  public struct Network: Sendable, Hashable {
    public var address: [UInt8]
    public var prefix: Int

    public init(address: [UInt8], prefix: Int) {
      self.address = address
      self.prefix = prefix
    }
  }

  public enum Decision: Sendable, Equatable {
    /// `client` is who the request is from: the connection's address, or what a trusted proxy says.
    case allowed(client: String, isEncrypted: Bool)
    /// From outside the home network, and not through an encrypted address.
    case outside
    /// From a trusted proxy that didn't say whom it's for.
    case unnamedProxy
    /// A Host that isn't one of the interface's names.
    case wrongHost
  }

  public let reach: CompatibilitySettings.Reach
  let proxies: Set<[UInt8]>
  let hosts: [String]
  let ownNames: Set<String>
  let networks: @Sendable () -> [Network]

  /// - Parameters:
  ///   - ownNames: The computer's own names, such as its host name and that with `.local`.
  ///   - networks: The server's networks now, for IPv6 addresses of the same home network.
  public init(_ interface: CompatibilitySettings.Interface, ownNames: [String], networks: @escaping @Sendable () -> [Network]) {
    reach = interface.reach
    proxies = Set(interface.proxies.compactMap(IPAddress.bytes))
    hosts = interface.hosts
    self.ownNames = Set(ownNames.map { $0.lowercased() })
    self.networks = networks
  }

  public func decide(peer: String, headers: [String: String]) -> Decision {
    guard let peerBytes = IPAddress.bytes(peer) else { return .outside }
    var client = peer
    var clientBytes = peerBytes
    var isEncrypted = false
    if proxies.contains(peerBytes) {
      guard let forwarded = forwarded(headers), let bytes = IPAddress.bytes(forwarded.client) else { return .unnamedProxy }
      client = forwarded.client
      clientBytes = bytes
      isEncrypted = forwarded.isEncrypted
    }
    guard isEncrypted || isHome(clientBytes) else { return .outside }
    guard allows(host: headers["host"]) else { return .wrongHost }
    return .allowed(client: client, isEncrypted: isEncrypted)
  }

  /// Whom a trusted proxy says the request is for, and whether it came to the proxy encrypted. The standard `Forwarded`
  /// (RFC 7239) first, then `X-Forwarded-For` and `X-Forwarded-Proto`. The last entries are what the nearest proxy added;
  /// trusted proxies before it in a chain are passed over.
  func forwarded(_ headers: [String: String]) -> (client: String, isEncrypted: Bool)? {
    if let standard = headers["forwarded"] {
      let elements = standard.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      for element in elements.reversed() {
        var values: [String: String] = [:]
        for pair in element.split(separator: ";") {
          let halves = pair.split(separator: "=", maxSplits: 1)
          guard halves.count == 2 else { continue }
          values[halves[0].trimmingCharacters(in: .whitespaces).lowercased()] = halves[1].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        }
        guard let node = values["for"].map(Self.host(ofNode:)) else { return nil }
        if let bytes = IPAddress.bytes(node), proxies.contains(bytes) { continue }
        return (node, values["proto"]?.lowercased() == "https")
      }
      return nil
    }
    guard let list = headers["x-forwarded-for"] else { return nil }
    let proto = headers["x-forwarded-proto"]?.split(separator: ",").last?.trimmingCharacters(in: .whitespaces).lowercased()
    for entry in list.split(separator: ",").reversed() {
      let node = Self.host(ofNode: entry.trimmingCharacters(in: .whitespaces))
      if let bytes = IPAddress.bytes(node), proxies.contains(bytes) { continue }
      return (node, proto == "https")
    }
    return nil
  }

  /// "192.0.2.60", "192.0.2.60:4711", "[2001:db8::17]:4711" or "2001:db8::17" without the port.
  static func host(ofNode node: String) -> String {
    if node.hasPrefix("["), let close = node.firstIndex(of: "]") { return String(node[node.index(after: node.startIndex)..<close]) }
    let colons = node.filter { $0 == ":" }.count
    if colons == 1, let colon = node.firstIndex(of: ":") { return String(node[..<colon]) }
    return node
  }

  /// Whether an address is in the home network, by remote control's rules.
  public func isHome(_ address: [UInt8]) -> Bool {
    if Self.isVPN(address) { return reach == .homeAndVPN }
    if address.count == 4 {
      switch (address[0], address[1]) {
      case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31): return true
      default: return false
      }
    }
    guard address.count == 16 else { return false }
    let loopback = [UInt8](repeating: 0, count: 15) + [1]
    if address == loopback || (address[0] == 0xFE && address[1] & 0xC0 == 0x80) || address[0] & 0xFE == 0xFC { return true }
    // Devices at home often have global IPv6 addresses, which share the network's first 64 bits with the server's.
    return networks().contains { network in
      network.address.count == 16 && network.address != loopback && !(network.address[0] == 0xFE && network.address[1] & 0xC0 == 0x80)
        && Self.sharesPrefix(address, network.address, bits: max(64, min(network.prefix, 128)))
    }
  }

  /// Tailscale's addresses: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
  static func isVPN(_ address: [UInt8]) -> Bool {
    if address.count == 4 { return address[0] == 100 && (64...127).contains(address[1]) }
    return address.count == 16 && address.prefix(6).elementsEqual([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0])
  }

  static func sharesPrefix(_ a: [UInt8], _ b: [UInt8], bits: Int) -> Bool {
    guard a.count == b.count, bits <= a.count * 8 else { return false }
    for index in 0..<(bits / 8) where a[index] != b[index] { return false }
    let rest = bits % 8
    guard rest > 0 else { return true }
    let mask = UInt8(0xFF) << (8 - rest)
    return a[bits / 8] & mask == b[bits / 8] & mask
  }

  /// Addresses, `localhost`, the computer's own names and the names of `hosts` (`*.example.com` for every name under it).
  public func allows(host header: String?) -> Bool {
    guard var name = header?.lowercased(), !name.isEmpty, name.utf8.count <= 300 else { return false }
    if name.hasPrefix("[") {
      guard let close = name.firstIndex(of: "]") else { return false }
      let rest = name[name.index(after: close)...]
      guard rest.isEmpty || (rest.hasPrefix(":") && rest.dropFirst().allSatisfy(\.isNumber)) else { return false }
      return IPAddress.bytes(String(name[...close])) != nil
    }
    if let colon = name.firstIndex(of: ":") {
      guard name[name.index(after: colon)...].allSatisfy(\.isNumber) else { return false }
      name = String(name[..<colon])
    }
    if name.hasSuffix(".") { name.removeLast() }
    if IPAddress.bytes(name) != nil || name == "localhost" || ownNames.contains(name) { return true }
    return hosts.contains { pattern in
      guard pattern.hasPrefix("*.") else { return name == pattern }
      let suffix = pattern.dropFirst(1)
      return name.hasSuffix(suffix) && name.count > suffix.count
    }
  }
}

/// Waits that grow after every failed sign-in from one address, as remote control has them: 1, 2, 4 … seconds, at most 15
/// minutes. An hour without failures forgets them, and the list has at most 4,096 addresses.
public struct Waits: Sendable {
  private struct Entry: Sendable {
    var failures: Int
    var until: Double
    var last: Double
  }

  private var entries: [String: Entry] = [:]
  static let longest: Double = 900
  static let forgetAfter: Double = 3_600
  static let capacity = 4_096

  public init() {}

  /// The seconds left to wait, or nil when a try is allowed now.
  public func waiting(_ key: String, now: Double) -> Double? {
    guard let entry = entries[key], entry.until > now else { return nil }
    return entry.until - now
  }

  public mutating func failed(_ key: String, now: Double) {
    var entry = entries[key] ?? Entry(failures: 0, until: now, last: now)
    if now - entry.last > Self.forgetAfter { entry.failures = 0 }
    entry.failures += 1
    entry.last = now
    entry.until = now + min(Double(1 << min(entry.failures - 1, 12)), Self.longest)
    entries[key] = entry
    if entries.count > Self.capacity { prune(now) }
  }

  public mutating func succeeded(_ key: String) { entries[key] = nil }

  public func failures(_ key: String) -> Int { entries[key]?.failures ?? 0 }

  private mutating func prune(_ now: Double) {
    entries = entries.filter { now - $0.value.last < Self.forgetAfter }
    if entries.count > Self.capacity {
      let newest = entries.sorted { $0.value.last > $1.value.last }.prefix(Self.capacity / 2)
      entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }
  }
}

/// How many requests one address may send: 600 a minute, with 120 at once after a quiet time, which every program's polling
/// stays far below.
public struct RequestRate: Sendable {
  private struct Bucket: Sendable {
    var tokens: Double
    var last: Double
  }

  private var buckets: [String: Bucket] = [:]
  let capacity: Double
  let perSecond: Double

  public init(perMinute: Int = 600, burst: Int = 120) {
    capacity = Double(max(burst, 1))
    perSecond = Double(max(perMinute, 1)) / 60
  }

  public mutating func take(_ key: String, now: Double) -> Bool {
    var bucket = buckets[key] ?? Bucket(tokens: capacity, last: now)
    bucket.tokens = min(capacity, bucket.tokens + max(0, now - bucket.last) * perSecond)
    bucket.last = now
    guard bucket.tokens >= 1 else {
      buckets[key] = bucket
      return false
    }
    bucket.tokens -= 1
    buckets[key] = bucket
    if buckets.count > 4_096 {
      // Full buckets are the same as none.
      buckets = buckets.filter { $0.value.tokens + (now - $0.value.last) * perSecond < capacity }
    }
    return true
  }
}
