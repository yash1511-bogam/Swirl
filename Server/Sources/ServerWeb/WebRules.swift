import Foundation

/// What every request to the web port has to be before anything else happens (Docs/REMOTE.md, "Where it's reached" and
/// "Headers"): for one of the server's own names or addresses with the port, so that DNS rebinding gets nowhere; and whatever
/// changes something, or opens the socket, from the page itself, as JSON, which no other website can send without asking
/// first. Headers are by their lowercase names, as ServerCore's `HTTPRequestHead` keeps them.
public struct WebRules: Sendable {
  public enum Decision: Sendable, Equatable {
    /// The Host as it's allowed, in lowercase, such as "nas.local:7444".
    case allowed(host: String)
    case refused(Refusal)
  }

  public enum Refusal: Sendable, Equatable {
    /// A Host that isn't the server's.
    case host
    /// Not from the page's own origin.
    case origin
    /// A body that isn't JSON.
    case type
    /// OPTIONS, which would only ask for what no other website gets, and methods the page never uses.
    case method
  }

  /// What a request's body is.
  public enum Body: Sendable, Equatable {
    case none
    case length(Int)
    case tooLarge
    /// A length that isn't one number, or a body in chunks.
    case invalid
  }

  /// The largest body of a request.
  public static let bodyLimit = 64 << 10

  /// The Host headers that are allowed, in lowercase, with their ports.
  public let hosts: Set<String>

  public init(hosts: Set<String>) { self.hosts = Set(hosts.map { $0.lowercased() }) }

  /// The Host headers a browser sends for names and addresses on these ports: `name:port`, `[address]:port` for IPv6, and the
  /// name alone where the port is 443, which browsers leave out.
  public static func hosts(names: [String], ports: [UInt16]) -> Set<String> {
    var result: Set<String> = []
    for name in names {
      let lower = name.lowercased()
      guard !lower.isEmpty, lower.utf8.count <= 253 else { continue }
      let shown = lower.contains(":") && !lower.hasPrefix("[") ? "[\(lower)]" : lower
      for port in ports {
        result.insert("\(shown):\(port)")
        if port == 443 { result.insert(shown) }
      }
    }
    return result
  }

  public func check(method: String, headers: [String: String], isUpgrade: Bool = false) -> Decision {
    // Two Host headers come joined with a comma, and are refused with it.
    guard let host = headers["host"]?.lowercased(), !host.contains(","), hosts.contains(host) else { return .refused(.host) }
    switch method {
    case "GET", "HEAD":
      // Reading may come from a link anywhere; the socket, which changes things, may not.
      guard isUpgrade else { return .allowed(host: host) }
      return Self.isSameOrigin(headers, host) ? .allowed(host: host) : .refused(.origin)
    case "POST":
      guard Self.isSameOrigin(headers, host) else { return .refused(.origin) }
      guard Self.isJSON(headers["content-type"]) else { return .refused(.type) }
      return .allowed(host: host)
    default:
      return .refused(.method)
    }
  }

  /// `Origin: https://<host>` exactly, and `Sec-Fetch-Site: same-origin` where the browser sends it.
  static func isSameOrigin(_ headers: [String: String], _ host: String) -> Bool {
    guard let origin = headers["origin"]?.lowercased(), origin == "https://" + host else { return false }
    guard let site = headers["sec-fetch-site"] else { return true }
    return site.lowercased() == "same-origin"
  }

  /// `application/json`, with or without its charset.
  public static func isJSON(_ type: String?) -> Bool {
    guard let type else { return false }
    let essence = type.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    return essence == "application/json"
  }

  /// The body's length from `Content-Length`, which has to be one number of at most `limit`. Bodies in chunks aren't taken:
  /// the page never sends them, and two ways of saying a length are how requests are smuggled.
  public static func body(_ headers: [String: String], limit: Int = bodyLimit) -> Body {
    if headers["transfer-encoding"] != nil { return .invalid }
    guard let text = headers["content-length"] else { return .none }
    guard !text.isEmpty, text.utf8.count <= 12, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let length = Int(text) else { return .invalid }
    guard length <= limit else { return .tooLarge }
    return length == 0 ? .none : .length(length)
  }

  /// Whether the connection stays open after the answer: HTTP/1.1's default, unless the browser said otherwise.
  public static func keepsOpen(_ headers: [String: String]) -> Bool {
    !(headers["connection"] ?? "").split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "close" }
  }

  /// The Host without its port, which is a passkey's relying party: "nas.local" for "nas.local:7444".
  public static func name(of host: String) -> String {
    if host.hasPrefix("[") { return String(host[...(host.firstIndex(of: "]") ?? host.index(before: host.endIndex))]) }
    guard let colon = host.lastIndex(of: ":") else { return host }
    return String(host[..<colon])
  }

  /// Whether a host is a name rather than an address: WebAuthn needs one, since a relying party can't be an address.
  public static func isName(_ host: String) -> Bool {
    let name = Self.name(of: host)
    guard !name.isEmpty, !name.hasPrefix("[") else { return false }
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    // Four numbers between dots are an IPv4 address; a name has a letter or a hyphen somewhere.
    let isAddress = parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.utf8.count <= 3 && $0.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }
    return !isAddress && !name.contains(":")
  }
}
