#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation
import Network
import OSLog
import Synchronization

/// The one place that makes the engine's connections, listeners and sockets.
///
/// Before anything connects, listens, looks a name up or sends, and about everything that arrives, it asks its policy,
/// so that routes, proxies, interfaces and blocklists only have to be one. What it made stays the
/// way it was made. When an answer could be different, connections that went another way are closed, whoever waits for
/// the policy is woken, and everyone who listens to `changes()` hears of it, such as the session, which builds its
/// listener and sockets again.
final class NetworkFactory: Sendable {
  /// For what has no session, such as a tracker in a test: everything straight there.
  static let standalone = NetworkFactory()

  let monitor = NetworkMonitor()
  let resolver = NameResolver()
  let recorder = SignalRecorder()
  private let policy: Mutex<(policy: any NetworkPolicy, generation: Int)>
  private let made = ChannelRegistry()
  private let changed = ChangeSignal()
  private let subscribers = Mutex<[UUID: AsyncStream<NetworkChange>.Continuation]>([:])
  private let logger = Logger(subsystem: "Swirl", category: "Network")

  init(policy: any NetworkPolicy = OpenNetworkPolicy()) {
    self.policy = Mutex((policy: policy, generation: 0))
    policy.watch { [weak self] in self?.policyChanged(0) }
  }

  // MARK: Policy

  /// Uses another policy from now on. Whatever is open is asked about again.
  func setPolicy(_ new: any NetworkPolicy) {
    let generation = policy.withLock { state -> Int in
      state = (policy: new, generation: state.generation + 1)
      return state.generation
    }
    new.watch { [weak self] in self?.policyChanged(generation) }
    policyChanged(generation)
  }

  func decide(_ request: NetworkRequest) -> NetworkDecision {
    let current = policy.withLock { $0.policy }
    return current.decide(request)
  }

  /// The policy in use now.
  var currentPolicy: any NetworkPolicy { policy.withLock { $0.policy } }

  /// What a socket is bound with for an interface the policy chose: the policy's own, such as the router's, or else what
  /// this factory's monitor sees.
  func systemInterface(for interface: NetworkInterface) -> NWInterface? {
    currentPolicy.systemInterface(for: interface) ?? monitor.systemInterface(for: interface)
  }

  /// The policy's answer, once it has one. While it says `wait`, this waits for it to change, but no longer than `limit`.
  func decision(for request: NetworkRequest, waitingAtMost limit: Duration) async throws -> NetworkDecision {
    let deadline = ContinuousClock.now + limit
    while true {
      let generation = changed.generation
      let decision = decide(request)
      switch decision {
      case .direct, .bound, .proxied: return decision
      case .refused(let why): throw NetworkRefusal.refused(why)
      case .wait:
        let left = deadline - .now
        guard left > .zero else { throw NetworkRefusal.waiting }
        await changed.wait(after: generation, atMost: left)
        try Task.checkCancellation()
      }
    }
  }

  /// The way something that arrived from `address` was let in, or nil if it may not be.
  func admission(_ traffic: NetworkRequest.Traffic, _ transport: NetworkRequest.Transport, from address: PeerAddress) -> NetworkDecision.Route? {
    let decision = decide(NetworkRequest(traffic: traffic, direction: .incoming, transport: transport, target: .address(address), isPrivate: nil))
    switch decision {
    case .direct, .bound: return decision.route
    // What came straight here didn't come through the proxy, and would show where this device is.
    case .proxied, .refused, .wait: return nil
    }
  }

  /// Whether a datagram from `address` that arrived on a socket made `route` may come in: on this device's own socket only
  /// what may come straight here, through a proxy's relay only what's meant to come through that proxy.
  func admits(_ traffic: NetworkRequest.Traffic, _ transport: NetworkRequest.Transport, from address: PeerAddress, through route: NetworkDecision.Route)
    -> Bool
  {
    let decision = decide(NetworkRequest(traffic: traffic, direction: .incoming, transport: transport, target: .address(address), isPrivate: nil))
    switch decision {
    case .direct, .bound:
      if case .proxied = route { return false }
      return true
    case .proxied(let maker): return route == .proxied(maker.identity)
    case .refused, .wait: return false
    }
  }

  /// Whether peers may connect to this device now: not through a proxy, which hardly any lets anyone through, and not while
  /// connections from peers are off or wait for the route. Nothing listens then, and port forwarding opens nothing.
  var isListeningAllowed: Bool {
    switch decide(NetworkRequest(traffic: .peer, direction: .listening, transport: .tcp, target: .port(0, nil), isPrivate: nil)) {
    case .direct, .bound: true
    case .proxied, .refused, .wait: false
    }
  }

