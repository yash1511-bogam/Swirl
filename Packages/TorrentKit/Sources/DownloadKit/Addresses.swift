#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Synchronization

/// A numeric IPv4 or IPv6 address.
struct IPAddress: Hashable, Sendable, CustomStringConvertible {
  /// 4 or 16 of them.
  let bytes: [UInt8]
  /// An IPv6 address with a zone (`fe80::1%en0`) only counts on one network.
  var hasZone = false

  init(bytes: [UInt8]) { self.bytes = bytes }

  /// Reads a host written as numbers, the way the system's name lookup takes it: also "127.1", "2130706433", "0x7f.1" and
  /// "0177.0.0.1", which only look like names. Nil for a name.
  init?(_ host: String) {
    var text = host
    if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
    if text.contains(":") {
      var zone = false
      if let mark = text.firstIndex(of: "%") {
        zone = true
        text = String(text[..<mark])
      }
      guard text.utf8.count <= 64 else { return nil }
      var address = in6_addr()
      guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
      self.init(bytes: withUnsafeBytes(of: address) { [UInt8]($0) })
      hasZone = zone
      return
    }
    if text.hasSuffix(".") { text.removeLast() }
    guard let bytes = Self.ipv4(text) else { return nil }
    self.init(bytes: bytes)
  }

  /// Whether a host's last part is a number, so that the system would take all of it as an address, or refuse it.
  static func looksNumeric(_ host: String) -> Bool {
    var text = host.lowercased()
    if text.hasSuffix(".") { text.removeLast() }
    guard let last = text.split(separator: ".", omittingEmptySubsequences: false).last, !last.isEmpty else { return false }
    if last.hasPrefix("0x") { return last.dropFirst(2).allSatisfy(\.isHexDigit) }
    return last.allSatisfy(\.isASCII) && last.allSatisfy(\.isNumber)
  }

  /// inet_aton's forms: up to four parts, each in decimal, octal (a leading 0) or hexadecimal (0x), the last filling what's left.
  private static func ipv4(_ text: String) -> [UInt8]? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(parts.count) else { return nil }
    var values: [UInt64] = []
    for part in parts {
      guard let value = number(part) else { return nil }
      values.append(value)
    }
    guard let last = values.last, values.dropLast().allSatisfy({ $0 <= 255 }) else { return nil }
    let lastBits = UInt64(8 * (5 - parts.count))
    guard last < (UInt64(1) << lastBits) else { return nil }
    var address = UInt32(truncatingIfNeeded: last)
    for (index, value) in values.dropLast().enumerated() { address |= UInt32(value) << UInt32(24 - 8 * index) }
    return [UInt8(address >> 24), UInt8(address >> 16 & 0xFF), UInt8(address >> 8 & 0xFF), UInt8(address & 0xFF)]
  }

  private static func number(_ text: Substring) -> UInt64? {
    guard !text.isEmpty, text.utf8.count <= 24 else { return nil }
    if text.hasPrefix("0x") || text.hasPrefix("0X") {
      let digits = text.dropFirst(2)
      guard digits.allSatisfy(\.isHexDigit) else { return nil }
      return digits.isEmpty ? 0 : UInt64(digits, radix: 16)
    }
    guard text.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else { return nil }
    if text.count > 1, text.hasPrefix("0") {
      guard text.utf8.allSatisfy({ $0 <= UInt8(ascii: "7") }) else { return nil }
      return UInt64(text.dropFirst(), radix: 8)
    }
    return UInt64(text)
  }

  var isIPv4: Bool { bytes.count == 4 }

  /// An IPv4 address written as IPv6 (`::ffff:192.0.2.1`) is that IPv4 address: a connection to it goes there.
  var unmapped: IPAddress {
    guard bytes.count == 16, bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF else { return self }
    return IPAddress(bytes: Array(bytes[12...]))
  }

  /// Whether it's somewhere on the internet, and not this device, the same network or something that isn't a single machine.
  var isPublic: Bool {
    if hasZone { return false }
    if isIPv4 { return Self.isPublicIPv4(bytes) }
    let b = bytes
    guard b.count == 16 else { return false }
    // IPv4 inside IPv6 counts as that IPv4 address: mapped (::ffff:0:0/96), NAT64 (64:ff9b::/96) and 6to4 (2002::/16).
    if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF { return Self.isPublicIPv4(Array(b[12...])) }
    // ::, ::1 and the old IPv4-compatible form.
    if b[0..<12].allSatisfy({ $0 == 0 }) { return false }
    if b[0] == 0x00, b[1] == 0x64, b[2] == 0xFF, b[3] == 0x9B {
      if b[4..<12].allSatisfy({ $0 == 0 }) { return Self.isPublicIPv4(Array(b[12...])) }
      // 64:ff9b:1::/48 is for use inside one network.
      return !(b[4] == 0 && b[5] == 1)
    }
    if b[0] == 0x20, b[1] == 0x02 { return Self.isPublicIPv4(Array(b[2..<6])) }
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

  var description: String {
    if isIPv4 { return bytes.map(String.init).joined(separator: ".") }
    var address = in6_addr()
    withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
    guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return "::" }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}

