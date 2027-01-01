import Foundation
import NetworkRoute
import OSLog

/// The connection check for the session: the signs gathered with every refresh and judged into
/// `SessionStatistics.reachability`, and the check from outside, which asks the service of the build configuration to connect
/// back and counts only what this device's own listener saw.
extension TorrentSession {
  /// The check's service: Info.plist's `ConnectionCheckService` on Apple's systems, or what Android's app hands over. Nil or an
  /// address that isn't plain HTTP leaves the check from outside out, and the apps don't show its button.
  public nonisolated func useConnectionCheckService(_ address: String?) {
    reachability.useService(address)
  }

  // MARK: Every refresh

  /// Judges the lines from what's known now. What DHT nodes, peers and trackers say is asked for every 15 seconds.
  func tendReachability(_ stats: inout SessionStatistics, _ snapshots: [TorrentSnapshot]) async {
    let now = Date()
    let config = configuration
    let device = network.factory.monitor.current
    let way = peerWay(stats.route)
    // Others only have a reason to connect while a transfer is announced.
    let running = snapshots.contains { $0.activity == .downloading || $0.activity == .seeding || $0.activity == .fetchingMetadata }
    let key = SessionReachability.Key(
      port: stats.listenPort, outgoing: device.outgoing, gateways: device.gateways, interface: device.interfaces.first?.name, way: way)
    if reachability.claimsAreDue(at: now) { reachability.store(await addressClaims(), at: now) }
    let before = reachability.observe(key, running: running, at: now)
    var signs = ReachabilitySigns(
      now: now, since: before.since, runningSince: before.runningSince, port: stats.listenPort, isListening: stats.isListening,
      hasUDP: AddressFamily.allCases.contains { network.multiplexer($0) != nil })
    signs.way = way
    if case .direct = way { signs.systemVPN = device.interfaces.first?.kind == .other }
    signs.mapping = stats.portMapping
    signs.contacts = network.factory.recorder.signals
    signs.isNetworkAvailable = device.isAvailable
    signs.ipv4 = device.outgoing[.ipv4]
    signs.ipv6 = device.outgoing[.ipv6].flatMap { Gateways.isGlobalIPv6($0) ? $0 : nil }
    signs.dhtIsOn = config.dhtEnabled
    signs.dhtProblem = stats.route.problems.first { $0.kind == .dht }
    signs.dhtNodes = stats.dhtNodes
    signs.dhtReadOnly = stats.dhtReadOnly
    signs.dhtSays = before.claims.dht
    signs.peersSay = before.claims.peers
    signs.trackersSay = before.claims.trackers
    signs.usesUTP = config.transports.mode.usesUTP
    signs.utp = stats.utp
    signs.check = before.check
    stats.reachability = Reachability.judge(signs)
  }

  /// The way connections from and to peers go now, as the factory's policy decides it.
  func peerWay(_ route: SessionRoute) -> ReachabilitySigns.Way {
    let factory = network.factory
    let probe = PeerAddress(host: "192.0.2.1", port: 6881)
    if case .proxied = factory.decide(NetworkRequest(traffic: .peer, direction: .outgoing, transport: .tcp, target: .address(probe), isPrivate: nil)) {
      return .proxy
    }
    let incoming = route.problems.first { $0.kind == .incomingPeers }
    switch factory.decide(NetworkRequest(traffic: .peer, direction: .listening, transport: .tcp, target: .port(0, nil), isPrivate: nil)) {
    case .direct: return .direct
    // Apple's systems don't say which interfaces are VPNs: one that isn't Wi-Fi, mobile data or a cable is taken for one.
    case .bound(let interface): return interface.kind == .other ? .vpn(interface.name) : .interface(interface.name)
    case .proxied: return .proxy
    case .refused(let why): return .off(incoming?.message ?? why)
    case .wait: return .waiting(incoming?.message ?? NetworkRefusal.waiting.localizedDescription)
    }
  }

