import Crypto
import CryptoExtras
import Foundation

extension WebAuthn {
  /// A passkey's public key from its COSE key (RFC 9052, RFC 9053, RFC 8230), for the three algorithms the server asks for.
  /// Each has to be exactly what WebAuthn §5.8.5 says about it, and anything else is refused.
  struct COSEKey {
    enum Kind {
      case p256(P256.Signing.PublicKey)
      case ed25519(Curve25519.Signing.PublicKey)
      /// With the modulus's length in bytes, which every signature has.
      case rsa(_RSA.Signing.PublicKey, length: Int)
    }

    /// RSA keys below 2048 bits can be broken, and longer ones than 8192 only cost time.
    static let rsaBits = 2048...8192

    let kind: Kind
    let algorithm: Int

    /// The key that a passkey keeps, as its COSE key's bytes.
    init(_ bytes: Data) throws(Failure) {
      try self.init(CBORReader.read(bytes))
    }

    init(_ key: CBOR) throws(Failure) {
      guard case .map = key, let keyType = key[1]?.intValue, let algorithm = key[3]?.intValue else { throw .invalid }
      switch (keyType, algorithm) {
      case (2, -7):
        // ES256 is P-256 (crv 1) with both coordinates, never the compressed form, and a point on the curve.
        guard key[-1]?.intValue == 1, let x = key[-2]?.dataValue, let y = key[-3]?.dataValue, x.count == 32, y.count == 32,
          let point = try? P256.Signing.PublicKey(x963Representation: Data([0x04]) + x + y)
        else { throw .invalid }
        kind = .p256(point)
      case (1, -8):
        // EdDSA is Ed25519 (crv 6) here.
        guard key[-1]?.intValue == 6, let x = key[-2]?.dataValue, x.count == 32, let point = try? Curve25519.Signing.PublicKey(rawRepresentation: x) else {
          throw .invalid
        }
        kind = .ed25519(point)
      case (3, -257):
        guard let n = key[-1]?.dataValue, let e = key[-2]?.dataValue else { throw .invalid }
        let modulus = Array(n.drop { $0 == 0 }), exponent = Array(e.drop { $0 == 0 })
        // A modulus is odd, and the exponent an odd number from 3 that fits in 32 bits, as every RSA library allows.
        guard let first = modulus.first, let last = modulus.last, last & 1 == 1, (1...4).contains(exponent.count) else { throw .invalid }
        let bits = modulus.count * 8 - first.leadingZeroBitCount
        let value = exponent.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard Self.rsaBits.contains(bits), value >= 3, value & 1 == 1, let rsa = try? _RSA.Signing.PublicKey(n: modulus, e: exponent) else {
          throw .invalid
        }
        kind = .rsa(rsa, length: modulus.count)
      default: throw .invalid
      }
      self.algorithm = algorithm
    }

    /// Whether `signature` is the key's over `message`: ES256 in DER, Ed25519 as it is, and RS256 with PKCS #1 v1.5 and SHA-256.
    func isValidSignature(_ signature: Data, for message: Data) -> Bool {
      switch kind {
      case .p256(let key):
        guard let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return key.isValidSignature(parsed, for: message)
      case .ed25519(let key):
        return signature.count == 64 && key.isValidSignature(signature, for: message)
      case .rsa(let key, let length):
        guard signature.count == length else { return false }
        return key.isValidSignature(_RSA.Signing.RSASignature(rawRepresentation: signature), for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5)
      }
    }
  }
}
