import Foundation
import OSLog

/// Why the session's network is built again.
enum NetworkRebuild: Sendable {
  /// The session starts.
  case start
  /// The settings changed.
  case settings(old: SessionConfiguration, new: SessionConfiguration)
  /// Something may have to be made again: the device's network or the policy changed, or the listener failed.
  case repair
  /// The VPN opened another port, which it forwards to the same port here, or nil to go back to the settings' port.
  case follow(UInt16?)
}

/// The session's listener, the shared UDP sockets on the same port, the DHT and Local Peer Discovery. They're built again,
/// while transfers go on, whenever the port, a setting, the device's network or the policy changes. Everything comes from
/// the session's `NetworkFactory`, and transfers find it in `SessionNetwork`.
extension TorrentSession {
  // MARK: Starting and stopping

  /// Opens the listener and the shared UDP sockets on one port, starts the DHT and Local Peer Discovery as the settings
  /// say, and watches the device's network.
  func startNetwork() async {
    // uTP's manager comes first, so that it goes over the sockets as soon as they're there (TorrentSession+UTP.swift).
    startUTP()
    network.watch { [weak self] change in await self?.networkChanged(change) }
    // Whether transfers may try to connect: not while the route waits, such as for the VPN.
    _ = routeChanged()
    await network.serially { [weak self] in await self?.buildNetwork(.start) }
  }

  /// Follows changed settings: another port, the DHT or Local Peer Discovery on or off, less to recognize.
  func reconfigureNetwork(from old: SessionConfiguration, to new: SessionConfiguration) async {
    guard old.listenPort != new.listenPort || old.dhtEnabled != new.dhtEnabled || old.lpdEnabled != new.lpdEnabled || old.privacy != new.privacy
    else { return }
    await network.serially { [weak self] in await self?.buildNetwork(.settings(old: old, new: new)) }
    // Trackers and the DHT hear the transfers' new IDs, and peers see as little as was asked for from now on.
    if old.privacy != new.privacy { for id in order { await controllers[id]?.reannounce(isNews: true) } }
  }

  /// Closes the listener, stops the DHT after saving the nodes it knows, and Local Peer Discovery. Nothing is built anymore
  /// afterwards. The shared UDP sockets stay until `closeSockets`, so that the last announcements reach UDP trackers.
  func stopNetwork() async {
    network.stopWatching()
    await network.serially { [weak self] in await self?.takeNetworkDown() }
  }

  /// Closes the shared UDP sockets, last of all.
  func closeSockets() async {
    stopUTP()
    for multiplexer in network.takeMultiplexers() { await multiplexer.shut() }
  }

  // MARK: Building

  /// Brings the listener, the sockets, the DHT and Local Peer Discovery to what the settings, the device and the policy
  /// ask for now. Whatever is right already stays, so this can run as often as anything changes.
  func buildNetwork(_ reason: NetworkRebuild) async {
    guard !network.isStopped else { return }
    let config = configuration
    var hasMoved = false
    switch portChoice(reason, config) {
    case .keep(let port): await repairNetwork(on: port)
    case .configured(let port): hasMoved = await moveNetwork(preferring: port)
    case .random: hasMoved = await moveNetwork(preferring: nil)
    }
    await arrangeDHT(config)
    arrangeLPD(config)
    guard hasMoved else { return }
    if case .start = reason { return }
    // Trackers hand out the new port from now on, and DHT nodes hear it with the next search.
    for id in order { await controllers[id]?.reannounce(isNews: true) }
  }

  private enum PortChoice {
    case keep(UInt16)
    case configured(UInt16)
    case random
  }

  private func portChoice(_ reason: NetworkRebuild, _ config: SessionConfiguration) -> PortChoice {
    let current = portBox.withLock { $0 }
    let fromSettings: PortChoice = config.listenPort == 0 ? .random : .configured(config.listenPort)
    switch reason {
    case .start: return config.randomizePortOnLaunch ? .random : fromSettings
    // The port it has already, such as one it took when the chosen one was taken, stays.
    case .settings(let old, let new) where old.listenPort != new.listenPort:
      return current != 0 && new.listenPort == current ? .keep(current) : fromSettings
    case .settings, .repair:
      // Nothing could be opened before: as at the start.
      guard current != 0 else { return config.randomizePortOnLaunch ? .random : fromSettings }
      return .keep(current)
    case .follow(let port):
      guard let port else { return current == config.listenPort ? .keep(current) : fromSettings }
      return port == current ? .keep(current) : .configured(port)
    }
  }