  /// What DHT nodes, peers and trackers said lately that this device's address is, counted by networks, so that many
  /// addresses of one network count once. Only addresses that others could reach count.
  private func addressClaims() async -> SessionReachability.Claims {
    var claims = SessionReachability.Claims()
    if let dht = network.dht {
      claims.dht[.ipv4] = await dht.ipv4.addressTally()
      claims.dht[.ipv6] = await dht.ipv6.addressTally()
    }
    var reports: [String: [UInt8]] = [:]
    for id in order {
      guard let said = await controllers[id]?.reportedOutsideAddresses() else { continue }
      reports.merge(said) { _, latest in latest }
    }
    var networks: [AddressFamily: [String: Set<NetworkKey>]] = [:]
    for (reporter, bytes) in reports {
      guard let host = TorrentController.address(bytes, port: 0)?.host, Self.isReachableAddress(host), let key = NetworkKey(reporter) else { continue }
      networks[PeerAddress(host: host, port: 0).family, default: [:]][host, default: []].insert(key)
    }
    for (family, named) in networks {
      let counts = named.mapValues(\.count)
      claims.peers[family] = AddressTally(counts: counts, total: counts.values.reduce(0, +))
    }
    let recent = Date().addingTimeInterval(-2 * 3600)
    var trackers: [AddressFamily: [String: Set<String>]] = [:]
    for hint in await trackerAddressHints() where hint.date > recent {
      guard let host = PeerAddress.numericHost(hint.address), Self.isReachableAddress(host) else { continue }
      trackers[PeerAddress(host: host, port: 0).family, default: [:]][host, default: []].insert(hint.tracker)
    }
    for (family, named) in trackers {
      let counts = named.mapValues(\.count)
      claims.trackers[family] = AddressTally(counts: counts, total: counts.values.reduce(0, +))
    }
    return claims
  }

  /// A public IPv4 address, or a global IPv6 one: what others on the internet could connect to.
  static func isReachableAddress(_ host: String) -> Bool {
    host.contains(":") ? Gateways.isGlobalIPv6(host) : IPv4Kind(host) == .public
  }

  // MARK: The check from outside