  /// Whether port forwarding may open the listening port on a router now, and through which interface only. Never while
  /// peers may not connect, and only the way the route lets port forwarding go: with everything through the VPN, that's the
  /// VPN's own server, never the router at home, whose port would show the real address.
  func portMappingPermission() -> PortMappingPermission {
    let listening = decide(NetworkRequest(traffic: .peer, direction: .listening, transport: .tcp, target: .port(0, nil), isPrivate: nil))
    switch listening {
    case .direct, .bound: break
    case .proxied: return .notAllowed(String(localized: "Nobody can reach Swirl through a proxy, so no port is opened."))
    case .refused(let why): return .notAllowed(why)
    case .wait: return .notAllowed(NetworkRefusal.waiting.localizedDescription)
    }
    switch decide(NetworkRequest(traffic: .portMapping, direction: .outgoing, transport: .udp, target: .port(0, nil), isPrivate: nil)) {
    case .direct: return .allowed(onlyThrough: nil)
    case .bound(let interface): return .allowed(onlyThrough: interface)
    case .proxied: return .notAllowed(String(localized: "Nobody can reach Swirl through a proxy, so no port is opened."))
    case .refused(let why): return .notAllowed(why)
    case .wait: return .notAllowed(NetworkRefusal.waiting.localizedDescription)
    }
  }

  private func policyChanged(_ generation: Int) {
    // A policy that was replaced has nothing more to say.
    guard policy.withLock({ $0.generation }) == generation else { return }
    // Names may have other addresses the new way, or none that may be looked up.
    resolver.forget()
    reconsider()
    let state = monitor.current
    broadcast(NetworkChange(cause: .policy, old: state, new: state))
  }

  /// Closes connections that went a way that isn't the policy's anymore, and wakes whoever waits for an answer.
  func reconsider() {
    for entry in made.open() where decide(entry.request).route != entry.route {
      logger.info("Closing a connection that may not go that way anymore: \(entry.request.description, privacy: .private(mask: .hash))")
      entry.channel.close()
    }
    changed.signal()
  }

  // MARK: The device's network

  /// Watches the device's networks, until `stopMonitoring`.
  func startMonitoring() {
    monitor.start { [weak self] old, new in self?.deviceChanged(old, new) }
  }

  func stopMonitoring() { monitor.stop() }

  /// Every change of the device's network or of the policy from now on, for as long as the stream is kept.
  func changes() -> AsyncStream<NetworkChange> {
    let (stream, continuation) = AsyncStream<NetworkChange>.makeStream(bufferingPolicy: .bufferingNewest(16))
    let id = UUID()
    continuation.onTermination = { [weak self] _ in self?.subscribers.withLock { _ = $0.removeValue(forKey: id) } }
    subscribers.withLock { $0[id] = continuation }
    return stream
  }

  private func deviceChanged(_ old: NetworkState, _ new: NetworkState) {
    // Names may have other addresses on another network, and ones that weren't found can be found again.
    if new.isAvailable, !old.isAvailable || old.outgoing != new.outgoing || old.gateways != new.gateways { resolver.forget() }
    reconsider()
    broadcast(NetworkChange(cause: .device, old: old, new: new))
  }

  private func broadcast(_ change: NetworkChange) {
    for continuation in subscribers.withLock({ Array($0.values) }) { continuation.yield(change) }
  }

  // MARK: Connections

  /// A connection to a peer, not open yet, made the way the policy says. Waits for the policy at most `limit`.
  func peerChannel(to address: PeerAddress, isPrivate: Bool?, waitingAtMost limit: Duration = .seconds(10)) async throws
    -> any PeerChannel
  {
    let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(address), isPrivate: isPrivate)
    let decision = try await decision(for: request, waitingAtMost: limit)
    let channel: any PeerChannel
    switch decision {
    case .direct: channel = TCPChannel(to: address)
    case .bound(let interface):
      guard let system = systemInterface(for: interface) else { throw NetworkRefusal.missingInterface(interface.name) }
      channel = TCPChannel(to: address, interface: system)
    case .proxied(let maker): channel = try maker.channel(to: address, for: request)
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
    made.add(channel, request: request, route: decision.route)
    return channel
  }

