import Foundation

/// An address in numbers, as blocklists and bans look it up: IPv4 in 32 bits, IPv6 in 128. An IPv4 address inside an IPv6
/// one (`::ffff:192.0.2.1`) is that IPv4 address, so that both ways of writing it are the same.
///
/// It's read straight from the text's bytes, without making anything on the heap, because every connection, datagram and
/// arrival is looked up.
enum AddressKey: Sendable, Hashable, CustomStringConvertible {
  case v4(UInt32)
  case v6(UInt128)

  /// Reads `192.0.2.1`, `2001:db8::1`, `[2001:db8::1]` and `fe80::1%en0`. A name is nil.
  init?(_ host: String) {
    var host = host
    let parsed = host.withUTF8 { Self.parse(UnsafeRawBufferPointer($0)) }
    guard let parsed else { return nil }
    self = parsed
  }

  /// The same from bytes, such as a line of a list.
  static func parse(_ bytes: UnsafeRawBufferPointer) -> AddressKey? {
    guard !bytes.isEmpty, bytes.count <= 64 else { return nil }
    if bytes.contains(UInt8(ascii: ":")) {
      guard let value = parseIPv6(bytes) else { return nil }
      return AddressKey(ipv6: value)
    }
    return parseIPv4(bytes).map(AddressKey.v4)
  }

  /// IPv6, unless it's an IPv4 address written as one.
  init(ipv6 value: UInt128) {
    if value >> 32 == 0xFFFF { self = .v4(UInt32(truncatingIfNeeded: value)) } else { self = .v6(value) }
  }

  var family: AddressFamily {
    if case .v4 = self { return .ipv4 }
    return .ipv6
  }

  // MARK: Kinds of address

  var description: String {
    switch self {
    case .v4(let value): return "\(value >> 24).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    case .v6(let value):
      let bytes = (0..<16).map { UInt8(truncatingIfNeeded: value >> (120 - 8 * $0)) }
      return PeerAddress.ipv6Text(bytes) ?? "::"
    }
  }

  var isLoopback: Bool {
    switch self {
    case .v4(let value): value >> 24 == 127
    case .v6(let value): value == 1
    }
  }

  /// Only means something on one network: 10/8, 172.16/12, 192.168/16, link-local and IPv6's unique local fc00::/7.
  var isLocalNetwork: Bool {
    switch self {
    case .v4(let value): value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8 || value >> 16 == 0xA9FE
    case .v6(let value): value >> 121 == 0x7E || value >> 118 == 0x3FA
    }
  }

  /// Addresses that are only ever used in examples and tests, never by anyone on the internet: 192.0.2/24, 198.51.100/24,
  /// 203.0.113/24 and 2001:db8::/32.
  var isDocumentation: Bool {
    switch self {
    case .v4(let value): value >> 8 == 0xC0_0002 || value >> 8 == 0xC6_3364 || value >> 8 == 0xCB_0071
    case .v6(let value): value >> 96 == 0x2001_0DB8
    }
  }

  /// The range that carriers share among many customers (100.64/10, RFC 6598). Someone there is never alone on the address.
  var isCarrierShared: Bool {
    if case .v4(let value) = self { return value >> 22 == 0x191 }
    return false
  }

  /// Never on a list: this device, the local network and examples. A list is about strangers on the internet, and some
  /// lists name these ranges as "reserved", which would cut off the home network or what the route asks to try things.
  var isExemptFromLists: Bool { isLoopback || isLocalNetwork || isDocumentation }

  // MARK: Reading

  /// `1.2.3.4`, with up to three digits a part, also with zeros in front as the DAT lists write them (`001.002.003.004`).
  static func parseIPv4(_ bytes: UnsafeRawBufferPointer) -> UInt32? {
    var value: UInt32 = 0
    var part: UInt32 = 0
    var digits = 0
    var dots = 0
    for byte in bytes {
      if byte >= 0x30, byte <= 0x39 {
        guard digits < 3 else { return nil }
        part = part * 10 + UInt32(byte - 0x30)
        digits += 1
      } else if byte == UInt8(ascii: ".") {
        guard digits > 0, dots < 3, part <= 255 else { return nil }
        value = value << 8 | part
        part = 0
        digits = 0
        dots += 1
      } else {
        return nil
      }
    }
    guard dots == 3, digits > 0, part <= 255 else { return nil }
    return value << 8 | part
  }

  /// RFC 4291's ways of writing IPv6: eight groups, `::` for zeros once, an IPv4 address in the last two, in brackets, and
  /// with a zone after `%`, which is left out.
  static func parseIPv6(_ whole: UnsafeRawBufferPointer) -> UInt128? {
    var end = whole.firstIndex(of: UInt8(ascii: "%")) ?? whole.count
    var start = 0
    if end >= 2, whole[0] == UInt8(ascii: "["), whole[end - 1] == UInt8(ascii: "]") {
      start = 1
      end -= 1
    }
    guard end - start >= 2, end - start <= 45 else { return nil }
    let colon = UInt8(ascii: ":")
    var head: UInt128 = 0
    var headCount = 0
    var tail: UInt128 = 0
    var tailCount = 0
    var isCompressed = false
    var index = start
    func add(_ group: UInt128) -> Bool {
      if isCompressed {
        tail = tail << 16 | group
        tailCount += 1
      } else {
        head = head << 16 | group
        headCount += 1
      }
      return headCount + tailCount <= 8
    }
    if whole[index] == colon {
      guard whole[index + 1] == colon else { return nil }
      isCompressed = true
      index += 2
    }
    while index < end {
      let groupStart = index
      var group: UInt128 = 0
      var digits = 0
      while index < end, let digit = hexDigit(whole[index]) {
        guard digits < 4 else { return nil }
        group = group << 4 | UInt128(digit)
        digits += 1
        index += 1
      }
      if index < end, whole[index] == UInt8(ascii: ".") {
        // An IPv4 address, which can only be the end.
        guard let four = parseIPv4(UnsafeRawBufferPointer(rebasing: whole[groupStart..<end])) else { return nil }
        guard add(UInt128(four >> 16)), add(UInt128(four & 0xFFFF)) else { return nil }
        index = end
        break
      }
      guard digits > 0, add(group) else { return nil }
      if index == end { break }
      guard whole[index] == colon else { return nil }
      index += 1
      if index < end, whole[index] == colon {
        guard !isCompressed else { return nil }
        isCompressed = true
        index += 1
      } else if index == end {
        // A lone colon at the end.
        return nil
      }
    }
    if isCompressed {
      guard headCount + tailCount <= 7 else { return nil }
      return headCount == 0 ? tail : head << (16 * (8 - headCount)) | tail
    }
    return headCount == 8 ? head : nil
  }

  @inline(__always)
  private static func hexDigit(_ byte: UInt8) -> UInt8? {
    switch byte {
    case 0x30...0x39: byte - 0x30
    case 0x41...0x46: byte - 0x41 + 10
    case 0x61...0x66: byte - 0x61 + 10
    default: nil
    }
  }
}
