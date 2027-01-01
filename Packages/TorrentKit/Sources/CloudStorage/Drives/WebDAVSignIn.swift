#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// The address of a WebDAV server as the person entered it, made complete: "cloud.example.com" becomes
/// "https://cloud.example.com/". Plain http is only taken for addresses in the person's own network.
struct WebDAVAddress: Sendable, Equatable {
  /// Ends with "/", without a user, password, query or fragment.
  let url: URL
  let host: String
  let isEncrypted: Bool

  /// - Throws: `CloudError.insecureAddress` for plain http to a server outside the person's own network, and
  ///   `CloudError.hostNotFound` for what isn't an address.
  init(_ text: String) throws {
    var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.contains("://") { text = "https://" + text }
    guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
      let host = parts.host, !host.isEmpty, host.utf8.count <= 253, !host.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 })
    else { throw CloudError.hostNotFound(text) }
    parts.scheme = scheme
    parts.user = nil
    parts.password = nil
    parts.query = nil
    parts.fragment = nil
    if !parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath += "/" }
    guard let url = parts.url else { throw CloudError.hostNotFound(text) }
    let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    isEncrypted = scheme == "https"
    // Without encryption, the password and every file can be read on the way: only within the person's own network.
    if !isEncrypted, !Self.isLocal(bare) { throw CloudError.insecureAddress(bare) }
    self.url = url
    self.host = bare
  }

  /// Addresses and names that stay in the person's own network: private and link-local addresses, this device, and names
  /// without a dot or with the endings home networks use.
  static func isLocal(_ host: String) -> Bool {
    let host = host.lowercased()
    if host.contains(":") {
      // IPv6: this device, link-local fe80::/10 and unique local fc00::/7.
      if host == "::1" { return true }
      return ["fe8", "fe9", "fea", "feb"].contains { host.hasPrefix($0) } || host.hasPrefix("fc") || host.hasPrefix("fd")
    }
    let octets = host.split(separator: ".", omittingEmptySubsequences: false)
    if octets.count == 4, octets.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) {
      let values = octets.compactMap { UInt8($0) }
      guard values.count == 4 else { return false }
      switch (values[0], values[1]) {
      case (10, _), (127, _), (192, 168), (169, 254): return true
      case (172, 16...31): return true
      default: return false
      }
    }
    if host == "localhost" || !host.contains(".") { return true }
    return [".local", ".lan", ".home", ".home.arpa", ".internal", ".localdomain"].contains { host.hasSuffix($0) }
  }
}

/// Signs requests in with the user's name and password: Basic over TLS (RFC 7617), and Digest where the server asks for it
/// (RFC 7616). Without TLS the password only goes as Basic once the server said that it takes nothing else, and the person
/// was warned before.
final class WebDAVSignIn: Sendable {
  private enum Scheme: Sendable {
    case unknown, basic
    case digest(DigestChallenge)
  }

  struct DigestChallenge: Sendable, Equatable {
    var realm: String
    var nonce: String
    var opaque: String?
    var algorithm: String
    /// "auth", where the server offers it. Without, it's the older form of RFC 2069.
    var qop: String?
    /// How often this nonce was used.
    var count = 0
  }

  private let user: String
  private let password: String
  private let isEncrypted: Bool
  private let scheme = Mutex(Scheme.unknown)

  init(user: String, password: String, isEncrypted: Bool) {
    self.user = user
    self.password = password
    self.isEncrypted = isEncrypted
  }

  /// What a request has to say about who sends it, or nil before the server said how it wants that without TLS.
  func authorization(method: String, url: URL) -> String? {
    let now: Scheme = scheme.withLock { scheme in
      if case .digest(var challenge) = scheme {
        challenge.count += 1
        scheme = .digest(challenge)
        return .digest(challenge)
      }
      return scheme
    }
    switch now {
    case .unknown: return isEncrypted ? basic : nil
    case .basic: return basic
    case .digest(let challenge): return Self.digest(challenge, user: user, password: password, method: method, uri: Self.target(of: url))
    }
  }

  /// Learns from a refusal how the server wants to be signed in to.
  /// - Returns: Whether it's worth sending the request again: the server asked for something that wasn't sent, or its nonce
  ///   was out of date. False means that the name or password is wrong.
  func learn(from response: HTTPURLResponse) -> Bool {
    let challenges = Self.challenges(response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "")
    return scheme.withLock { scheme in
      if let digest = challenges.first(where: { $0.scheme == "digest" }), let new = Self.digestChallenge(digest.parameters) {
        let isStale = digest.parameters["stale"]?.lowercased() == "true"
        if case .digest(let old) = scheme, !isStale, old.nonce == new.nonce || old.realm == new.realm { return false }
        scheme = .digest(new)
        return true
      }
      if challenges.contains(where: { $0.scheme == "basic" }) {
        if case .basic = scheme { return false }
        if case .unknown = scheme, isEncrypted { return false }
        scheme = .basic
        return true
      }
      return false
    }
  }

