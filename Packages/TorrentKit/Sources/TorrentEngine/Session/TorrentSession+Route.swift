import Foundation
import NetworkRoute

/// What the route means for the session now, for the apps to show where people look for it.
public struct SessionRoute: Sendable, Hashable {
  /// What doesn't go now, and why.
  public struct Problem: Sendable, Hashable, Identifiable {
    public var kind: TrafficKind
    public var transport: NetworkRoute.Transport
    /// In words people can read, such as "Waiting for the VPN. Swirl only connects through it."
    public var message: String
    /// It waits for the route, such as for the VPN, and goes on by itself once that's there. Otherwise it's off.
    public var isWaiting: Bool

    public init(kind: TrafficKind, transport: NetworkRoute.Transport, message: String, isWaiting: Bool) {
      self.kind = kind
      self.transport = transport
      self.message = message
      self.isWaiting = isWaiting
    }

    public var id: String { "\(kind.rawValue).\(transport.rawValue)" }
  }

  /// Peers may connect to this device: no proxy in between, and connections from peers neither off nor waiting. Nothing
  /// listens otherwise, and port forwarding opens nothing on the router.
  public var acceptsIncoming = true
  /// What the session would use and can't now: peers, trackers, the DHT and Local Peer Discovery, by how they travel.
  public var problems: [Problem] = []

  public init() {}
}

/// The route for the whole session: which router it follows, whether peers may connect, UDP through a proxy's relay, and
/// what transfers do while the route waits.
extension TorrentSession {
  /// How long to wait before UDP through the proxy is tried again, after the proxy couldn't be reached or closed it.
  static let relayRetryInterval: Duration = .seconds(30)

  /// Follows `router` from now on, for every connection, listener, socket, name and datagram of the session, and for its
  /// HTTP trackers. It applies while transfers go on: what may not go its way anymore closes at once, and the listener and
  /// sockets are made again. Until this is called, the session follows `NetworkRouter.shared`, the one the apps configure.
  public nonisolated func useRouter(_ router: NetworkRouter) {
    network.router.withLock { $0 = router }
    network.factory.setPolicy(Self.policy(for: router, filter: network.addressFilter))
  }

  /// The router the session follows.
  public nonisolated var router: NetworkRouter { network.router.withLock { $0 } }

  /// Whether peers may connect to this device now: not through a proxy, and not while connections from peers are off or
  /// wait. Port forwarding opens nothing on a router while they may not.
  public nonisolated var isListeningAllowed: Bool { network.factory.isListeningAllowed }

  /// Everything the session's factory asks, in order: the blocklists and bans first, which only ever say no or not yet,
  /// and then the route, which decides the way.
  static func policy(for router: NetworkRouter, filter: AddressFilter) -> any NetworkPolicy {
    NetworkPolicies([AddressFilterPolicy(filter: filter), RoutedNetworkPolicy(router: router)])
  }

  /// Whom the shared UDP socket is for, which decides the way it's made: the DHT while it's on, and otherwise UDP trackers.
  func sharedUDPTraffic(_ config: SessionConfiguration) -> NetworkRequest.Traffic {
    config.dhtEnabled ? .dht : .tracker
  }

  // MARK: UDP through the proxy

  /// Through a proxy, the DHT and UDP trackers share one relay of the proxy's, for both kinds of address and for names. If the
  /// proxy refuses UDP, the router turns off what needs it and says why. If it can't be reached, or closes the relay later,
  /// it's tried again a little later. Nothing ever goes around it.
  func arrangeProxiedUDP() async {
    let factory = network.factory
    let traffic = sharedUDPTraffic(configuration)
    let request = NetworkRequest(traffic: traffic, direction: .listening, transport: .udp, target: .port(0, .ipv4), isPrivate: nil)
    guard case .proxied(let maker) = factory.decide(request) else {
      network.datagramProblem.withLock { $0 = nil }
      return
    }
    if let existing = network.multiplexer(.ipv4), existing.isThroughProxy, existing.route == .proxied(maker.identity), existing.isOpen { return }
    do {
      let relay = try await UDPMultiplexer(through: maker, factory: factory)
      guard !network.isStopped else { return relay.close() }
      let previous = [network.replaceMultiplexer(relay, for: .ipv4), network.replaceMultiplexer(relay, for: .ipv6)].compactMap { $0 }
      network.datagramProblem.withLock { $0 = nil }
      await network.dht?.attach(ipv4: relay, ipv6: relay)
      for old in previous where old !== relay { await old.shut() }
      followRelay(relay)
      logger.info("UDP goes through the proxy")
    } catch {
      network.datagramProblem.withLock { $0 = error.localizedDescription }
      logger.notice("No UDP through the proxy: \(error.kindForLog, privacy: .public)")
      retryRelay(after: Self.relayRetryInterval)
    }
  }

