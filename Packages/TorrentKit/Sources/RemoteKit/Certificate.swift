#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The certificate that carries a device's key through TLS. Nobody vouches for it: the other side pins the key itself, as the
/// SHA-256 of its SubjectPublicKeyInfo, so the certificate only has to be well-formed. Every system's TLS can take it: X.509
/// version 3, ECDSA with P-256 and SHA-256, the name "Swirl", and valid until the end of 9999 (RFC 5280, 4.1.2.5).
public enum RemoteCertificate {
  /// The SubjectPublicKeyInfo of a P-256 key, from its X9.63 form (65 bytes: 04, X, Y).
  public static func subjectPublicKeyInfo(x963 point: Data) -> Data? {
    guard point.count == 65, point.first == 4 else { return nil }
    return publicKeyPrefix + point
  }

  /// What's pinned: the SHA-256 of the SubjectPublicKeyInfo.
  public static func fingerprint(x963 point: Data) -> Data? {
    subjectPublicKeyInfo(x963: point).map { Data(SHA256.hash(data: $0)) }
  }

  /// The fingerprint as people compare it: in groups of four hexadecimal digits.
  public static func shown(_ fingerprint: Data) -> String {
    let hex = Array(fingerprint.hex.uppercased())
    return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<min($0 + 4, hex.count)]) }.joined(separator: " ")
  }

  /// A new self-signed certificate.
  /// - Parameter sign: Signs the bytes with the key's private half: ECDSA with SHA-256, the signature in DER.
  public static func make(x963 point: Data, now: Date = Date(), serial: Data? = nil, sign: (Data) throws -> Data) throws -> Data {
    let serial = serial ?? .random(16)
    guard let publicKey = subjectPublicKeyInfo(x963: point), serial.count == 16 else { throw RemoteError.invalidArgument("key") }
    var number = [UInt8](serial)
    // Positive, and without a leading zero.
    number[0] = number[0] & 0x7F | 0x40
    let name = DER.sequence(DER.set(DER.sequence(DER.tlv(0x06, Data([0x55, 0x04, 0x03])), DER.tlv(0x0C, Data("Swirl".utf8)))))
    let validity = DER.sequence(DER.time(now.addingTimeInterval(-86_400)), DER.tlv(0x18, Data("99991231235959Z".utf8)))
    let extensions = DER.tlv(
      0xA3,
      DER.sequence(
        // Basic constraints, critical: not a certificate authority.
        DER.sequence(DER.tlv(0x06, Data([0x55, 0x1D, 0x13])), Data([0x01, 0x01, 0xFF]), DER.tlv(0x04, DER.sequence())),
        // Key usage, critical: signatures only.
        DER.sequence(DER.tlv(0x06, Data([0x55, 0x1D, 0x0F])), Data([0x01, 0x01, 0xFF]), DER.tlv(0x04, Data([0x03, 0x02, 0x07, 0x80]))),
        // Extended key usage: server and client.
        DER.sequence(
          DER.tlv(0x06, Data([0x55, 0x1D, 0x25])),
          DER.tlv(
            0x04,
            DER.sequence(
              DER.tlv(0x06, Data([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])), DER.tlv(0x06, Data([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02])))))
      ))
    let tbs = DER.sequence(
      DER.tlv(0xA0, DER.tlv(0x02, Data([0x02]))), DER.tlv(0x02, Data(number)), signatureAlgorithm, name, validity, name, publicKey, extensions)
    let signature = try sign(tbs)
    return DER.sequence(tbs, signatureAlgorithm, DER.tlv(0x03, Data([0x00]) + signature))
  }

  /// 30 59 30 13, the OIDs of an EC key and of P-256, and the bit string's header.
  static let publicKeyPrefix = Data([
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07,
    0x03, 0x42, 0x00,
  ])

  /// ECDSA with SHA-256.
  static let signatureAlgorithm = DER.sequence(DER.tlv(0x06, Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])))
}

/// The few parts of DER (X.690) that a certificate needs.
enum DER {
  static func tlv(_ tag: UInt8, _ content: Data) -> Data { Data([tag]) + length(content.count) + content }

  static func sequence(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }

  static func set(_ parts: Data...) -> Data { tlv(0x31, parts.reduce(Data(), +)) }

  static func length(_ count: Int) -> Data {
    guard count >= 0x80 else { return Data([UInt8(count)]) }
    var bytes: [UInt8] = []
    var rest = count
    while rest > 0 {
      bytes.insert(UInt8(rest & 0xFF), at: 0)
      rest >>= 8
    }
    return Data([0x80 | UInt8(bytes.count)] + bytes)
  }

  /// UTCTime until 2049, GeneralizedTime after, as RFC 5280 asks.
  static func time(_ date: Date) -> Data {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    func two(_ value: Int?) -> String {
      let text = String((value ?? 0) % 100)
      return text.count == 1 ? "0" + text : text
    }
    let year = parts.year ?? 2000
    let rest = two(parts.month) + two(parts.day) + two(parts.hour) + two(parts.minute) + two(parts.second) + "Z"
    return year < 2050 ? tlv(0x17, Data((two(year) + rest).utf8)) : tlv(0x18, Data((String(year) + rest).utf8))
  }
}

/// A key that's kept as bytes, for systems without a keychain: Linux keeps it encrypted in a file of its own (Docs/REMOTE.md).
/// Apple's systems use `RemoteIdentity`, whose key never leaves the keychain.
public struct SoftwareKey: Sendable {
  public let rawRepresentation: Data
  /// The SHA-256 of its SubjectPublicKeyInfo.
  public let fingerprint: Data

  public init() {
    let key = P256.Signing.PrivateKey()
    rawRepresentation = key.rawRepresentation
    fingerprint = RemoteCertificate.fingerprint(x963: key.publicKey.x963Representation) ?? Data()
  }

  public init(rawRepresentation: Data) throws {
    let key = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
    self.rawRepresentation = rawRepresentation
    fingerprint = RemoteCertificate.fingerprint(x963: key.publicKey.x963Representation) ?? Data()
  }

  /// A self-signed certificate in DER for this key.
  public func certificate(now: Date = Date()) throws -> Data {
    let key = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
    return try RemoteCertificate.make(x963: key.publicKey.x963Representation, now: now) { try key.signature(for: $0).derRepresentation }
  }
}
