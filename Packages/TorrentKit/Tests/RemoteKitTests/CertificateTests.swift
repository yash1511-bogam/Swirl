#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
#if canImport(Security)
import Security
#endif
import Testing
@testable import RemoteKit

@Suite("Certificates")
struct CertificateTests {
  /// One element of DER: its tag, what it contains, and where the next one starts.
  private func element(_ data: [UInt8], at start: Int) throws -> (tag: UInt8, content: ArraySlice<UInt8>, end: Int) {
    var index = start
    let tag = data[index]
    index += 1
    var length = Int(data[index])
    index += 1
    if length & 0x80 != 0 {
      let count = length & 0x7F
      length = 0
      for _ in 0..<count {
        length = length << 8 | Int(data[index])
        index += 1
      }
    }
    try #require(index + length <= data.count)
    return (tag, data[index..<(index + length)], index + length)
  }

  @Test func pinsTheSubjectPublicKeyInfo() throws {
    let point = Data([0x04] + [UInt8](repeating: 7, count: 64))
    let info = try #require(RemoteCertificate.subjectPublicKeyInfo(x963: point))
    #expect(info.count == 91)
    #expect(info.prefix(4) == Data([0x30, 0x59, 0x30, 0x13]))
    #expect(RemoteCertificate.subjectPublicKeyInfo(x963: Data([0x02] + [UInt8](repeating: 7, count: 32))) == nil)
    #expect(RemoteCertificate.fingerprint(x963: point)?.count == 32)
    #expect(RemoteCertificate.shown(Data([0xAB, 0xCD, 0xEF, 0x01, 0x23])) == "ABCD EF01 23")
  }

  @Test func makesAWellFormedCertificate() throws {
    let key = SoftwareKey()
    let der = [UInt8](try key.certificate())
    let certificate = try element(der, at: 0)
    #expect(certificate.tag == 0x30)
    #expect(certificate.end == der.count)
    let body = [UInt8](certificate.content)
    let tbs = try element(body, at: 0)
    let algorithm = try element(body, at: tbs.end)
    let signature = try element(body, at: algorithm.end)
    #expect(tbs.tag == 0x30)
    #expect(algorithm.content.elementsEqual([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
    #expect(signature.tag == 0x03)
    #expect(signature.end == body.count)
    // Version 3, then the serial number, which is positive.
    let fields = [UInt8](tbs.content)
    let version = try element(fields, at: 0)
    #expect(version.tag == 0xA0)
    let serial = try element(fields, at: version.end)
    #expect(serial.tag == 0x02)
    #expect(serial.content.first.map { $0 & 0x80 == 0 && $0 != 0 } == true)

    #if canImport(CryptoKit)
    // The key in it is the one that's pinned, and the signature is the key's, over the part before it.
    let publicKey = try P256.Signing.PrivateKey(rawRepresentation: key.rawRepresentation).publicKey
    let info = try #require(RemoteCertificate.subjectPublicKeyInfo(x963: publicKey.x963Representation))
    #expect(Data(der).range(of: info) != nil)
    let tbsBytes = Data(body[0..<tbs.end])
    let ecdsa = try P256.Signing.ECDSASignature(derRepresentation: Data(signature.content.dropFirst()))
    #expect(publicKey.isValidSignature(ecdsa, for: tbsBytes))
    #endif

    #if canImport(Security)
    // Apple's own parser takes it, and finds the same key.
    let parsed = try #require(SecCertificateCreateWithData(nil, Data(der) as CFData))
    #expect(RemoteIdentity.fingerprint(of: parsed) == key.fingerprint)
    #endif
  }
}
