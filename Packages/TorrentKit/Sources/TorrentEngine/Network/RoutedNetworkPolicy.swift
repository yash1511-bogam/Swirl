import Foundation
import Network
import NetworkRoute
import Synchronization

/// The route as the factory's policy: every connection, listener, socket, name lookup and datagram of the engine asks the
/// router that the person configured, and goes the way it says, or waits, or doesn't go.
///
/// While a way that's required isn't there, such as the VPN, the answer is `wait`, never `direct` "just this once". Whenever
/// the router's answers change, the factory hears it at once and closes what was made another way, which is the emergency
/// stop; the session then builds its listener and sockets again and tells trackers and the DHT where it is now.
///
/// The route is the same for every torrent. Private ones (BEP 27) keep to their own trackers whichever way that goes.
final class RoutedNetworkPolicy: NetworkPolicy {
  let router: NetworkRouter
  private let watching = Mutex<Task<Void, Never>?>(nil)
  /// What the last interface the router named for each name binds with, so that sockets are bound with the router's own.
  private let bindings = Mutex<[String: NWInterface]>([:])

  init(router: NetworkRouter) { self.router = router }

  deinit { watching.withLock { $0?.cancel() } }

  /// Which of the route's kinds of traffic a request is, and how it travels.
  static func kind(of request: NetworkRequest) -> (kind: TrafficKind, transport: NetworkRoute.Transport) {
    let transport: NetworkRoute.Transport = request.transport == .tcp ? .tcp : .udp
    switch request.traffic {
    // Listening and what arrives are connections from peers; only connecting is a connection to one.
    case .peer: return (request.direction == .outgoing ? .outgoingPeers : .incomingPeers, transport)
    case .dht: return (.dht, .udp)
    case .tracker: return (.trackers, transport)
    case .localDiscovery: return (.localDiscovery, .udp)
    case .portMapping: return (.portMapping, transport)
    }
  }

  /// Where it goes, for the exceptions the person made, such as a NAS at home. A port of this device goes nowhere.
  static func host(of target: NetworkRequest.Target) -> RouteHost? {
    switch target {
    case .address(let address): RouteHost(address.host)
    case .name(let name, _): RouteHost(name)
    case .port: nil
    }
  }

  func decide(_ request: NetworkRequest) -> NetworkDecision {
    let (kind, transport) = Self.kind(of: request)
    let host = Self.host(of: request.target)
    // A name that can't be one is nowhere to go.
    if case .name = request.target, host == nil { return .refused(RouteError.badDestination.localizedDescription) }
    return translate(router.decide(for: kind, host: host, transport: transport), kind: kind)
  }

  private func translate(_ decision: RouteDecision, kind: TrafficKind) -> NetworkDecision {
    switch decision {
    case .direct:
      return .direct
    case .interface(let binding):
      // Assigning nil forgets one that can't be bound with anymore, so that nothing binds with what's out of date.
      bindings.withLock { $0[binding.name] = binding.nwInterface }
      return .bound(NetworkInterface(binding.interface))
    case .proxy(let proxy):
      return .proxied(ProxyChannelMaker(proxy: proxy, router: router, traffic: kind))
    case .off(let why):
      return .refused(why.description)
    case .waiting:
      return .wait
    }
  }

  /// The router tells of every change at once, and the factory then closes what may not stay within a moment.
  func watch(_ changed: @escaping @Sendable () -> Void) {
    let changes = router.changes()
    let task = Task.detached(priority: .high) {
      for await _ in changes { changed() }
    }
    let previous = watching.withLock { watching in
      defer { watching = task }
      return watching
    }
    previous?.cancel()
  }

  func systemInterface(for interface: NetworkInterface) -> NWInterface? {
    guard let system = bindings.withLock({ $0[interface.name] }), system.index == interface.index else { return nil }
    return system
  }