  /// Remembers a connection that someone else made, such as one that a listener took, so that it's closed when the way it
  /// came may not be used anymore.
  func adopt(_ channel: any PeerChannel, request: NetworkRequest, route: NetworkDecision.Route) {
    made.add(channel, request: request, route: route)
  }

  /// A listener for peers' TCP connections on `port`, for IPv4 and IPv6, once it's bound. Nil if the policy doesn't allow
  /// one now or the port is taken.
  func listen(port: UInt16, accept: @escaping @Sendable (any PeerChannel) -> Void, failed: @escaping @Sendable () -> Void) async
    -> PeerListener?
  {
    let request = NetworkRequest(traffic: .peer, direction: .listening, transport: .tcp, target: .port(port, nil), isPrivate: nil)
    let decision = decide(request)
    let interface: NWInterface?
    switch decision {
    case .direct: interface = nil
    case .bound(let wanted):
      guard let system = systemInterface(for: wanted) else { return nil }
      interface = system
    // Hardly any proxy takes connections for someone, and nothing waits for connections either.
    case .proxied, .refused, .wait: return nil
    }
    return await PeerListener.open(port: port, interface: interface, route: decision.route, factory: self, accept: accept, failed: failed)
  }

  // MARK: Datagrams

  /// A UDP socket for `traffic` on `port`, for one kind of address, made the way the policy says, and the way that was.
  func datagramSocket(
    port: UInt16, family: AddressFamily, traffic: NetworkRequest.Traffic, reuse: Bool = false, largest: Int, queue: DispatchQueue,
    handler: @escaping @Sendable (Data, PeerAddress) -> Void
  ) throws -> (socket: UDPSocket, route: NetworkDecision.Route) {
    let request = NetworkRequest(traffic: traffic, direction: .listening, transport: .udp, target: .port(port, family), isPrivate: nil)
    let decision = decide(request)
    var interface: NWInterface?
    switch decision {
    case .direct: break
    case .bound(let wanted):
      guard let system = systemInterface(for: wanted) else { throw NetworkRefusal.missingInterface(wanted.name) }
      interface = system
    // Through the proxy, datagrams go through its relay: see `openMultiplexer`.
    case .proxied: throw NetworkRefusal.unsupported
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
    let recorder = self.recorder
    let socket = try UDPSocket(
      port: port, reuse: reuse, family: family, largest: largest, interface: interface, queue: queue,
      oversized: { recorder.received(.oversized) }, handler: handler)
    return (socket, decision.route)
  }

  /// Sends a datagram for `traffic` through `socket`, if the policy lets it go the way the socket was made. Multicast can
  /// name the interface it leaves through, and uTP's packet-size probes go with the don't-fragment bit.
  func send(
    _ data: Data, to address: PeerAddress, traffic: NetworkRequest.Traffic, isPrivate: Bool?, through socket: UDPSocket,
    madeFor route: NetworkDecision.Route, via interface: MulticastInterface? = nil, dontFragment: Bool = false
  ) -> DatagramOutcome {
    var outcome = DatagramOutcome.dropped
    if data.count <= UDPMultiplexer.largestDatagram {
      let request = NetworkRequest(traffic: traffic, direction: .outgoing, transport: .udp, target: .address(address), isPrivate: isPrivate)
      switch decide(request) {
      case .direct: outcome = DatagramOutcome(socket.send(data, to: address, via: interface, dontFragment: dontFragment))
      case .bound(let interface):
        // Only a socket that's bound to it already. Another could go another way.
        outcome =
          route == .bound(interface)
          ? DatagramOutcome(socket.send(data, to: address, dontFragment: dontFragment))
          : .refused(NetworkRefusal.missingInterface(interface.name).localizedDescription)
      case .proxied: outcome = .refused(NetworkRefusal.unsupported.localizedDescription)
      case .refused(let why): outcome = .refused(why)
      // Like a datagram that was lost on the way: whoever sent it tries again.
      case .wait: outcome = .dropped
      }
    }
    if outcome == .sent { recorder.sent(to: address) } else { recorder.unsent() }
    return outcome
  }

  /// Sends a datagram for `traffic` through a proxy's relay, if the policy lets it go through that same proxy. The address
  /// can be a name, which the proxy looks up.
  func send(
    _ data: Data, to address: PeerAddress, traffic: NetworkRequest.Traffic, isPrivate: Bool?, through relay: any DatagramRelay,
    madeFor route: NetworkDecision.Route
  ) -> DatagramOutcome {
    var outcome = DatagramOutcome.dropped
    if data.count <= UDPMultiplexer.largestDatagram {
      let request = NetworkRequest(traffic: traffic, direction: .outgoing, transport: .udp, target: .address(address), isPrivate: isPrivate)
      switch decide(request) {
      case .proxied(let maker):
        if route == .proxied(maker.identity) { outcome = relay.send(data, to: address) ? .sent : .dropped }
      case .refused(let why): outcome = .refused(why)
      // Not the way it's meant to go now. What it's meant to go through is made in a moment, and whoever sent it tries again.
      case .direct, .bound, .wait: outcome = .dropped
      }
    }
    if outcome == .sent { recorder.sent(to: address) } else { recorder.unsent() }
    return outcome
  }

  /// A shared UDP socket for `traffic`, the way the policy says: on this device, or through the proxy's relay, which then
  /// carries both kinds of address, and names.
  func openMultiplexer(port: UInt16, family: AddressFamily, traffic: NetworkRequest.Traffic = .peer) async throws -> UDPMultiplexer {
    let request = NetworkRequest(traffic: traffic, direction: .listening, transport: .udp, target: .port(port, family), isPrivate: nil)
    if case .proxied(let maker) = decide(request) { return try await UDPMultiplexer(through: maker, factory: self) }
    return try multiplexer(port: port, family: family, traffic: traffic)
  }

  /// A socket that receives `group`'s multicast on `port`, for Local Peer Discovery. Without `joiningDefault`, it joins the
  /// group nowhere yet: the caller joins it on each interface (`MulticastSocket.join`).
  func multicastSocket(
    group: String, port: UInt16, traffic: NetworkRequest.Traffic, joiningDefault: Bool = true, handler: @escaping @Sendable (Data, PeerAddress) -> Void
  ) throws -> MulticastSocket {
    let family = PeerAddress(host: group, port: port).family
    let (socket, route) = try datagramSocket(
      port: port, family: family, traffic: traffic, reuse: true, largest: 2048, queue: DispatchQueue(label: "Swirl.multicast")
    ) { [weak self] data, from in
      guard let self, self.admission(traffic, .udp, from: from) != nil else { return }
      handler(data, from)
    }
    if joiningDefault {
      do { try socket.joinMulticastGroup(group) } catch {
        socket.close()
        throw error
      }
    }
    return MulticastSocket(socket: socket, group: group, route: route, traffic: traffic, factory: self)
  }

  // MARK: Names

  /// The addresses of a name, looked up the way the policy says: with the system's name service when it's direct, with only
  /// the interface's name servers when it's bound. A numeric host is its own address. Through a proxy, this throws
  /// `NetworkRefusal.namesAtProxy`, and whoever wants to reach the name hands it to the proxy instead.
  func resolve(_ host: String, port: UInt16, traffic: NetworkRequest.Traffic, family: AddressFamily? = nil, isPrivate: Bool? = nil) async throws
    -> [PeerAddress]
  {
    guard PeerAddress.numericHost(host) == nil else { return await resolver.resolve(host, port: port, family: family) }
    let request = NetworkRequest(traffic: traffic, direction: .outgoing, transport: .udp, target: .name(host, port: port), isPrivate: isPrivate)
    let decision = try await decision(for: request, waitingAtMost: NameResolver.timeLimit)
    switch decision {
    case .direct, .bound:
      let current = currentPolicy
      return try await resolver.resolve(host, port: port, family: family, way: decision.route) { name in
        try await current.lookUp(name, for: request, timeout: NameResolver.timeLimit)
      }
    // A proxy looks names up itself, so that they don't leave this device.
    case .proxied: throw NetworkRefusal.namesAtProxy
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
  }
}

/// What became of a datagram that was to be sent.
enum DatagramOutcome: Sendable, Equatable {
  case sent
  /// Gone, as if it had been lost on the way.
  case dropped
  /// There's no way to that address from here.
  case unreachable
  /// The policy doesn't let it go, and why.
  case refused(String)

  init(_ outcome: UDPSocket.Outcome) {
    switch outcome {
    case .sent: self = .sent
    case .dropped: self = .dropped
    case .unreachable: self = .unreachable
    }
  }
}

/// A socket for one kind of traffic, such as Local Peer Discovery's. The policy is asked about every datagram.
final class MulticastSocket: Sendable {
  let route: NetworkDecision.Route
  let group: String
  private let socket: UDPSocket
  private let traffic: NetworkRequest.Traffic
  private let factory: NetworkFactory

  init(socket: UDPSocket, group: String, route: NetworkDecision.Route, traffic: NetworkRequest.Traffic, factory: NetworkFactory) {
    self.socket = socket
    self.group = group
    self.route = route
    self.traffic = traffic
    self.factory = factory
  }

  @discardableResult
  func send(_ data: Data, to address: PeerAddress) -> DatagramOutcome {
    factory.send(data, to: address, traffic: traffic, isPrivate: nil, through: socket, madeFor: route)
  }

  /// Sends through one interface, which joined the group there.
  @discardableResult
  func send(_ data: Data, to address: PeerAddress, via interface: MulticastInterface) -> DatagramOutcome {
    factory.send(data, to: address, traffic: traffic, isPrivate: nil, through: socket, madeFor: route, via: interface)
  }

  /// Joins the group on one interface. False if the system refused, such as for an interface that went away.
  func join(_ interface: MulticastInterface) -> Bool { (try? socket.joinMulticastGroup(group, on: interface)) != nil }

  func close() { socket.close() }
}

/// The connections a factory made or adopted, so that they can be closed when the way they went may not be used anymore.
/// They're only held weakly: one that nobody uses is gone.
final class ChannelRegistry: Sendable {
  struct Entry: Sendable {
    let channel: any PeerChannel
    let request: NetworkRequest
    let route: NetworkDecision.Route
  }

  private struct Held {
    weak var channel: (any PeerChannel)?
    let request: NetworkRequest
    let route: NetworkDecision.Route
  }

  private struct State {
    var held: [ObjectIdentifier: Held] = [:]
    /// When to sweep out the ones that are gone.
    var sweepAt = 256
  }

  private let state = Mutex(State())

  func add(_ channel: any PeerChannel, request: NetworkRequest, route: NetworkDecision.Route) {
    state.withLock { state in
      if state.held.count >= state.sweepAt {
        state.held = state.held.filter { $0.value.channel != nil }
        state.sweepAt = max(256, state.held.count * 2)
      }
      state.held[ObjectIdentifier(channel)] = Held(channel: channel, request: request, route: route)
    }
  }

  /// Those that are still there.
  func open() -> [Entry] {
    state.withLock { state in
      state.held.values.compactMap { held in held.channel.map { Entry(channel: $0, request: held.request, route: held.route) } }
    }
  }
}

/// Wakes whoever waits for the policy or the network to change.
final class ChangeSignal: Sendable {
  private enum Slot {
    case pending
    case waiting(CheckedContinuation<Void, Never>)
    case woken
  }

  private struct State {
    var generation = 0
    var slots: [UInt64: Slot] = [:]
    var next: UInt64 = 0
  }

  private let state = Mutex(State())

  /// Counts the changes. A waiter reads it before it asks, so that it doesn't miss one that happens in between.
  var generation: Int { state.withLock { $0.generation } }

  func signal() {
    let woken = state.withLock { state -> [CheckedContinuation<Void, Never>] in
      state.generation += 1
      var woken: [CheckedContinuation<Void, Never>] = []
      for (id, slot) in state.slots {
        switch slot {
        case .pending: state.slots[id] = .woken
        case .waiting(let continuation):
          woken.append(continuation)
          state.slots[id] = nil
        case .woken: break
        }
      }
      return woken
    }
    for continuation in woken { continuation.resume() }
  }

  /// Returns once something changed after `generation`, after `limit`, or when the task is cancelled.
  func wait(after generation: Int, atMost limit: Duration) async {
    let id = state.withLock { state -> UInt64 in
      state.next += 1
      state.slots[state.next] = state.generation == generation ? .pending : .woken
      return state.next
    }
    let timer = Task { [weak self] in
      guard (try? await Task.sleep(for: limit)) != nil else { return }
      self?.wake(id)
    }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let isWaiting = state.withLock { state -> Bool in
          guard case .pending? = state.slots[id] else {
            state.slots[id] = nil
            return false
          }
          state.slots[id] = .waiting(continuation)
          return true
        }
        if !isWaiting { continuation.resume() }
      }
    } onCancel: {
      wake(id)
    }
    timer.cancel()
    state.withLock { _ = $0.slots.removeValue(forKey: id) }
  }

  private func wake(_ id: UInt64) {
    let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
      switch state.slots[id] {
      case .pending?:
        state.slots[id] = .woken
        return nil
      case .waiting(let continuation)?:
        state.slots[id] = nil
        return continuation
      case .woken?, nil:
        return nil
      }
    }
    continuation?.resume()
  }
}
