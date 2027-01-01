import Foundation

/// A first look at what a TLS server sends, before the library reads it (`TLSStream`): records as RFC 8446 (section 5.1) and
/// RFC 5246 (section 6.2) have them, none longer than they allow, and at most `handshakeLimit` bytes before the handshake is done.
/// Something that isn't TLS at all, such as an HTTP proxy's answer, shows at its first byte. On the way it notes what tells why
/// a handshake failed: the version the server chose, and an alert it sent before anything was encrypted.
struct TLSRecords: Sendable {
  enum Problem: Error, Sendable, Hashable {
    /// Not a TLS record: another protocol answers.
    case notTLS
    /// A record longer than TLS allows.
    case tooLong
    /// More than a handshake needs, before it's done.
    case tooMuch
  }

  /// The longest record TLS 1.2 allows, 2^14 bytes and 2048 for the cipher, which is more than TLS 1.3 allows.
  static let recordLimit = 16_384 + 2_048
  /// Certificates with their chain and room to spare: the library itself takes at most 100 KB of certificates.
  static let handshakeLimit = 256 << 10

  /// The version in the server's ServerHello (legacy_version): 0x0303 for TLS 1.2 and 1.3, less for older ones.
  private(set) var serverVersion: UInt16?
  /// The description of an alert that came before encryption started, such as 70 for protocol_version.
  private(set) var alert: UInt8?
  /// What came while the handshake ran.
  private(set) var handshakeBytes = 0
  private var isHandshaking = true
  /// The record header read so far, and how much of its record is still to come.
  private var header: [UInt8] = []
  private var left = 0
  private var type: UInt8 = 0
  /// The first bytes of a record that's looked into: the first handshake record, or an alert in plaintext.
  private var start: [UInt8] = []
  private var looksInside = false
  private var sawHandshake = false

  /// change_cipher_spec, alert, handshake and application_data. Heartbeats (24) and anything newer aren't taken.
  private static let types: Set<UInt8> = [20, 21, 22, 23]

  /// The handshake is done: from now on only the records' shape counts.
  mutating func handshakeEnded() { isHandshaking = false }

  /// Looks at the next bytes from the server, in the order they came.
  mutating func check(_ bytes: Data) throws {
    if isHandshaking {
      handshakeBytes += bytes.count
      guard handshakeBytes <= Self.handshakeLimit else { throw Problem.tooMuch }
    }
    var index = bytes.startIndex
    while index < bytes.endIndex {
      guard left == 0 else {
        let taken = min(left, bytes.endIndex - index)
        if looksInside, start.count < 6 {
          start += bytes[index..<index + min(taken, 6 - start.count)]
          note()
        }
        index += taken
        left -= taken
        continue
      }
      let byte = bytes[index]
      index += 1
      switch header.count {
      case 0: guard Self.types.contains(byte) else { throw Problem.notTLS }
      // The major version is 3 from SSL 3.0 to TLS 1.3, and the minor one at most 4.
      case 1: guard byte == 3 else { throw Problem.notTLS }
      case 2: guard byte <= 4 else { throw Problem.notTLS }
      default: break
      }
      header.append(byte)
      guard header.count == 5 else { continue }
      type = header[0]
      left = Int(header[3]) << 8 | Int(header[4])
      header = []
      guard left <= Self.recordLimit else { throw Problem.tooLong }
      // The first handshake record begins with ServerHello and its version; an alert in plaintext has exactly two bytes.
      looksInside = isHandshaking && ((type == 22 && !sawHandshake) || (type == 21 && left == 2 && alert == nil))
      if type == 22 { sawHandshake = true }
      start = []
    }
  }

  private mutating func note() {
    // msg_type 2 (server_hello), three bytes of length, then the version.
    if type == 22, serverVersion == nil, start.count >= 6, start[0] == 2 { serverVersion = UInt16(start[4]) << 8 | UInt16(start[5]) }
    if type == 21, alert == nil, start.count >= 2 { alert = start[1] }
  }
}