  /// Bound to an interface, only that interface's name servers are asked; through a proxy, none on this device.
  func lookUp(_ name: String, for request: NetworkRequest, timeout: Duration) async throws -> [PeerAddress] {
    let (kind, transport) = Self.kind(of: request)
    let port: UInt16 = if case .name(_, let given) = request.target { given } else { 0 }
    let resolution: RouteResolution
    do {
      resolution = try await router.resolve(name, for: kind, transport: transport, timeout: timeout, waitingAtMost: .zero)
    } catch {
      return try NameResolver.outcome(of: error)
    }
    switch resolution {
    case .addresses(let found): return found.map { PeerAddress(host: $0.description, port: port) }
    case .atProxy: throw NetworkRefusal.namesAtProxy
    }
  }
}

/// Several policies at once, such as a blocklist in front of the route. Each one may say no or not yet; the first one
/// that names a way, bound or through a proxy, decides that way; only when all of them let it go straight there does it.
/// Adding a policy is one more element in the list the session makes (`TorrentSession.policy(for:filter:)`).
struct NetworkPolicies: NetworkPolicy {
  let policies: [any NetworkPolicy]

  init(_ policies: [any NetworkPolicy]) { self.policies = policies }

  func decide(_ request: NetworkRequest) -> NetworkDecision { answer(request).decision }

  /// The answer, and the policy whose way it is.
  private func answer(_ request: NetworkRequest) -> (decision: NetworkDecision, owner: (any NetworkPolicy)?) {
    var way: (decision: NetworkDecision, owner: any NetworkPolicy)?
    var waits = false
    for policy in policies {
      let decision = policy.decide(request)
      switch decision {
      case .refused: return (decision, policy)
      case .wait: waits = true
      case .bound, .proxied: if way == nil { way = (decision, policy) }
      case .direct: break
      }
    }
    if waits { return (.wait, nil) }
    if let way { return (way.decision, way.owner) }
    return (.direct, policies.last)
  }

  func watch(_ changed: @escaping @Sendable () -> Void) {
    for policy in policies { policy.watch(changed) }
  }

  func systemInterface(for interface: NetworkInterface) -> NWInterface? {
    for policy in policies {
      if let found = policy.systemInterface(for: interface) { return found }
    }
    return nil
  }

  func lookUp(_ name: String, for request: NetworkRequest, timeout: Duration) async throws -> [PeerAddress] {
    let (decision, owner) = answer(request)
    switch decision {
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    case .direct, .bound, .proxied:
      guard let owner else { throw NetworkRefusal.unsupported }
      return try await owner.lookUp(name, for: request, timeout: timeout)
    }
  }
}

extension NetworkPolicy {
  func systemInterface(for interface: NetworkInterface) -> NWInterface? { nil }

  /// Without a router of its own, a policy only lets names be looked up straight there: bound to an interface, the system's
  /// usual name servers could be another network's.
  func lookUp(_ name: String, for request: NetworkRequest, timeout: Duration) async throws -> [PeerAddress] {
    guard case .direct = decide(request) else { throw NetworkRefusal.unsupported }
    let port: UInt16 = if case .name(_, let given) = request.target { given } else { 0 }
    return try await SystemNames.lookUp(name, port: port, timeout: timeout)
  }
}

/// The system's name service, straight there, for what has no router: tests, and trackers without a session. It's the route
/// module's own lookup, with rules that let everything go direct.
enum SystemNames {
  private static let router = NetworkRouter(rules: RouteRules(), watchesNetworks: false)

  static func lookUp(_ name: String, port: UInt16, timeout: Duration) async throws -> [PeerAddress] {
    let resolution: RouteResolution
    do {
      resolution = try await router.resolve(name, for: .trackers, transport: .udp, timeout: timeout, waitingAtMost: .zero)
    } catch {
      return try NameResolver.outcome(of: error)
    }
    guard case .addresses(let found) = resolution else { return [] }
    return found.map { PeerAddress(host: $0.description, port: port) }
  }
}

extension NetworkInterface {
  /// One that the route named.
  init(_ device: DeviceInterface) {
    let kind: Kind =
      switch device.medium {
      case .wifi: .wifi
      case .wired: .wired
      case .cellular: .cellular
      case .loopback: .loopback
      case .tunnel, .other: .other
      }
    self.init(name: device.name, index: device.index, kind: kind)
  }
}
