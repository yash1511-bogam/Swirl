import Foundation

/// Which way one kind of traffic may go.
public enum RouteChoice: Sendable, Hashable, Codable {
  /// Straight there, the way the system chooses.
  case direct
  /// Only through the VPN. Without one, it waits.
  case vpn
  /// Only through this interface.
  case interface(InterfaceIdentity)
  /// Through the proxy of the rules.
  case proxy
  /// Not at all.
  case off

  /// It needs to know the interfaces: to find the VPN or the interface, also on the way to a proxy.
  func needsInterfaces(_ proxy: ProxyServer?) -> Bool {
    switch self {
    case .vpn, .interface: true
    case .proxy: proxy.map { $0.network != .automatic } ?? false
    case .direct, .off: false
    }
  }

  private enum CodingKeys: String, CodingKey { case type, interface }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(String.self, forKey: .type) {
    case "direct": self = .direct
    case "vpn": self = .vpn
    case "interface": self = .interface(try container.decode(InterfaceIdentity.self, forKey: .interface))
    case "proxy": self = .proxy
    case "off": self = .off
    default: throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown choice")
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .direct: try container.encode("direct", forKey: .type)
    case .vpn: try container.encode("vpn", forKey: .type)
    case .interface(let identity):
      try container.encode("interface", forKey: .type)
      try container.encode(identity, forKey: .interface)
    case .proxy: try container.encode("proxy", forKey: .type)
    case .off: try container.encode("off", forKey: .type)
    }
  }
}

/// A destination that may go straight there while everything else has to take the VPN or the proxy, such as a NAS at home.
/// Only addresses are compared with networks: a name is never looked up to find out, because that would ask the name service
/// the route keeps away from.
public enum RouteException: Sendable, Hashable, Codable, CustomStringConvertible {
  /// One name, such as `nas.local`.
  case host(String)
  /// A name and every name under it, such as `home.arpa`.
  case domain(String)
  case network(IPNetwork)
  /// Every address and name that only a local network has.
  case localNetwork

  /// Reads what a person types: `192.168.1.0/24`, `192.168.1.5`, `nas.local`, `*.home.arpa` or `.home.arpa`.
  public init?(parsing text: String) {
    let text = text.trimmingCharacters(in: .whitespaces)
    if text.contains("/") || NumericAddress(text) != nil {
      guard let network = IPNetwork(text) else { return nil }
      self = .network(network)
    } else if text.hasPrefix("*.") || text.hasPrefix(".") {
      guard let name = RouteHost.normalizedName(String(text.drop { $0 == "*" || $0 == "." })) else { return nil }
      self = .domain(name)
    } else {
      guard let name = RouteHost.normalizedName(text) else { return nil }
      self = .host(name)
    }
  }

  public func matches(_ host: RouteHost) -> Bool {
    switch (self, host) {
    case (.host(let wanted), .name(let name)): name == wanted
    case (.domain(let wanted), .name(let name)): name == wanted || name.hasSuffix("." + wanted)
    case (.network(let network), .address(let address)): network.contains(address)
    case (.localNetwork, _): host.isLocalNetwork
    default: false
    }
  }

  public var description: String {
    switch self {
    case .host(let name): name
    case .domain(let name): "*." + name
    case .network(let network): network.description
    case .localNetwork: "local"
    }
  }

  private enum CodingKeys: String, CodingKey { case type, value }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let type = try container.decode(String.self, forKey: .type)
    if type == "localNetwork" {
      self = .localNetwork
      return
    }
    let value = try container.decode(String.self, forKey: .value)
    let parsed: RouteException? =
      switch type {
      case "host": RouteHost.normalizedName(value).map(RouteException.host)
      case "domain": RouteHost.normalizedName(value).map(RouteException.domain)
      case "network": IPNetwork(value).map(RouteException.network)
      default: nil
      }
    guard let parsed else { throw DecodingError.dataCorruptedError(forKey: .value, in: container, debugDescription: "Not an exception") }
    self = parsed
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .host(let name):
      try container.encode("host", forKey: .type)
      try container.encode(name, forKey: .value)
    case .domain(let name):
      try container.encode("domain", forKey: .type)
      try container.encode(name, forKey: .value)
    case .network(let network):
      try container.encode("network", forKey: .type)
      try container.encode(network.description, forKey: .value)
    case .localNetwork: try container.encode("localNetwork", forKey: .type)
    }
  }
}

/// What the person chose: one way for everything, and in Advanced another for some kinds of traffic. Without changes,
/// everything goes direct, as it always did.
public struct RouteRules: Sendable, Hashable, Codable {
  /// The simple choice.
  public var everything: RouteChoice
  /// Kinds that go another way than `everything`.
  public var kinds: [TrafficKind: RouteChoice]
  /// The proxy that `.proxy` means.
  public var proxy: ProxyServer?
  /// Which interface is the VPN, when the person had to say so because it wasn't clear.
  public var vpn: InterfaceIdentity?
  /// Destinations that may always go direct, unless their kind is off.
  public var exceptions: [RouteException]

  public init(
    everything: RouteChoice = .direct, kinds: [TrafficKind: RouteChoice] = [:], proxy: ProxyServer? = nil, vpn: InterfaceIdentity? = nil,
    exceptions: [RouteException] = []
  ) {
    self.everything = everything
    self.kinds = kinds
    self.proxy = proxy
    self.vpn = vpn
    self.exceptions = exceptions
  }

  public func choice(for kind: TrafficKind) -> RouteChoice { kinds[kind] ?? everything }

  /// Sets one way for all kinds of a group, as the simple settings show them.
  public mutating func set(_ choice: RouteChoice?, for group: TrafficGroup) {
    for kind in group.kinds { kinds[kind] = choice }
  }

  /// Whether everything goes direct, as it did before there were rules.
  public var isDirect: Bool { everything == .direct && kinds.values.allSatisfy { $0 == .direct } }

  /// Whether the route has to know the device's interfaces.
  public var needsInterfaces: Bool {
    everything.needsInterfaces(proxy) || kinds.values.contains { $0.needsInterfaces(proxy) }
  }

  private enum CodingKeys: String, CodingKey {
    case everything, kinds, proxy, vpn, exceptions
  }

  /// Reads what this or another version wrote. What can't be read goes the most careful way: a choice this version doesn't
  /// know is `off`, and an exception it doesn't know is left out, so its traffic takes the route like everything else.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    everything = container.contains(.everything) ? ((try? container.decode(RouteChoice.self, forKey: .everything)) ?? .off) : .direct
    kinds = [:]
    if let saved = try? container.decodeIfPresent([String: Lenient<RouteChoice>].self, forKey: .kinds) {
      for (name, choice) in saved {
        guard let kind = TrafficKind(rawValue: name) else { continue }
        kinds[kind] = choice.value ?? .off
      }
    }
    proxy = try? container.decodeIfPresent(ProxyServer.self, forKey: .proxy)
    vpn = try? container.decodeIfPresent(InterfaceIdentity.self, forKey: .vpn)
    exceptions = ((try? container.decodeIfPresent([Lenient<RouteException>].self, forKey: .exceptions)) ?? []).compactMap(\.value)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(everything, forKey: .everything)
    try container.encode(Dictionary(uniqueKeysWithValues: kinds.map { ($0.key.rawValue, $0.value) }), forKey: .kinds)
    try container.encodeIfPresent(proxy, forKey: .proxy)
    try container.encodeIfPresent(vpn, forKey: .vpn)
    try container.encode(exceptions, forKey: .exceptions)
  }
}

/// A value that's nil where it couldn't be read, so that one bad entry doesn't lose the others.
struct Lenient<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}
