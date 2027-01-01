#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization
#if canImport(Security)
import Security
#endif

/// Which certificate a server may show besides those the system trusts: the one the person said yes to, such as a NAS's own,
/// which no authority signed. Nothing is ever trusted without that, and a certificate that isn't that one again is refused,
/// like a changed SSH key.
///
/// Only Apple's systems let a connection decide about a certificate. Foundation on Android and Linux takes the system's
/// decision, so there the requests to a server whose certificate the person trusted go through libcurl, which decides the same
/// way (`PinnedHTTP`).
final class ServerTrust: Sendable {
  /// The trust of the requests a task sends. `HTTPClient` hands it to the connection.
  @TaskLocal static var current: ServerTrust?

  /// The fingerprint of the certificate that's taken although the system doesn't trust it. Nil takes only what it trusts.
  let pinned: String?
  private let refusal = Mutex<String?>(nil)

  init(pinned: String?) {
    self.pinned = pinned.map(ServerTrust.normalized).flatMap { $0.isEmpty ? nil : $0 }
  }

  /// The fingerprint of the last certificate that the system didn't trust and that wasn't the pinned one.
  var refused: String? { refusal.withLock { $0 } }

  /// Notes a certificate that wasn't taken, where the connection couldn't say which it was (`PinnedHTTP`).
  func refuse(_ fingerprint: String) { refusal.withLock { $0 = fingerprint } }

  /// SHA-256 of a certificate, as browsers and `openssl x509 -fingerprint -sha256` show it: "AB:CD:…".
  static func fingerprint(of certificate: Data) -> String {
    Data(SHA256.hash(data: certificate)).map { byte in
      let hex = String(byte, radix: 16, uppercase: true)
      return hex.count == 1 ? "0" + hex : hex
    }.joined(separator: ":")
  }

  /// Only its hexadecimal digits, in capitals, so that one copied with spaces or in small letters is the same.
  static func normalized(_ fingerprint: String) -> String {
    String(fingerprint.uppercased().unicodeScalars.filter { ("0"..."9").contains($0) || ("A"..."F").contains($0) }.map(Character.init))
  }

  /// Decides about a server's certificate, and lets every other challenge go its usual way.
  func evaluate(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    #if canImport(Security)
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust
    else { return (.performDefaultHandling, nil) }
    // What the system trusts goes its usual way, also once the NAS has a certificate of an authority.
    if SecTrustEvaluateWithError(trust, nil) { return (.performDefaultHandling, nil) }
    guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return (.performDefaultHandling, nil) }
    let fingerprint = Self.fingerprint(of: SecCertificateCopyData(leaf) as Data)
    if let pinned, Self.normalized(fingerprint) == pinned { return (.useCredential, URLCredential(trust: trust)) }
    refusal.withLock { $0 = fingerprint }
    // The system refuses it then, and the request fails as with any certificate it doesn't trust.
    return (.performDefaultHandling, nil)
    #else
    return (.performDefaultHandling, nil)
    #endif
  }
}