  /// Notices when the proxy closes its relay, such as when it restarts, so that it's made again.
  private func followRelay(_ relay: UDPMultiplexer) {
    let network = self.network
    let task = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled, network.multiplexer(.ipv4) === relay else { return }
        if !relay.isOpen {
          await self?.relayLost()
          return
        }
      }
    }
    network.relayRetry.withLock { slot in
      slot?.cancel()
      slot = task
    }
  }

  private func retryRelay(after delay: Duration) {
    let task = Task { [weak self] in
      guard (try? await Task.sleep(for: delay)) != nil, let self else { return }
      await self.relayLost()
    }
    network.relayRetry.withLock { slot in
      slot?.cancel()
      slot = task
    }
  }

  /// Everything is made again, which tries the proxy's relay once more.
  private func relayLost() async {
    guard !network.isStopped else { return }
    await network.serially { [weak self] in await self?.buildNetwork(.repair) }
  }

  /// Ends the watch on the proxy's relay and any try that's due, when the network is taken down.
  func stopFollowingRelay() {
    network.relayRetry.withLock { slot in
      slot?.cancel()
      slot = nil
    }
  }

  // MARK: Waiting for the route

  /// Notes whether transfers may connect to peers now, and says whether the route just came back after it waited. While it
  /// waits, transfers don't try, so that they don't give up on the peers they know.
  func routeChanged() -> Bool {
    let probe = NetworkRequest(
      traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(PeerAddress(host: "192.0.2.1", port: 6881)), isPrivate: nil)
    let isReady: Bool =
      switch network.factory.decide(probe) {
      case .direct, .bound, .proxied: true
      case .refused, .wait: false
      }
    let wasReady = network.routeIsReady.withLock { ready in
      defer { ready = isReady }
      return ready
    }
    if wasReady, !isReady { logger.notice("Waiting for the route: transfers don't connect until it's there") }
    return isReady && !wasReady
  }

  /// The route is there again: transfers try their peers at once, and trackers and the DHT hear from where this device is now.
  func routeCameBack() async {
    logger.info("The route is back")
    await network.dht?.networkChanged()
    for id in order { await controllers[id]?.networkRestored() }
  }

  // MARK: What people see

  /// What doesn't go now, from the router the session follows, and whether peers may connect.
  func routeStatus() -> SessionRoute {
    let config = configuration
    let router = network.router.withLock { $0 }
    var status = SessionRoute()
    status.acceptsIncoming = network.factory.isListeningAllowed
    var asked: [(TrafficKind, NetworkRoute.Transport)] = [(.outgoingPeers, .tcp), (.incomingPeers, .tcp), (.trackers, .tcp), (.trackers, .udp)]
    if config.dhtEnabled { asked.append((.dht, .udp)) }
    if config.lpdEnabled, !config.privacy.lessToRecognize { asked.append((.localDiscovery, .udp)) }
    for (kind, transport) in asked {
      switch router.decide(for: kind, transport: transport) {
      case .off(let why): status.problems.append(SessionRoute.Problem(kind: kind, transport: transport, message: why.description, isWaiting: false))
      case .waiting(let why): status.problems.append(SessionRoute.Problem(kind: kind, transport: transport, message: why.description, isWaiting: true))
      case .direct, .interface, .proxy: break
      }
    }
    if config.dhtEnabled, let problem = network.datagramProblem.withLock({ $0 }), !status.problems.contains(where: { $0.kind == .dht }) {
      status.problems.append(SessionRoute.Problem(kind: .dht, transport: .udp, message: problem, isWaiting: true))
    }
    return status
  }
}
