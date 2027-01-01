#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The codes of an authenticator app (RFC 6238, TOTP, over RFC 4226's HOTP), as the web page asks for them with a password
/// (Docs/REMOTE.md, "Signing in"): HMAC-SHA-1 of the number of 30-second steps since 1970, six digits, which is what every
/// authenticator app makes unless told otherwise. A code works one step either side of now, for clocks that are a little
/// off, and the code of each step only once.
public enum TOTP {
  public static let digits = 6
  public static let period: Int64 = 30
  /// 160 bits, the length of SHA-1's output, as RFC 4226 recommends.
  public static let secretLength = 20

  /// A new secret for an authenticator app.
  public static func secret() -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<secretLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
  }

  /// The step a moment is in: whole periods since 1970.
  public static func step(at time: Date) -> Int64 {
    let seconds = time.timeIntervalSince1970
    guard seconds.isFinite, seconds >= 0 else { return 0 }
    return Int64((seconds / Double(period)).rounded(.down))
  }

  /// The code of a step (RFC 4226, section 5.3: the dynamic truncation of the HMAC, the last `digits` digits of it).
  public static func code(secret: Data, step: Int64, digits: Int = TOTP.digits) -> String {
    let count = min(max(digits, 1), 9)
    var counter = UInt64(bitPattern: step).bigEndian
    let message = withUnsafeBytes(of: &counter) { Data($0) }
    let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    let offset = Int(mac[mac.count - 1] & 0x0F)
    let binary = UInt32(mac[offset] & 0x7F) << 24 | UInt32(mac[offset + 1]) << 16 | UInt32(mac[offset + 2]) << 8 | UInt32(mac[offset + 3])
    var modulus: UInt32 = 1
    for _ in 0..<count { modulus *= 10 }
    let text = String(binary % modulus)
    return String(repeating: "0", count: count - text.count) + text
  }

  /// The step whose code this is, from one before now to one after, and only one later than `used`, the step of the code that
  /// worked last: nil for any other code. Every candidate is compared, and each in constant time, so how long it takes says
  /// nothing about which one matched.
  public static func check(_ code: String, secret: Data, at time: Date, after used: Int64?) -> Int64? {
    let typed = Array(code.utf8)
    guard typed.count == digits, typed.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), !secret.isEmpty else { return nil }
    let now = step(at: time)
    var found: Int64?
    for candidate in [now - 1, now, now + 1] {
      let matches = equal(Array(self.code(secret: secret, step: candidate).utf8), typed)
      if matches, found == nil, used.map({ candidate > $0 }) ?? true { found = candidate }
    }
    return found
  }

  /// What an authenticator app reads from the QR code: `otpauth://totp/Swirl:<name>?secret=…&issuer=Swirl&…`.
  public static func uri(name: String, secret: Data, issuer: String = "Swirl") -> String {
    var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    allowed.insert(charactersIn: "-._~")
    let label = (issuer.addingPercentEncoding(withAllowedCharacters: allowed) ?? "Swirl") + ":" + (name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    let issued = issuer.addingPercentEncoding(withAllowedCharacters: allowed) ?? "Swirl"
    return "otpauth://totp/\(label)?secret=\(Base32.encode(secret))&issuer=\(issued)&algorithm=SHA1&digits=\(digits)&period=\(period)"
  }

  static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    var difference: UInt8 = 0
    for index in a.indices { difference |= a[index] ^ b[index] }
    return difference == 0
  }
}

/// Base32 (RFC 4648, section 6), which authenticator apps take their secrets in: upper-case letters and the digits 2 to 7,
/// without the padding they don't need.
public enum Base32 {
  private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

  public static func encode(_ data: Data) -> String {
    var output: [UInt8] = []
    output.reserveCapacity((data.count * 8 + 4) / 5)
    var buffer: UInt32 = 0
    var bits = 0
    for byte in data {
      buffer = buffer << 8 | UInt32(byte)
      bits += 8
      while bits >= 5 {
        output.append(alphabet[Int(buffer >> UInt32(bits - 5) & 0x1F)])
        bits -= 5
      }
      buffer &= (1 << UInt32(bits)) - 1
    }
    if bits > 0 { output.append(alphabet[Int(buffer << UInt32(5 - bits) & 0x1F)]) }
    return String(decoding: output, as: UTF8.self)
  }

  /// Reads Base32 in either case, with or without padding, and with the spaces people type between groups. Nil for anything
  /// else, such as bits left over that aren't zero.
  public static func decode(_ text: String) -> Data? {
    guard text.utf8.count <= 1024 else { return nil }
    var output = Data()
    var buffer: UInt32 = 0
    var bits = 0
    var isPadding = false
    for byte in text.utf8 {
      if byte == 0x20 || byte == 0x2D { continue }
      if byte == 0x3D {
        isPadding = true
        continue
      }
      guard !isPadding else { return nil }
      let value: UInt32
      switch byte {
      case 0x41...0x5A: value = UInt32(byte - 0x41)
      case 0x61...0x7A: value = UInt32(byte - 0x61)
      case 0x32...0x37: value = UInt32(byte - 0x32 + 26)
      default: return nil
      }
      buffer = buffer << 5 | value
      bits += 5
      if bits >= 8 {
        output.append(UInt8(buffer >> UInt32(bits - 8) & 0xFF))
        bits -= 8
        buffer &= (1 << UInt32(bits)) - 1
      }
    }
    // What's left is less than a byte, and has to be zeros.
    guard bits < 5, buffer == 0 else { return nil }
    return output
  }
}