  /// "Check from outside": asks the service to connect back over IPv4 and over IPv6, each where this device has such an
  /// address, the way connections to peers go, so that it tries the address peers see. It does nothing while a check runs,
  /// shortly after the last one, without a service, or while nothing could reach Swirl anyway, such as through a proxy.
  public func checkReachability() async {
    let now = Date()
    guard let service = reachability.service, statistics.reachability.check.unavailableReason == nil, reachability.begin(at: now) else { return }
    let logger = Logger(subsystem: "Swirl", category: "Reachability")
    wake()
    let device = network.factory.monitor.current
    var families: [AddressFamily] = []
    if let v4 = device.outgoing[.ipv4], IPv4Kind(v4) != .translated { families.append(.ipv4) }
    if let v6 = device.outgoing[.ipv6], Gateways.isGlobalIPv6(v6) { families.append(.ipv6) }
    var tests = ["tcp"]
    if configuration.transports.mode.usesUTP, statistics.utp.isOn { tests.append("utp") }
    // A DHT that only asks answers no one, so the service's question would get no answer either.
    if configuration.dhtEnabled, network.dht != nil, !statistics.dhtReadOnly { tests.append("dht") }
    var results: [ConnectionCheckStatus.Result] = []
    var retryAfter: Int?
    for family in families {
      let ports = checkedPorts(over: family)
      let (result, wait) = await askCheckService(service, family: family, tcpPort: ports.tcp, udpPort: ports.udp, tests: tests)
      results.append(result)
      if let wait { retryAfter = max(retryAfter ?? 0, wait) }
      // A service that's busy is busy for the other kind of address too.
      if wait != nil { break }
    }
    let found = results.map { "\($0.family.rawValue) tcp \($0.tcp.rawValue) utp \($0.utp.rawValue)" }.joined(separator: ", ")
    logger.info("The connection check is done: \(found, privacy: .public)")
    reachability.finish(results, retryAfter: retryAfter, at: Date())
    wake()
    // The button can be used again once the pause is over.
    let pause = max(SessionReachability.cooldown, TimeInterval(retryAfter ?? 0)) + 1
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(pause))
      await self?.wake()
    }
  }

  /// The ports the service is asked to try over `family`, those that others there are told: over IPv4 the router's while it
  /// forwards them, over IPv6 the local one, which the router's firewall opens as it is.
  nonisolated func checkedPorts(over family: AddressFamily) -> (tcp: UInt16, udp: UInt16) {
    let local = portBox.withLock { $0 }
    return (network.portMapper.announcedPort(.tcp, over: family, local: local), network.portMapper.announcedPort(.udp, over: family, local: local))
  }

  /// One question to the service, over one kind of address, with a token of its own. The service's handshakes carry it,
  /// which is how the listener tells them apart from everyone else's. Also hands back how long the service asked to wait.
  private nonisolated func askCheckService(
    _ service: ConnectionCheckProtocol.Service, family: AddressFamily, tcpPort: UInt16, udpPort: UInt16, tests: [String]
  ) async -> (ConnectionCheckStatus.Result, Int?) {
    var result = ConnectionCheckStatus.Result(family: family, date: Date())
    result.port = tcpPort
    let token = Data.random(count: 20)
    let factory = network.factory
    reachability.expect(token, family: family)
    var retryAfter: Int?
    do {
      let addresses: [PeerAddress]
      if let numeric = PeerAddress.numericHost(service.host) {
        addresses = [PeerAddress(host: numeric, port: service.port)]
      } else {
        addresses = try await factory.resolve(service.host, port: service.port, traffic: .peer, family: family)
      }
      guard let address = addresses.first(where: { $0.family == family }) else {
        _ = reachability.takeSeen(token)
        let name = family == .ipv4 ? "IPv4" : "IPv6"
        result.problem = String(localized: "The connection check service has no address for \(name).")
        return (result, nil)
      }
      let channel = try await factory.peerChannel(to: address, isPrivate: nil, waitingAtMost: .seconds(5))
      defer { channel.close() }
      let limit = channel.closeAfter(ConnectionCheckProtocol.answerTime)
      defer { limit.cancel() }
      try await channel.open(timeout: ConnectionCheckProtocol.connectTime)
      try await channel.send(ConnectionCheckProtocol.request(service, token: token, tcpPort: tcpPort, udpPort: udpPort, tests: tests))
      let answer = try await ConnectionCheckProtocol.read(from: channel)
      let seen = reachability.takeSeen(token)
      if let address = answer.address, PeerAddress(host: address, port: 0).family == family { result.address = address }
      result.tcp = Self.outcome(seen: seen.tcp != nil, said: answer.tcp, asked: tests.contains("tcp"))
      result.utp = Self.outcome(seen: seen.utp != nil, said: answer.utp, asked: tests.contains("utp"))
      // Only the service can tell whether the DHT answered it.
      result.dht = Self.outcome(seen: answer.dht == .reached, said: answer.dht, asked: tests.contains("dht"))
    } catch let failure as ConnectionCheckProtocol.Failure {
      _ = reachability.takeSeen(token)
      result.problem = failure.message
      if case .busy(let after) = failure { retryAfter = after ?? 300 }
    } catch let refusal as NetworkRefusal {
      _ = reachability.takeSeen(token)
      result.problem = refusal.localizedDescription
    } catch {
      _ = reachability.takeSeen(token)
      result.problem = String(localized: "The connection check service couldn’t be reached.")
    }
    result.date = Date()
    return (result, retryAfter)
  }

  /// Reached only if the listener saw it. The service's word alone is enough for the rest, never for that.
  static func outcome(seen: Bool, said: ConnectionCheckProtocol.Said, asked: Bool) -> ConnectionCheckStatus.Outcome {
    guard asked else { return .notTested }
    if seen { return .reached }
    switch said {
    case .notTested: return .notTested
    case .wrongAnswer: return .answeredElsewhere
    case .reached, .noAnswer, .refused, .failed: return .notReached
    }
  }

  /// A plaintext handshake arrived at the listener: if it carries the token of a check that runs, it's the service's, which
  /// is answered with the token and then closed. Even where encryption is required, because it carries nothing else and the
  /// person asked for it.
  nonisolated func answerConnectionCheck(_ handshake: Handshake, on channel: any PeerChannel) async -> Bool {
    guard let address = channel.remoteAddress, let reply = reachability.answer(handshake.infoHash, from: address, over: channel.kind) else {
      return false
    }
    try? await channel.send(reply)
    return true
  }
}

extension DHTNode {
  /// How many networks name each address as this node's now (BEP 42's `ip`), for the connection check.
  func addressTally() -> AddressTally {
    let counts = votes.tally(at: clock.now()).filter { TorrentSession.isReachableAddress($0.key) }
    return AddressTally(counts: counts, total: counts.values.reduce(0, +))
  }
}

extension TorrentController {
  /// What this transfer's peers said this device's address is (BEP 10's `yourip`), by the peer that said it.
  func reportedOutsideAddresses() -> [String: [UInt8]] { seeding.outsideVotes }
}