/// Which addresses links may lead to.
enum AddressRules {
  /// Names that only mean something in the same network, or on this device. A single word, like "router" or "nas", is one too.
  static func isLocalName(_ host: String) -> Bool {
    let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    if name.isEmpty || !name.contains(".") { return true }
    let endings = ["localhost", "local", "home.arpa", "internal", "lan", "home", "localdomain", "intranet", "corp", "private"]
    return endings.contains { name == $0 || name.hasSuffix("." + $0) }
  }

  /// Ports of other kinds of services, which a web request could be used to talk to. Browsers refuse them too
  /// (the Fetch standard's "bad ports").
  static let blockedPorts: Set<Int> = [
    0, 1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95, 101, 102, 103, 104, 109, 110, 111, 113, 115,
    117, 119, 123, 135, 137, 139, 143, 161, 179, 389, 427, 465, 512, 513, 514, 515, 526, 530, 531, 532, 540, 548, 554, 556, 563, 587,
    601, 636, 989, 990, 993, 995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669,
    6679, 6697, 10080,
  ]

  /// The host of an address as it's compared: lower case, without brackets and a final dot.
  static func host(of url: URL) -> String? {
    guard var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    while host.hasSuffix(".") { host.removeLast() }
    return host.isEmpty ? nil : host
  }
}

/// What the check found out about an address.
struct CheckedAddress: Sendable {
  var host: String
  /// Whether it's on this device or in the same network. Only an address the person typed may be.
  var isLocal: Bool
}

/// Decides whether an address may be visited, before every request and after every redirect. Names are looked up again
/// each time, so a name that leads somewhere else by now is caught too.
struct AddressGuard: Sendable {
  let network: any DownloadNetwork

  /// - Parameter allowsLocal: The person typed it, or was led there from an address in the same network that they typed.
  func check(_ url: URL, allowsLocal: Bool) async throws -> CheckedAddress {
    guard let scheme = url.scheme?.lowercased() else { throw DownloadError.notWebAddress }
    guard scheme == "http" || scheme == "https" else {
      throw scheme.isEmpty || scheme.utf8.count > 32 ? DownloadError.notWebAddress : DownloadError.unsupported(scheme: scheme)
    }
    return try await checkServer(of: url, allowsLocal: allowsLocal, blocksPorts: true)
  }

