#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The check of the other side's certificate where Swirl makes it itself, as with OpenSSL on Linux (Docs/REMOTE.md, "TLS"): only
/// the key counts, as the SHA-256 of its SubjectPublicKeyInfo, and only a P-256 key written the usual way is one. Neither the
/// chain, nor dates, nor names are looked at; TLS itself proves that the other side has the private key.
public enum PeerKey {
  /// The fingerprint of a SubjectPublicKeyInfo in DER, or nil for anything but a P-256 key in its usual form: another kind of key,
  /// another curve, explicit parameters, a compressed point, a point that isn't on the curve, or bytes before or after it.
  public static func fingerprint(ofSubjectPublicKeyInfo der: Data) -> Data? {
    let prefix = RemoteCertificate.publicKeyPrefix
    guard der.count == prefix.count + 65, der.starts(with: prefix) else { return nil }
    let point = Data(der.suffix(65))
    guard point.first == 4, (try? P256.Signing.PublicKey(x963Representation: point)) != nil else { return nil }
    return Data(SHA256.hash(data: der))
  }

  /// Whether a device goes on with the server it reached: only with the key from pairing, or with any P-256 key while it pairs by a
  /// typed code, which CPace proves afterwards.
  /// - Parameter fingerprint: What `fingerprint(ofSubjectPublicKeyInfo:)` made of the server's key, nil when it isn't one.
  public static func isAccepted(_ fingerprint: Data?, pin: Data?) -> Bool {
    guard let fingerprint, fingerprint.count == 32 else { return false }
    guard let pin else { return true }
    return fingerprint.matches(pin)
  }
}
