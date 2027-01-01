import Foundation

/// Why TLS with a server didn't come about where Swirl does TLS itself: on Android and Linux, to an HTTPS proxy and to a player's
/// web address through the relay (`TLSStream`). The words name the server, because the same ones are shown for the proxy.
public enum TLSProblem: Error, Sendable, Hashable, LocalizedError {
  /// What answers doesn't speak TLS, such as an HTTP proxy that was set up as an HTTPS one.
  case notTLS(String)
  /// It only offers versions older than TLS 1.2.
  case oldVersion(String)
  /// No authority this device trusts vouches for its certificate, such as one it made for itself.
  case untrusted(String)
  /// Its certificate is for other names or addresses.
  case wrongName(String)
  /// Its certificate has expired, or isn't valid yet.
  case expired(String)
  /// Something else is wrong with its certificate, in the library's words.
  case badCertificate(String, String)
  /// The authorities this device trusts couldn't be read, so no certificate can be checked.
  case noAuthorities
  /// The handshake failed for another reason, in the library's words.
  case failed(String, String)

  public var errorDescription: String? {
    switch self {
    case .notTLS(let host): String(localized: "“\(host)” doesn’t answer with TLS.")
    case .oldVersion(let host): String(localized: "“\(host)” only offers an old version of TLS. Swirl needs TLS 1.2 or later.")
    case .untrusted(let host): String(localized: "The certificate of “\(host)” isn’t from an authority this device trusts.")
    case .wrongName(let host): String(localized: "The certificate of “\(host)” is for another name.")
    case .expired(let host): String(localized: "The certificate of “\(host)” has expired or isn’t valid yet. Check this device’s date and time.")
    case .badCertificate(let host, let why): String(localized: "The certificate of “\(host)” can’t be used: \(why)")
    case .noAuthorities: String(localized: "Swirl can’t read the certificate authorities this device trusts, so it can’t check any certificate.")
    case .failed(let host, let why): String(localized: "TLS with “\(host)” failed: \(why)")
    }
  }

  /// What a failed handshake means, from what was seen of it: what `TLSRecords` noted, why the certificate was refused as
  /// X509_V_ERR_* numbers it (BoringSSL's are OpenSSL's), 0 when it wasn't the certificate, and the library's words.
  static func handshake(host: String, records: TLSRecords, refusal: Int, refusalText: String, words: String) -> TLSProblem {
    // The server chose TLS 1.0 or 1.1, or said that none of the versions offered fits it (protocol_version).
    if let version = records.serverVersion, version < 0x0303 { return .oldVersion(host) }
    if refusal == 0, records.alert == 70 { return .oldVersion(host) }
    switch refusal {
    case 0: return .failed(host, words)
    // Not valid yet, or no longer.
    case 9, 10: return .expired(host)
    // For another name, or another address.
    case 62, 64: return .wrongName(host)
    // No way from it to an authority that's trusted: an unknown issuer, made by itself, or a chain that ends elsewhere.
    case 2, 18, 19, 20, 21, 27: return .untrusted(host)
    default: return .badCertificate(host, refusalText)
    }
  }
}

extension TLSRecords.Problem {
  /// In the library's kind of words, for `TLSProblem.failed` and broken connections.
  var words: String {
    switch self {
    case .notTLS: "not TLS"
    case .tooLong: "a record longer than TLS allows"
    case .tooMuch: "more than a handshake needs"
    }
  }

  /// What it means while the handshake runs.
  func problem(with host: String) -> TLSProblem {
    if case .notTLS = self { return .notTLS(host) }
    return .failed(host, words)
  }
}