  private var basic: String { "Basic " + Data("\(user):\(password)".utf8).base64EncodedString() }

  // MARK: Digest

  /// The request's target as it goes in the request line: the path, percent-encoded, with the query.
  static func target(of url: URL) -> String {
    let path = url.path(percentEncoded: true)
    let query = url.query(percentEncoded: true).map { "?" + $0 } ?? ""
    return (path.isEmpty ? "/" : path) + query
  }

  static func digestChallenge(_ parameters: [String: String]) -> DigestChallenge? {
    guard let realm = parameters["realm"], let nonce = parameters["nonce"], !nonce.isEmpty, nonce.utf8.count <= 1_024, realm.utf8.count <= 1_024
    else { return nil }
    let algorithm = (parameters["algorithm"] ?? "MD5").uppercased()
    guard ["MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"].contains(algorithm) else { return nil }
    let offered = (parameters["qop"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    // Only "auth-int" would mean hashing every body, which Swirl doesn't.
    guard offered.isEmpty || offered.contains("auth") else { return nil }
    return DigestChallenge(realm: realm, nonce: nonce, opaque: parameters["opaque"], algorithm: algorithm, qop: offered.isEmpty ? nil : "auth")
  }

  static func digest(_ challenge: DigestChallenge, user: String, password: String, method: String, uri: String, cnonce: String? = nil) -> String {
    let isSHA = challenge.algorithm.hasPrefix("SHA-256")
    func hash(_ text: String) -> String {
      isSHA ? Data(SHA256.hash(data: Data(text.utf8))).hexString : Data(Insecure.MD5.hash(data: Data(text.utf8))).hexString
    }
    let cnonce = cnonce ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) }).hexString
    let hex = String(max(challenge.count, 1), radix: 16)
    let count = String(repeating: "0", count: max(8 - hex.count, 0)) + hex
    var first = hash("\(user):\(challenge.realm):\(password)")
    if challenge.algorithm.hasSuffix("-SESS") { first = hash("\(first):\(challenge.nonce):\(cnonce)") }
    let second = hash("\(method):\(uri)")
    let response =
      if let qop = challenge.qop { hash("\(first):\(challenge.nonce):\(count):\(cnonce):\(qop):\(second)") } else {
        hash("\(first):\(challenge.nonce):\(second)")
      }
    var fields = [
      "username=\(quoted(user))", "realm=\(quoted(challenge.realm))", "nonce=\(quoted(challenge.nonce))", "uri=\(quoted(uri))",
      "algorithm=\(challenge.algorithm)", "response=\(quoted(response))",
    ]
    if let qop = challenge.qop { fields += ["qop=\(qop)", "nc=\(count)", "cnonce=\(quoted(cnonce))"] }
    if let opaque = challenge.opaque { fields.append("opaque=\(quoted(opaque))") }
    return "Digest " + fields.joined(separator: ", ")
  }

  private static func quoted(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }

  /// The challenges in a `WWW-Authenticate` header, which can have several, such as "Basic realm=\"x\", Digest realm=…".
  static func challenges(_ header: String) -> [(scheme: String, parameters: [String: String])] {
    guard header.utf8.count <= 16_384 else { return [] }
    var result: [(scheme: String, parameters: [String: String])] = []
    var characters = Array(header)[...]
    func skip(_ set: Set<Character>) { while let first = characters.first, set.contains(first) { characters = characters.dropFirst() } }
    func token() -> String {
      let found = characters.prefix { !" \t,=\"".contains($0) }
      characters = characters.dropFirst(found.count)
      return String(found)
    }
    while !characters.isEmpty, result.count < 8 {
      skip([" ", "\t", ","])
      let word = token()
      guard !word.isEmpty else {
        // Something that isn't a token, such as a stray quote.
        characters = characters.dropFirst()
        continue
      }
      skip([" ", "\t"])
      if characters.first == "=", !result.isEmpty {
        // A parameter of the challenge before it.
        characters = characters.dropFirst()
        skip([" ", "\t"])
        var value = ""
        if characters.first == "\"" {
          characters = characters.dropFirst()
          while let next = characters.first, next != "\"" {
            characters = characters.dropFirst()
            if next == "\\", let escaped = characters.first {
              value.append(escaped)
              characters = characters.dropFirst()
            } else {
              value.append(next)
            }
          }
          characters = characters.dropFirst()
        } else {
          value = token()
          // A token68, such as Base64 that ends with "=".
          while characters.first == "=" {
            value.append("=")
            characters = characters.dropFirst()
          }
        }
        if result[result.count - 1].parameters.count < 32 { result[result.count - 1].parameters[word.lowercased()] = value }
      } else {
        result.append((word.lowercased(), [:]))
      }
    }
    return result
  }
}

extension CloudAccount {
  /// Whether the password and files would go without encryption, which the forms say before anything is sent.
  public var isUnencrypted: Bool {
    switch provider {
    case .ftp: self[.security] == FTPSecurity.none.rawValue
    case .webdav: self[.host].lowercased().hasPrefix("http://")
    default: false
    }
  }
}
