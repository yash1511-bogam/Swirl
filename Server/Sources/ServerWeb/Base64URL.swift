import Foundation

/// Base64url without padding (RFC 4648, section 5), as WebAuthn's JSON forms, the web page's invitations and its cookie have it.
/// Reading takes one spelling for each value only: no padding, no white space, no other letters, and the bits left over at the
/// end zero, so that two texts never stand for the same bytes.
public enum Base64URL {
  private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

  public static func encode(_ data: Data) -> String {
    let bytes = [UInt8](data)
    var text: [UInt8] = []
    text.reserveCapacity((bytes.count * 4 + 2) / 3)
    var index = 0
    while index < bytes.count {
      let count = min(3, bytes.count - index)
      var group: UInt32 = 0
      for offset in 0..<3 { group = group << 8 | UInt32(offset < count ? bytes[index + offset] : 0) }
      // Three bytes are four letters; one or two at the end are two or three.
      for letter in 0...count { text.append(alphabet[Int(group >> UInt32(18 - 6 * letter) & 0x3F)]) }
      index += 3
    }
    return String(decoding: text, as: UTF8.self)
  }

  public static func decode(_ text: String) -> Data? {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(text.utf8.count / 4 * 3 + 2)
    var group: UInt32 = 0, letters = 0
    for character in text.utf8 {
      guard let digit = value(of: character) else { return nil }
      group = group << 6 | UInt32(digit)
      letters += 1
      if letters == 4 {
        bytes += [UInt8(group >> 16), UInt8(group >> 8 & 0xFF), UInt8(group & 0xFF)]
        group = 0
        letters = 0
      }
    }
    switch letters {
    case 0: break
    case 2:
      guard group & 0x0F == 0 else { return nil }
      bytes.append(UInt8(group >> 4))
    case 3:
      guard group & 0x03 == 0 else { return nil }
      bytes += [UInt8(group >> 10), UInt8(group >> 2 & 0xFF)]
    // A single letter at the end can't be a whole byte.
    default: return nil
    }
    return Data(bytes)
  }

  private static func value(of letter: UInt8) -> UInt8? {
    switch letter {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"): return letter - UInt8(ascii: "A")
    case UInt8(ascii: "a")...UInt8(ascii: "z"): return letter - UInt8(ascii: "a") + 26
    case UInt8(ascii: "0")...UInt8(ascii: "9"): return letter - UInt8(ascii: "0") + 52
    case UInt8(ascii: "-"): return 62
    case UInt8(ascii: "_"): return 63
    default: return nil
    }
  }
}
