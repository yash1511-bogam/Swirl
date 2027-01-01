import Foundation

/// The network that something has to use: the system's choice, the VPN, or one interface.
public enum NetworkChoice: Sendable, Hashable, Codable {
  case automatic
  case vpn
  case interface(InterfaceIdentity)

  private enum CodingKeys: String, CodingKey { case type, interface }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(String.self, forKey: .type) {
    case "automatic": self = .automatic
    case "vpn": self = .vpn
    case "interface": self = .interface(try container.decode(InterfaceIdentity.self, forKey: .interface))
    default: throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown network")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .automatic: try container.encode("automatic", forKey: .type)
    case .vpn: try container.encode("vpn", forKey: .type)
    case .interface(let identity):
      try container.encode("interface", forKey: .type)
      try container.encode(identity, forKey: .interface)
    }
  }
}

/// A name and password for a proxy.
struct ProxyLogin: Sendable, Hashable {
  var username: String
  var password: String
}

/// A proxy. Its password is never saved with it, never in a description and never in a log: the app keeps it in its
/// encrypted store (`SecretFile`) under `id`, and hands it in with `withPassword` before it configures the router.
public struct ProxyServer: Sendable, Hashable, Codable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public enum Kind: String, Sendable, Hashable, Codable, CaseIterable {
    /// RFC 1928, for connections and UDP. Names are looked up at the proxy.
    case socks5
    /// HTTP CONNECT (RFC 9110), only connections.
    case http
    /// The same over TLS, so that nobody on the way sees the password.
    case https
  }

  public var id: UUID
  public var kind: Kind
  public var host: String
  public var port: UInt16
  /// Empty when it needs no sign-in.
  public var username: String
  public var password: String
  /// How Swirl reaches the proxy, such as only through the VPN when the proxy is inside it.
  public var network: NetworkChoice

  public init(
    id: UUID = UUID(), kind: Kind, host: String, port: UInt16, username: String = "", password: String = "", network: NetworkChoice = .automatic
  ) {
    self.id = id
    self.kind = kind
    self.host = host
    self.port = port
    self.username = username
    self.password = password
    self.network = network
  }

  public func withPassword(_ password: String) -> ProxyServer {
    var server = self
    server.password = password
    return server
  }

  /// Whether it carries UDP: only SOCKS5 can, and only if the proxy agrees.
  public var canCarryUDP: Bool { kind == .socks5 }

  var login: ProxyLogin? { username.isEmpty ? nil : ProxyLogin(username: username, password: password) }

  /// The proxy as `scheme://name@host:port`, without the password.
  public var description: String {
    let authority = RouteHost(host)?.authority(port) ?? "\(host):\(port)"
    return "\(kind.rawValue)://" + (username.isEmpty ? "" : "\(username)@") + authority
  }

  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: ["kind": kind, "host": host, "port": port, "username": username], displayStyle: .struct) }

  /// What's wrong with it, in words people can read. Empty when it can be used.
  public var problems: [ProxyProblem] {
    var problems: [ProxyProblem] = []
    if RouteHost(host) == nil { problems.append(.noHost) }
    if port == 0 { problems.append(.noPort) }
    if username.utf8.count > 255 || password.utf8.count > 255 { problems.append(.loginTooLong) }
    // HTTP's Basic sign-in puts a colon between the two, so the name can't have one.
    if kind != .socks5, username.contains(":") { problems.append(.colonInName) }
    if username.isEmpty, !password.isEmpty { problems.append(.passwordWithoutName) }
    return problems
  }

  private enum CodingKeys: String, CodingKey {
    case id, kind, host, port, username, network
  }

  /// Without the password, which was never written. A way to reach it that this version doesn't know is the VPN, so that it
  /// waits rather than going another way.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
    kind = try container.decode(Kind.self, forKey: .kind)
    host = try container.decode(String.self, forKey: .host)
    port = try container.decode(UInt16.self, forKey: .port)
    username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
    password = ""
    network = container.contains(.network) ? ((try? container.decode(NetworkChoice.self, forKey: .network)) ?? .vpn) : .automatic
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(kind, forKey: .kind)
    try container.encode(host, forKey: .host)
    try container.encode(port, forKey: .port)
    try container.encode(username, forKey: .username)
    try container.encode(network, forKey: .network)
  }
}

/// Why a proxy can't be used as it's set.
public enum ProxyProblem: Sendable, Hashable, CustomStringConvertible {
  case noHost, noPort, loginTooLong, colonInName, passwordWithoutName

  public var description: String {
    switch self {
    case .noHost: String(localized: "Enter the proxy’s address.")
    case .noPort: String(localized: "Enter the proxy’s port, from 1 to 65535.")
    case .loginTooLong: String(localized: "The name or the password is too long.")
    case .colonInName: String(localized: "The name for an HTTP proxy can’t contain a colon.")
    case .passwordWithoutName: String(localized: "A password needs a name too.")
    }
  }
}
