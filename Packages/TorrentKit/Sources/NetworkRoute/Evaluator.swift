import Foundation
import Network

/// What the router knows about this device's networks.
struct NetworkState: Sendable, Hashable {
  /// Whether anyone said yet which interfaces there are. Until then, nothing that needs one goes.
  var hasReported = false
  var interfaces: [DeviceInterface] = []
  #if !os(Android)
  var nwInterfaces: [String: NWInterface] = [:]
  #endif
}

/// The rules applied to what's there. Nothing in it waits or changes anything, so it's the same answer for the same question.
struct RouteEvaluator {
  let rules: RouteRules
  let networks: NetworkState
  let udp: [UUID: UDPSupport]

  func decide(_ kind: TrafficKind, host: RouteHost?, transport: Transport) -> RouteDecision {
    // Traffic to this device itself never leaves it.
    if host?.isLoopback == true { return .direct }
    let choice = rules.choice(for: kind)
    if choice == .off { return .off(.chosen) }
    if choice != .direct, let host, rules.exceptions.contains(where: { $0.matches(host) }) { return .direct }
    switch choice {
    case .direct: return .direct
    case .off: return .off(.chosen)
    case .vpn:
      if kind == .localDiscovery { return .off(.onlyThroughVPN) }
      return bound(vpn())
    case .interface(let identity):
      if kind == .localDiscovery, identity.isVPN { return .off(.onlyThroughVPN) }
      return bound(interface(identity))
    case .proxy:
      guard let proxy = rules.proxy, proxy.problems.isEmpty else { return .waiting(.noProxy) }
      if kind.isIncoming || kind.isLocalOnly { return .off(.notThroughProxy) }
      if transport == .udp {
        guard proxy.canCarryUDP else { return .off(.proxyWithoutUDP) }
        if udp[proxy.id] == .refused { return .off(.proxyRefusedUDP) }
      }
      let way: Result<InterfaceBinding?, RouteWait> =
        switch proxy.network {
        case .automatic: .success(nil)
        case .vpn: vpn().map { Optional(binding(for: $0)) }
        case .interface(let identity): interface(identity).map { Optional(binding(for: $0)) }
        }
      switch way {
      case .success(let binding): return .proxy(ProxyRoute(server: proxy, binding: binding))
      case .failure(let why): return .waiting(why)
      }
    }
  }

  private func bound(_ found: Result<DeviceInterface, RouteWait>) -> RouteDecision {
    switch found {
    case .success(let interface): .interface(binding(for: interface))
    case .failure(let why): .waiting(why)
    }
  }

  func binding(for interface: DeviceInterface) -> InterfaceBinding {
    #if os(Android)
    return InterfaceBinding(interface: interface)
    #else
    return InterfaceBinding(interface: interface, nwInterface: networks.nwInterfaces[interface.name])
    #endif
  }

  /// The VPN: the one the person picked, or else the one the system calls a VPN, or else the one tunnel there is. When several
  /// could be it, it's unclear, and nothing goes until the person says which.
  func vpn() -> Result<DeviceInterface, RouteWait> {
    guard networks.hasReported else { return .failure(.lookingForNetworks) }
    let usable = networks.interfaces.filter(\.isUsable)
    if let picked = rules.vpn {
      let strong = usable.filter { picked.match($0) == .strong }
      if strong.count == 1 { return .success(strong[0]) }
      if strong.count > 1 { return .failure(.unclearVPN(strong.map(\.name))) }
      let weak = usable.filter { picked.match($0) == .weak }
      if weak.count == 1 { return .success(weak[0]) }
      if weak.count > 1 { return .failure(.unclearVPN(weak.map(\.name))) }
      return .failure(.pickedVPNMissing(picked.name))
    }
    for evidence in [VPNEvidence.system, .tunnel] {
      let found = usable.filter { $0.vpnEvidence == evidence }
      if found.count == 1 { return .success(found[0]) }
      guard found.count > 1 else { continue }
      // The one that the system sends everything through is the VPN in use.
      let used = found.filter(\.isDefault)
      if used.count == 1 { return .success(used[0]) }
      return .failure(.unclearVPN(found.map(\.name)))
    }
    return .failure(.noVPN)
  }

  /// The interface the person picked, also under another number.
  func interface(_ identity: InterfaceIdentity) -> Result<DeviceInterface, RouteWait> {
    guard networks.hasReported else { return .failure(.lookingForNetworks) }
    let usable = networks.interfaces.filter(\.isUsable)
    let strong = usable.filter { identity.match($0) == .strong }
    if strong.count == 1 { return .success(strong[0]) }
    if strong.count > 1 { return .failure(.unclearVPN(strong.map(\.name))) }
    let weak = usable.filter { identity.match($0) == .weak }
    if weak.count == 1 { return .success(weak[0]) }
    if weak.count > 1 { return .failure(.unclearVPN(weak.map(\.name))) }
    return .failure(.interfaceMissing(identity.name))
  }
}