  /// The same for a server of another kind, such as SFTP's, whose code checks its scheme itself. Its port is its own, so only
  /// a web request is kept from the ports of other services.
  func checkServer(of url: URL, allowsLocal: Bool, blocksPorts: Bool = false) async throws -> CheckedAddress {
    guard let host = AddressRules.host(of: url), host.utf8.count <= 253 else { throw DownloadError.notWebAddress }
    if let port = url.port {
      guard (1...65535).contains(port) else { throw DownloadError.notWebAddress }
      if blocksPorts, !allowsLocal, AddressRules.blockedPorts.contains(port) { throw DownloadError.blockedPort(port) }
    }
    if let address = IPAddress(host) {
      let isLocal = !address.isPublic || isThisDevice(address)
      if isLocal, !allowsLocal { throw DownloadError.localAddress(host: host) }
      // Asked in the form lists write it, however the link wrote it ("134744072" is 8.8.8.8).
      if let why = network.refusal(of: address.unmapped.description) { throw DownloadError.network(reason: why) }
      return CheckedAddress(host: host, isLocal: isLocal)
    }
    // A number the system would read in a way of its own, such as "1.2.3.999".
    if IPAddress.looksNumeric(host) { throw DownloadError.notWebAddress }
    guard host.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F && !"%/\\@".unicodeScalars.contains($0) }) else {
      throw DownloadError.notWebAddress
    }
    var isLocal = AddressRules.isLocalName(host)
    if isLocal, !allowsLocal { throw DownloadError.localAddress(host: host) }
    let found: [String]?
    do {
      found = try await network.addresses(of: host)
    } catch let error as DownloadError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw DownloadError.hostNotFound(host: host)
    }
    if let found {
      let addresses = found.prefix(64).compactMap { IPAddress($0) }
      guard !addresses.isEmpty else { throw DownloadError.hostNotFound(host: host) }
      // The system may take any of them, so one in the same network is enough to refuse the name.
      if addresses.contains(where: { !$0.isPublic || isThisDevice($0) }) {
        isLocal = true
        if !allowsLocal { throw DownloadError.localAddress(host: host) }
      }
      // And one that may not be visited for another reason.
      for address in addresses {
        if let why = network.refusal(of: address.unmapped.description) { throw DownloadError.network(reason: why) }
      }
    }
    return CheckedAddress(host: host, isLocal: isLocal)
  }

  /// Checks the address the system says a connection went to, which may differ from what was looked up a moment before.
  func checkPeer(_ peer: String?, of host: String, allowsLocal: Bool) throws {
    guard network.connectsDirectly, let peer, let address = IPAddress(peer) else { return }
    if let why = network.refusal(of: address.unmapped.description) { throw DownloadError.network(reason: why) }
    guard !allowsLocal else { return }
    if !address.isPublic || isThisDevice(address) { throw DownloadError.localAddress(host: host) }
  }

  /// Also in the IPv6 form of one of its IPv4 addresses, which reaches the same place.
  private func isThisDevice(_ address: IPAddress) -> Bool {
    let own = address.unmapped.bytes
    return network.deviceAddresses().contains { IPAddress($0).map { $0.unmapped.bytes == own } ?? false }
  }
}

/// This device's own addresses, on every network it's in. Read again every few seconds, since networks come and go.
enum DeviceAddresses {
  private static let known = Mutex<(addresses: [String], read: ContinuousClock.Instant?)>(([], nil))

  static func current() -> [String] {
    let now = ContinuousClock.now
    if let cached = known.withLock({ state -> [String]? in
      guard let read = state.read, now - read < .seconds(10) else { return nil }
      return state.addresses
    }) {
      return cached
    }
    let addresses = read()
    known.withLock { $0 = (addresses, now) }
    return addresses
  }

  private static func read() -> [String] {
    #if canImport(Darwin) || os(Linux)
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(first) }
    var found: [String] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor, found.count < 256 {
      if let raw = entry.pointee.ifa_addr, let address = address(raw) { found.append(address.description) }
      cursor = entry.pointee.ifa_next
    }
    return found
    #else
    // Android's app hands its addresses over through its network (`DownloadNetwork.deviceAddresses`).
    return []
    #endif
  }

  static func address(_ raw: UnsafeMutablePointer<sockaddr>) -> IPAddress? {
    switch Int32(raw.pointee.sa_family) {
    case AF_INET:
      let ip = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
      return IPAddress(bytes: [UInt8(ip >> 24), UInt8(ip >> 16 & 0xFF), UInt8(ip >> 8 & 0xFF), UInt8(ip & 0xFF)])
    case AF_INET6:
      let bytes = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { [UInt8]($0) } }
      return IPAddress(bytes: bytes)
    default:
      return nil
    }
  }
}

/// An answer that whoever comes first gives: a result, a time limit or a cancellation. It's taken exactly once.
final class Once<Value: Sendable>: Sendable {
  private enum Step {
    case waiting
    case ready(CheckedContinuation<Value, any Error>)
    case done(Result<Value, any Error>)
    case over
  }
  private let step = Mutex(Step.waiting)

  func wait() async throws -> Value {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
        let result = step.withLock { step -> Result<Value, any Error>? in
          switch step {
          case .waiting:
            step = .ready(continuation)
            return nil
          case .done(let result):
            step = .over
            return result
          case .ready, .over:
            return .failure(CancellationError())
          }
        }
        if let result { continuation.resume(with: result) }
      }
    } onCancel: {
      finish(.failure(CancellationError()))
    }
  }

  func finish(_ result: Result<Value, any Error>) {
    let continuation = step.withLock { step -> CheckedContinuation<Value, any Error>? in
      switch step {
      case .waiting:
        step = .done(result)
        return nil
      case .ready(let continuation):
        step = .over
        return continuation
      case .done, .over:
        return nil
      }
    }
    continuation?.resume(with: result)
  }
}
