#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Why a sealed key didn't open.
public enum SealedKeyError: Error, Sendable, Hashable {
  /// It isn't a sealed key, or it was changed.
  case damaged
  /// It was sealed with another secret, or it was changed: the two can't be told apart, by design.
  case otherSecret
}

/// A `SoftwareKey` kept with a server's other secrets (Docs/SERVER.md, "Saved passwords"): AES-256-GCM, under a key of its own
/// that comes from the server's secret, so that whatever reads the file without that secret learns nothing of the key.
extension SoftwareKey {
  private static let mark = Data("SWRK1".utf8)

  /// The key, encrypted with a key derived from `secret`.
  public func sealed(with secret: Data) throws -> Data {
    guard let box = try AES.GCM.seal(rawRepresentation, using: Self.sealingKey(secret), authenticating: Self.mark).combined else {
      throw SealedKeyError.damaged
    }
    return Self.mark + box
  }

  /// Opens what `sealed(with:)` made.
  public init(sealed: Data, with secret: Data) throws {
    // The mark, a nonce of 12 bytes, the 32 bytes of the key and a tag of 16.
    guard sealed.count == Self.mark.count + 12 + 32 + 16, sealed.starts(with: Self.mark) else { throw SealedKeyError.damaged }
    let raw: Data
    do {
      let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(Self.mark.count))
      raw = try AES.GCM.open(box, using: Self.sealingKey(secret), authenticating: Self.mark)
    } catch {
      throw SealedKeyError.otherSecret
    }
    guard (try? P256.Signing.PrivateKey(rawRepresentation: raw)) != nil else { throw SealedKeyError.damaged }
    try self.init(rawRepresentation: raw)
  }

  private static func sealingKey(_ secret: Data) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: secret), salt: Data("Swirl".utf8), info: Data("Swirl remote control key".utf8), outputByteCount: 32)
  }
}
