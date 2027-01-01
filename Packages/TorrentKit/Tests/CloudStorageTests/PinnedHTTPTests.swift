import Foundation
import Testing
@testable import CloudStorage

/// What Android's requests to a server with a certificate the person trusted decide (`PinnedHTTP`): which certificate it is,
/// the key that libcurl gets for it, and what's refused. The requests themselves need Android, or libcurl and a server with a
/// certificate of its own; how to try them is in Docs/BUILDING.md.
@Suite("Pinned HTTPS")
struct PinnedHTTPTests {
  /// DER, with the short and the long forms of lengths.
  private static func der(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
    let count = content.count
    let head: [UInt8] =
      count < 128 ? [tag, UInt8(count)] : count < 256 ? [tag, 0x81, UInt8(count)] : [tag, 0x82, UInt8(count >> 8), UInt8(count & 255)]
    return head + content
  }

  private static func name(_ text: String) -> [UInt8] {
    der(0x30, der(0x31, der(0x30, der(0x06, [0x55, 0x04, 0x03]) + der(0x0C, Array(text.utf8)))))
  }

  private static let algorithm = der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
  private static let publicKeyInfo = der(0x30, der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])) + der(0x03, [0x00, 0x04, 0x01, 0x02, 0x03]))
  private static let validity = der(0x30, der(0x17, Array("260101000000Z".utf8)) + der(0x17, Array("360101000000Z".utf8)))

  /// A certificate of version 3, whose subject is long enough for lengths of two bytes. Its signature isn't one: nothing here
  /// checks it, as libcurl doesn't for a pinned key either.
  private static let certificate: Data = {
    let signed = der(0x30, der(0xA0, der(0x02, [0x02])) + der(0x02, [0x07]) + algorithm + name("Swirl") + validity + name("NAS " + String(repeating: "x", count: 200)) + publicKeyInfo)
    return Data(der(0x30, signed + algorithm + der(0x03, [0x00, 0xAB, 0xCD])))
  }()

  /// Version 1 has no version field.
  private static let first: Data = {
    let signed = der(0x30, der(0x02, [0x07]) + algorithm + name("Swirl") + validity + name("Swirl") + publicKeyInfo)
    return Data(der(0x30, signed + algorithm + der(0x03, [0x00, 0xAB, 0xCD])))
  }()

  private static let fingerprint = "24:84:2C:73:0D:01:80:B9:DD:2B:9E:5E:AB:92:06:4B:8D:81:EC:2D:52:B9:3C:F1:88:2B:AD:19:58:EB:E3:3A"
  private static let key = "sha256//Zy3aPqVTS31pG/7CPDWTr6L58G504ZcSr/+VSHwoOpA="

  @Test func findsTheKeyOfACertificate() {
    #expect(Self.certificate.count == 336)
    #expect(PinnedHTTP.publicKeyInfo(of: Self.certificate) == Data(Self.publicKeyInfo))
    #expect(PinnedHTTP.publicKeyInfo(of: Self.first) == Data(Self.publicKeyInfo))
    #expect(PinnedHTTP.key(of: Self.certificate) == Self.key)
    #expect(PinnedHTTP.key(of: Self.first) == Self.key)
    #expect(ServerTrust.fingerprint(of: Self.certificate) == Self.fingerprint)
  }

  @Test func readsCurlsPEM() {
    let base64 = Self.certificate.base64EncodedString(options: .lineLength64Characters)
    let pem = "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    #expect(PinnedHTTP.certificate(fromPEM: pem) == Self.certificate)
    // What's around it doesn't matter.
    #expect(PinnedHTTP.certificate(fromPEM: "Subject:CN=NAS\n" + pem + "Issuer:CN=NAS") == Self.certificate)
    for broken in [
      "", pem.replacing("-----END CERTIFICATE-----", with: ""), pem.replacing("-----BEGIN CERTIFICATE-----", with: ""),
      "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----", "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----",
      "-----END CERTIFICATE-----\n\(base64)\n-----BEGIN CERTIFICATE-----",
      // Not DER of a SEQUENCE.
      "-----BEGIN CERTIFICATE-----\n\(Data("hello".utf8).base64EncodedString())\n-----END CERTIFICATE-----",
      "-----BEGIN CERTIFICATE-----\n" + String(repeating: "MIIB", count: 40_000) + "\n-----END CERTIFICATE-----",
    ] {
      #expect(PinnedHTTP.certificate(fromPEM: broken) == nil, "\(broken.prefix(80))")
    }
  }

  /// The same order as `ServerTrust`: the certificate the person trusted, what the system trusts, and nothing else.
  @Test func decidesLikeTheTrustOfApplesSystems() {
    #expect(PinnedHTTP.decision(certificate: Self.certificate, pinned: Self.fingerprint, systemTrusts: nil) == .pinned(key: Self.key))
    // Copied in small letters or with spaces, it's the same.
    let copied = Self.fingerprint.lowercased().replacing(":", with: " ")
    #expect(PinnedHTTP.decision(certificate: Self.certificate, pinned: copied, systemTrusts: false) == .pinned(key: Self.key))
    let other = String(repeating: "AB:", count: 31) + "AB"
    #expect(PinnedHTTP.decision(certificate: Self.certificate, pinned: other, systemTrusts: nil) == nil)
    #expect(PinnedHTTP.decision(certificate: Self.certificate, pinned: other, systemTrusts: true) == .system)
    #expect(PinnedHTTP.decision(certificate: Self.certificate, pinned: other, systemTrusts: false) == .refused(fingerprint: Self.fingerprint))
    // A certificate whose key can't be found is never pinned, even with the right fingerprint.
    let keyless = Data([0x30, 0x03, 0x30, 0x01, 0x02])
    #expect(PinnedHTTP.decision(certificate: keyless, pinned: ServerTrust.fingerprint(of: keyless), systemTrusts: false) == .refused(fingerprint: ServerTrust.fingerprint(of: keyless)))
  }

  /// A server hands over whatever it likes as its certificate. Every cut of a real one, and changed bytes, find no key or one
  /// that's inside what came, and nothing crashes.
  @Test func takesNothingFromDamagedCertificates() {
    let bytes = [UInt8](Self.certificate)
    for length in 0..<bytes.count { #expect(PinnedHTTP.publicKeyInfo(of: Data(bytes.prefix(length))) == nil, "cut at \(length)") }
    var generator = SeededGenerator(seed: 27)
    for _ in 0..<2_000 {
      var changed = bytes
      for _ in 0..<Int.random(in: 1...4, using: &generator) { changed[Int.random(in: 0..<changed.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
      if let found = PinnedHTTP.publicKeyInfo(of: Data(changed)) { #expect(found.count <= changed.count && found.first == 0x30) }
    }
    let hostile: [[UInt8]] = [
      [], [0x30], [0x30, 0x80, 0x00, 0x00], [0x30, 0x85, 0x01, 0x00, 0x00, 0x00, 0x00], [0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF],
      [0x30, 0x02, 0x30, 0x7F], [0x1F, 0x01, 0x00], [0x31, 0x03, 0x30, 0x01, 0x00], Array(repeating: 0x30, count: 100_000),
    ]
    for input in hostile { #expect(PinnedHTTP.publicKeyInfo(of: Data(input)) == nil, "\(input.prefix(8))") }
  }
}

/// The same numbers on every run and every machine.
private struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
