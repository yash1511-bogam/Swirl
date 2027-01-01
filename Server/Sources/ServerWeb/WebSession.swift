#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// The cookie of a sign-in to the web page (Docs/REMOTE.md, "Sessions"): `__Host-swirl` with 32 random bytes in base64url,
/// which the browser only sends to this server's own pages over HTTPS, never to scripts and never from other sites. The
/// server keeps only its SHA-256, so its list of sessions signs nobody in.
public enum WebCookie {
  public static let name = "__Host-swirl"
  /// 32 bytes in base64url without padding.
  public static let tokenLength = 43

  /// A new session's secret.
  public static func token() -> String {
    var generator = SystemRandomNumberGenerator()
    return Base64URL.encode(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
  }

  /// What the server keeps of a token.
  public static func hash(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

  /// `Set-Cookie` for a session that ends in `seconds`.
  public static func header(_ token: String, maxAge seconds: Int) -> String {
    "\(name)=\(token); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=\(max(seconds, 0))"
  }

  /// `Set-Cookie` that ends it in the browser at once.
  public static let expired = "\(name)=; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=0"

  /// The session's token in a `Cookie` header: only a value that can be one of the server's, 43 characters of base64url.
  public static func token(in header: String?) -> String? {
    guard let header, header.utf8.count <= 8 << 10 else { return nil }
    for pair in header.split(separator: ";").prefix(64) {
      let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard halves.count == 2, halves[0].trimmingCharacters(in: .whitespaces) == name else { continue }
      let value = halves[1].trimmingCharacters(in: .whitespaces)
      guard value.utf8.count == tokenLength, value.utf8.allSatisfy(Self.isBase64URL) else { continue }
      return value
    }
    return nil
  }

  static func isBase64URL(_ byte: UInt8) -> Bool {
    switch byte {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
    default: false
    }
  }
}

/// How long a session lasts (Docs/REMOTE.md, "Sessions"): 7 days without use, and 30 days after signing in at most.
public enum WebSessionTime {
  public static let idle: TimeInterval = 7 * 24 * 3600
  public static let longest: TimeInterval = 30 * 24 * 3600
  /// Sessions of one web device at a time, such as on several of the person's browsers' profiles; more push out the oldest.
  public static let perDevice = 16

  /// When a session that began at `created` and was last used at `used` ends.
  public static func end(created: Date, used: Date) -> Date { min(used.addingTimeInterval(idle), created.addingTimeInterval(longest)) }

  /// Seconds until then, for the cookie's `Max-Age`.
  public static func maxAge(created: Date, used: Date, now: Date) -> Int {
    let left = end(created: created, used: used).timeIntervalSince(now)
    return left.isFinite ? max(Int(left.rounded(.down)), 0) : 0
  }
}

/// The web page's sign-ins on the server's disk: AES-256-GCM under a key of their own that comes from the server's key (`[keys]
/// kind`, Docs/SERVER.md "Saved passwords"), so that a copy of a person's folder without that key gives away nothing of their
/// passkeys, passwords and codes. A file that was changed doesn't open.
public enum WebSeal {
  public enum Failure: Error, Sendable, Equatable {
    /// Not what `seal` made, or cut short.
    case damaged
    /// Sealed with another key, or changed: the two can't be told apart, by design.
    case otherKey
  }

  private static let mark = Data("SWWB1".utf8)

  public static func seal(_ plaintext: Data, with secret: Data) throws(Failure) -> Data {
    do {
      guard let combined = try AES.GCM.seal(plaintext, using: key(secret), authenticating: mark).combined else { throw Failure.damaged }
      return mark + combined
    } catch {
      throw Failure.damaged
    }
  }

  public static func open(_ sealed: Data, with secret: Data) throws(Failure) -> Data {
    // The mark, a nonce of 12 bytes, what was sealed and a tag of 16.
    guard sealed.count >= mark.count + 12 + 16, sealed.starts(with: mark) else { throw Failure.damaged }
    do {
      let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(mark.count))
      return try AES.GCM.open(box, using: key(secret), authenticating: mark)
    } catch {
      throw Failure.otherKey
    }
  }

  private static func key(_ secret: Data) -> SymmetricKey {
    HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data("Swirl".utf8), info: Data("Swirl web sign-ins".utf8), outputByteCount: 32)
  }
}