  /// Opens a listener and the shared UDP sockets on a new port and puts them in place of the old ones. A port that was
  /// chosen is tried first and kept even if UDP can't have it; others are random and have to work for both. False if no
  /// port could be opened.
  ///
  /// While peers may not connect, such as through a proxy, nothing listens: the port is then only UDP's on this device, if
  /// UDP goes straight there or through the VPN, and the one that's announced. Through a proxy, UDP takes its relay.
  private func moveNetwork(preferring chosen: UInt16?) async -> Bool {
    let factory = network.factory
    let traffic = sharedUDPTraffic(configuration)
    let mayListen = factory.isListeningAllowed
    for attempt in 0..<5 {
      let isChosen = attempt == 0 && chosen != nil
      let port = isChosen ? chosen ?? 0 : UInt16.random(in: 49152...65000)
      var listener: PeerListener?
      if mayListen {
        guard let opened = await openListener(on: port) else { continue }
        listener = opened
      }
      let v4 = try? factory.multiplexer(port: port, family: .ipv4, traffic: traffic)
      let udp = NetworkRequest(traffic: traffic, direction: .listening, transport: .udp, target: .port(port, .ipv4), isPrivate: nil)
      let mayHaveUDP: Bool =
        switch factory.decide(udp) {
        case .direct, .bound: true
        case .proxied, .refused, .wait: false
        }
      // Someone else has UDP on this port.
      if v4 == nil, mayHaveUDP, !isChosen {
        listener?.close()
        continue
      }
      let v6 = try? factory.multiplexer(port: port, family: .ipv6, traffic: traffic)
      if v4 == nil, mayHaveUDP { logger.error("No UDP on port \(port, privacy: .public): the DHT waits, and UDP trackers use sockets of their own") }
      network.replaceListener(listener)?.close()
      let previous = [network.replaceMultiplexer(v4, for: .ipv4), network.replaceMultiplexer(v6, for: .ipv6)].compactMap { $0 }
      portBox.withLock { $0 = port }
      // The DHT goes over to the new sockets before the old ones close.
      await network.dht?.attach(ipv4: v4, ipv6: v6)
      for multiplexer in previous { await multiplexer.shut() }
      await arrangeProxiedUDP()
      if mayListen { logger.info("Listening on port \(port, privacy: .public)") } else { logger.info("Not listening: port \(port, privacy: .public) is only announced") }
      return true
    }
    logger.error("Could not open a listening port")
    return false
  }

  /// Makes again, on the same port, what isn't there, failed, or was made a way the policy doesn't want anymore.
  private func repairNetwork(on port: UInt16) async {
    let factory = network.factory
    let listening = NetworkRequest(traffic: .peer, direction: .listening, transport: .tcp, target: .port(port, nil), isPrivate: nil)
    let listener = network.listener
    if !factory.isListeningAllowed {
      // Through a proxy, or while connections from peers are off or wait, nobody may connect to this device.
      network.replaceListener(nil)?.close()
    } else if listener == nil || listener?.isReady != true || listener?.route != factory.decide(listening).route {
      let old = network.replaceListener(nil)
      old?.close()
      // A listener that was just closed may hold on to the port for a moment.
      for attempt in 0..<(old == nil ? 1 : 3) {
        if attempt > 0 { try? await Task.sleep(for: .milliseconds(200 * attempt)) }
        if let new = await openListener(on: port) {
          network.replaceListener(new)?.close()
          break
        }
      }
    }
    let traffic = sharedUDPTraffic(configuration)
    for family in AddressFamily.allCases {
      let request = NetworkRequest(traffic: traffic, direction: .listening, transport: .udp, target: .port(port, family), isPrivate: nil)
      let decision = factory.decide(request)
      if let existing = network.multiplexer(family), existing.route == decision.route, existing.isOpen { continue }
      if let old = network.replaceMultiplexer(nil, for: family) {
        await network.dht?.detach(family)
        // The same port is taken again, so the old socket has to let go of it first.
        await old.shut()
      }
      // Through a proxy, one relay carries both kinds of address: it's made below.
      if case .proxied = decision { continue }
      if let new = try? factory.multiplexer(port: port, family: family, traffic: traffic) {
        network.replaceMultiplexer(new, for: family)?.close()
      }
    }
    await arrangeProxiedUDP()
  }

  private func openListener(on port: UInt16) async -> PeerListener? {
    await network.factory.listen(
      port: port,
      accept: { [weak self] channel in
        guard let self else { return channel.close() }
        Task.detached(priority: .utility) { await self.acceptIncoming(channel) }
      },
      failed: { [weak self] in
        Task { await self?.listenerFailed() }
      })
  }

  /// The listener stopped by itself. It's opened again, but not again and again if the port keeps failing.
  func listenerFailed() async {
    logger.error("Listener failed")
    if !network.mayRepair() { try? await Task.sleep(for: SessionNetwork.repairInterval) }
    await network.serially { [weak self] in await self?.buildNetwork(.repair) }
  }

