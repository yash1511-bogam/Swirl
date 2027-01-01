import Foundation

/// One of this device's network interfaces, as the route sees it. On Apple's systems the watcher reads them; on Android, Kotlin
/// says which networks there are, because only it knows which one is a VPN.
public struct DeviceInterface: Sendable, Hashable, Codable, Identifiable, CustomStringConvertible {
  public enum Medium: String, Sendable, Hashable, Codable, CaseIterable {
    case wifi, wired, cellular, loopback
    /// A tunnel, such as VPNs make. Other things make them too.
    case tunnel
    case other
  }

  /// What the system calls it, such as `en0`, `utun4` or `tun0`.
  public var name: String
  /// The system's number for it. A VPN's tunnel gets another one when it connects again.
  public var index: Int
  public var medium: Medium
  /// Android says so about the network it belongs to, which settles it. Apple's systems never say.
  public var isVPN: Bool
  public var isUp: Bool
  /// It leads to one other end only, which is what tunnels do.
  public var isPointToPoint: Bool
  public var addresses: [NumericAddress]
  /// The system sends traffic this way unless told otherwise.
  public var isDefault: Bool
  /// Android's handle of the network it belongs to (`Network.getNetworkHandle()`), which sockets and name lookups are bound to.
  public var networkHandle: Int64?

  public init(
    name: String, index: Int, medium: Medium, isVPN: Bool = false, isUp: Bool = true, isPointToPoint: Bool = false, addresses: [NumericAddress],
    isDefault: Bool = false, networkHandle: Int64? = nil
  ) {
    self.name = name
    self.index = index
    self.medium = medium
    self.isVPN = isVPN
    self.isUp = isUp
    self.isPointToPoint = isPointToPoint
    self.addresses = addresses
    self.isDefault = isDefault
    self.networkHandle = networkHandle
  }

  public var id: String { name }
  public var description: String { name }

  /// It's up and has an address that reaches beyond its own link. Apple's systems keep tunnels of their own, with only
  /// link-local addresses, which this leaves out.
  public var isUsable: Bool { isUp && medium != .loopback && addresses.contains(where: \.isRoutable) }

  /// How sure it is that this is a VPN.
  public var vpnEvidence: VPNEvidence {
    if isVPN { return .system }
    if medium == .tunnel || isPointToPoint || Self.tunnelNames.contains(namePrefix) { return .tunnel }
    return .none
  }

  /// The letters in front of the number, such as `utun` of `utun4`.
  var namePrefix: String { String(name.prefix { $0.isLetter }) }

  /// What tunnels are called on Apple's systems and on Android.
  static let tunnelNames: Set<String> = ["utun", "ipsec", "ppp", "tun", "tap", "wg"]
}

extension DeviceInterface {
  private enum CodingKeys: String, CodingKey {
    case name, index, medium, isVPN, isUp, isPointToPoint, addresses, isDefault, networkHandle
  }

  /// What's missing has its usual value, and a medium this version doesn't know is `other`, so that what Kotlin or a newer
  /// version sends still reads.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)
    index = try container.decodeIfPresent(Int.self, forKey: .index) ?? 0
    medium = (try? container.decodeIfPresent(Medium.self, forKey: .medium)) ?? .other
    isVPN = try container.decodeIfPresent(Bool.self, forKey: .isVPN) ?? false
    isUp = try container.decodeIfPresent(Bool.self, forKey: .isUp) ?? true
    isPointToPoint = try container.decodeIfPresent(Bool.self, forKey: .isPointToPoint) ?? false
    let texts = try container.decodeIfPresent([String].self, forKey: .addresses) ?? []
    addresses = texts.compactMap { NumericAddress($0) }
    isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
    networkHandle = try container.decodeIfPresent(Int64.self, forKey: .networkHandle)
  }
}

/// How sure the route is that an interface is a VPN.
public enum VPNEvidence: String, Sendable, Hashable, Codable {
  /// The system says so.
  case system
  /// It's a tunnel. VPNs make them, but so do other things.
  case tunnel
  case none
}

/// An interface the person picked, remembered by more than its name: a VPN's tunnel gets another number when it connects
/// again, and another program can take the old one.
public struct InterfaceIdentity: Sendable, Hashable, Codable, CustomStringConvertible {
  /// What it was called when it was picked.
  public var name: String
  public var medium: DeviceInterface.Medium
  public var isVPN: Bool
  /// The networks its addresses were in then: a /24 for IPv4, a /64 for IPv6.
  public var networks: [IPNetwork]

  public init(name: String, medium: DeviceInterface.Medium, isVPN: Bool, networks: [IPNetwork]) {
    self.name = name
    self.medium = medium
    self.isVPN = isVPN
    self.networks = networks
  }

  public init(_ interface: DeviceInterface) {
    self.init(
      name: interface.name, medium: interface.medium, isVPN: interface.vpnEvidence != .none,
      networks: interface.addresses.filter(\.isRoutable).compactMap { IPNetwork(address: $0, prefix: $0.family == .ipv4 ? 24 : 64) })
  }

  public var description: String { name }

  public enum Match: Int, Sendable, Comparable {
    case none, weak, strong
    public static func < (a: Match, b: Match) -> Bool { a.rawValue < b.rawValue }
  }

  /// `strong` when it's the same one, also under another number; `weak` when it may be.
  public func match(_ interface: DeviceInterface) -> Match {
    let isTunnel = interface.vpnEvidence != .none
    // A VPN is only ever one of the tunnels, and a tunnel is never the Wi-Fi someone picked.
    guard isVPN == isTunnel else { return .none }
    let sameName = interface.name == name, sameKind = interface.medium == medium
    let samePrefix = interface.namePrefix == String(name.prefix { $0.isLetter })
    let inNetworks = interface.addresses.contains { address in networks.contains { $0.contains(address) } }
    if sameName, sameKind, networks.isEmpty || inNetworks { return .strong }
    if samePrefix, sameKind, inNetworks { return .strong }
    if sameName, sameKind { return .weak }
    if isVPN, samePrefix { return .weak }
    return .none
  }
}
