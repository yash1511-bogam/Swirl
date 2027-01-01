import Foundation

// Small pieces that the rest of remote control shares.

extension Data {
  /// Lower-case hexadecimal, two characters for each byte.
  var hex: String {
    let digits = Array("0123456789abcdef".utf8)
    var text = [UInt8]()
    text.reserveCapacity(count * 2)
    for byte in self {
      text.append(digits[Int(byte >> 4)])
      text.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: text, as: UTF8.self)
  }

  init?(hex text: String) {
    let characters = Array(text.utf8)
    guard characters.count.isMultiple(of: 2) else { return nil }
    var bytes = [UInt8]()
    bytes.reserveCapacity(characters.count / 2)
    var index = 0
    while index < characters.count {
      guard let high = Self.nibble(characters[index]), let low = Self.nibble(characters[index + 1]) else { return nil }
      bytes.append(high << 4 | low)
      index += 2
    }
    self.init(bytes)
  }

  private static func nibble(_ character: UInt8) -> UInt8? {
    switch character {
    case 0x30...0x39: character - 0x30
    case 0x41...0x46: character - 0x41 + 10
    case 0x61...0x66: character - 0x61 + 10
    default: nil
    }
  }

  /// Base64 for addresses (RFC 4648, section 5): "-" and "_" instead of "+" and "/", and no "=" at the end.
  var base64URL: String {
    base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  init?(base64URL text: String) {
    guard text.utf8.allSatisfy({ $0.isBase64URL }) else { return nil }
    var standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    switch standard.utf8.count % 4 {
    case 0: break
    case 2: standard += "=="
    case 3: standard += "="
    default: return nil
    }
    self.init(base64Encoded: standard)
  }

  /// Compares without stopping at the first difference, so how long it takes says nothing about where they differ.
  func matches(_ other: Data) -> Bool {
    guard count == other.count else { return false }
    var difference: UInt8 = 0
    for (left, right) in zip(self, other) { difference |= left ^ right }
    return difference == 0
  }

  static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in generator.next() as UInt8 })
  }
}

extension UInt8 {
  fileprivate var isBase64URL: Bool {
    switch self {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
    default: false
    }
  }
}

enum Text {
  /// Text from another device as it may be shown: without control and direction characters, which could make a name look like
  /// another one, and not longer than `limit` characters.
  static func clean(_ text: String, limit: Int) -> String {
    let kept = text.unicodeScalars.filter { scalar in
      // Joiners are part of some scripts and of emoji made of several.
      if scalar.value == 0x200C || scalar.value == 0x200D { return true }
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return false
      default: return true
      }
    }
    var result = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
    if result.count > limit { result = String(result.prefix(limit)) }
    return result
  }
}