  private func arrangeLPD(_ config: SessionConfiguration) {
    // With less to recognize, Swirl doesn't call out on the local network either.
    guard config.lpdEnabled, !config.privacy.lessToRecognize else {
      network.replaceLPD(nil)?.close()
      return
    }
    let factory = network.factory
    let request = NetworkRequest(
      traffic: .localDiscovery, direction: .listening, transport: .udp, target: .port(LocalPeerDiscovery.port, .ipv4), isPrivate: nil)
    // Networks that came since are joined, on both kinds of address.
    if let lpd = network.lpd, lpd.route == factory.decide(request).route { return lpd.refreshInterfaces() }
    network.replaceLPD(nil)?.close()
    do {
      let lpd = try LocalPeerDiscovery(factory: factory) { [weak self] hash, peer in
        Task { await self?.localPeerFound(hash: hash, peer: peer) }
      }
      network.replaceLPD(lpd)?.close()
    } catch {
      logger.notice("Local Peer Discovery unavailable: \(error.kindForLog, privacy: .public)")
    }
  }

  private func takeNetworkDown() async {
    network.stop()
    stopFollowingRelay()
    network.replaceListener(nil)?.close()
    network.replaceLPD(nil)?.close()
    if let dht = network.replaceDHT(nil) {
      await saveDHT(dht)
      await dht.stop()
    }
  }

  // MARK: The device's network

  /// Another network, other addresses or none: transfers wait while there's none, and when this device can be reached
  /// somewhere else, trackers and the DHT are told. Then whatever has to be is built again.
  func networkChanged(_ change: NetworkChange) async {
    if change.cause == .device {
      networkAvailable.withLock { $0 = change.new.isAvailable }
      // Mobile data or another Wi-Fi can be what the conditions hold transfers back for.
      requestQueueUpdate()
      // uTP measures delays and packet sizes again on the new way, and tries again what didn't get through before.
      if change.isRestored || change.hasMoved { network.transports.networkChanged() }
      if change.isRestored {
        logger.info("Network restored")
        eventContinuation.yield(.networkRestored)
        await network.dht?.networkChanged()
        for id in order { await controllers[id]?.networkRestored() }
      } else if change.hasMoved {
        logger.info("The network changed")
        // Web downloads and cloud uploads hear it first, through the apps' stores: what went over the old network may hang
        // until it times out, and they start it again at once.
        eventContinuation.yield(.networkMoved)
        await network.dht?.networkChanged()
        for id in order { await controllers[id]?.reannounce(isNews: true) }
      }
    }
    // The route can change with the device's network, such as when the VPN goes, and by itself.
    let isRouteBack = routeChanged()
    guard !network.isStopped else { return }
    await network.serially { [weak self] in await self?.buildNetwork(.repair) }
    if isRouteBack { await routeCameBack() }
  }

  // MARK: Incoming connections

  nonisolated func acceptIncoming(_ channel: any PeerChannel) async {
    let host = channel.remoteAddress?.host ?? ""
    guard doorway.enter(host) else {
      channel.close()
      return
    }
    guard connections.reserve() else {
      doorway.leave(host)
      channel.close()
      return
    }
    defer { doorway.leave(host) }
    do {
      try await channel.open(timeout: .seconds(10))
      let limit = channel.closeAfter(.seconds(15))
      defer { limit.cancel() }
      let first = try await channel.receive(exactly: 20)
      let transport: PeerTransport
      let handshake: Handshake
      let encryption = configurationBox.withLock { $0.encryption }
      if first.first == 19, first.dropFirst() == Handshake.protocolString {
        let plain = try Handshake.decode(first + (try await channel.receive(exactly: 48)))
        // The connection check's service while a check runs, also where encryption is required: TorrentSession+Reachability.swift.
        if await answerConnectionCheck(plain, on: channel) { throw ChannelError.closed }
        guard encryption != .require else { throw ChannelError.protocolViolation("plaintext refused") }
        transport = PeerTransport(channel: channel)
        handshake = plain
      } else {
        guard encryption != .disabled else { throw ChannelError.protocolViolation("encryption disabled") }
        // Within the session's budget for Diffie-Hellman steps: TorrentSession+Encryption.swift.
        transport = try await answerEncrypted(channel, firstBytes: first, allowPlaintext: encryption == .prefer)
        handshake = try Handshake.decode(try await transport.read(exactly: Handshake.length))
      }
      guard let controller = await controller(forWireHash: handshake.infoHash), await controller.acceptsIncoming,
        let address = channel.remoteAddress
      else {
        throw ChannelError.protocolViolation("no matching torrent")
      }
      await controller.attach(transport: transport, handshake: handshake, address: address, incoming: true, source: .incoming)
    } catch {
      Trace.log("incoming failed: \(error)")
      channel.close()
      connections.release()
    }
  }

  func controller(forWireHash hash: Data) -> TorrentController? {
    controllers.values.first { $0.infoHashes.matches(wireHash: hash) }
  }

  func localPeerFound(hash: Data, peer: PeerAddress) async {
    guard let controller = controller(forWireHash: hash), await !controller.isPrivate else { return }
    await controller.discoveredLocalPeer(peer)
  }
}
