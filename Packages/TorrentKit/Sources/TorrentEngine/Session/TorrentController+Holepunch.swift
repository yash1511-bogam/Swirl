import Foundation

/// Holepunching (BEP 55): two peers that are both behind closed routers meet when a third, connected to both,
/// introduces them, and both open a uTP connection to each other at once, so that each router takes the other's packets
/// for answers to its own.
///
/// - Asking: a connection to an address that peer exchange brought gets no answer at all, while this device can't be
///   reached or that peer likely can't. The peer that passed it on, if it speaks `ut_holepunch`, is asked for a rendezvous.
/// - Being asked: a connect from such a peer starts a uTP connection to the address it names at once. It goes the way
///   every connection goes (TorrentController+Connect.swift), only by uTP and waiting longer, and the twin rule keeps one
///   when both ends' connections open (TorrentController+Transports.swift).
/// - Introducing: a rendezvous for a peer that's connected here and speaks it sends a connect to both; otherwise an error
///   with BEP 55's code.
///
/// Never for private torrents (BEP 27), never to this device's own addresses, nor to a private network at the word of a
/// peer on the internet. Through a proxy it's off, because a punch has to go straight between both sides; with a VPN it
/// goes through the VPN like everything else. How often each peer and all transfers together may ask, introduce and start
/// punches, and how many run at once, is limited (`ControllerHolepunch`, `HolepunchGate`).
extension TorrentController {
  /// An address on the internet that stands for every peer, for what holds for all of them.
  static let holepunchProbe = PeerAddress(host: "192.0.2.1", port: 6881)

  /// How long a punched connection waits for its answer: every one of uTP's four `syn`s goes, at 0, 1, 3 and 7 seconds,
  /// because the first ones of both sides are often lost to the other's router, which hasn't seen its own go out yet.
  static let punchTimeout: Duration = .seconds(15)

  // MARK: Conditions

  /// What decides whether a punch to `address`, or without one holepunching at all, may go now.
  func holepunchConditions(for address: PeerAddress? = nil) -> HolepunchConditions {
    let target = address ?? Self.holepunchProbe
    let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .udp, target: .address(target), isPrivate: info?.isPrivate)
    let way = environment.network.factory.decide(request)
    let manager = environment.network.transports.manager
    return HolepunchConditions(
      isPrivate: isPrivate, usesUTP: manager != nil && environment.configuration().transports.mode.usesUTP, way: way,
      socketCarries: manager?.carries(way.route, to: target) ?? false, ownHosts: address == nil ? [] : ownHosts())
  }

  /// Whether this transfer says in its extension handshake that it speaks `ut_holepunch`, and answers its messages.
  var advertisesHolepunch: Bool { holepunchConditions().speaks }

  /// This device's addresses as far as it knows them: those of its interfaces, and where the router or peers say they see it.
  func ownHosts() -> Set<String> {
    let device = environment.network.factory.monitor.current
    var hosts = Set(device.addresses.map(\.host))
    hosts.formUnion(device.outgoing.values)
    for kind in [PeerAddress(host: "192.0.2.1", port: 1), PeerAddress(host: "2001:db8::1", port: 1)] {
      if let outside = outsideAddress(like: kind) { hosts.insert(outside.host) }
    }
    return hosts
  }

  /// Whether strangers reached this device lately, by TCP or uTP: a peer that can't be reached then usually connects here
  /// by itself.
  var seemsReachable: Bool {
    let signals = environment.network.factory.recorder.signals
    let since = Date().addingTimeInterval(-Reachability.recent)
    return [NetworkSignals.Contact.Way.tcp, .utp].contains { signals.latest($0).map { $0 >= since } ?? false }
  }

  func isConnected(to address: PeerAddress) -> Bool {
    peers.values.contains { $0.address == address || $0.connectableAddress == address }
  }

  func holepunchPeer(_ peer: PeerSession) -> HolepunchPeer {
    HolepunchPeer(
      key: peer.key, address: peer.address, connectable: peer.connectableAddress,
      speaksHolepunch: peer.extensions?.messageIDs[HolepunchMessage.name] != nil, isUTP: peer.transport.kind == .utp)
  }

  func sendHolepunch(_ message: HolepunchMessage, to peer: PeerSession) {
    guard let id = peer.extensions?.messageIDs[HolepunchMessage.name] else { return }
    peer.send(.extended(id: id, payload: message.encoded()))
  }

  // MARK: Messages

  /// A `ut_holepunch` message. Damaged ones are dropped, as BEP 10's other messages are.
  func receiveHolepunch(_ payload: Data, from peer: PeerSession) {
    // BEP 55: whoever didn't say it speaks it is ignored without a word, and so is everyone while this transfer doesn't.
    guard peer.extensions?.messageIDs[HolepunchMessage.name] != nil, advertisesHolepunch, let message = try? HolepunchMessage(payload: payload)
    else { return }
    switch message.kind {
    case .rendezvous: introduce(message, asker: peer)
    case .connect: receivedConnect(message.endpoint, from: peer)
    case .error: holepunch.refused(message.endpoint, by: peer.key, message.refusal, at: .now)
    }
  }

  /// Peer exchange from a peer: who it passed on, and with which flags.
  func learnRelays(from message: PEXMessage, relay peer: PeerSession) {
    guard !isPrivate else { return }
    holepunch.learn(
      added: message.added, dropped: message.dropped, flags: message.flags, from: peer.key,
      introduces: peer.extensions?.messageIDs[HolepunchMessage.name] != nil, at: .now)
  }

  // MARK: Introducing

  /// A rendezvous: a connect to both, an error to the asker, or nothing.
  func introduce(_ message: HolepunchMessage, asker: PeerSession) {
    // Each peer may ask a few times and then once in a while. Beyond that nothing is answered, so that no one can make this
    // device send connects to others as fast as it likes.
    guard holepunch.takeRendezvous(from: asker.key, at: .now) else { return }
    let decision = HolepunchRelay.decide(
      message, from: holepunchPeer(asker), peers: peers.values.map { holepunchPeer($0) }, ownHosts: ownHosts())
    switch decision {
    case .ignore:
      return
    case .refuse(let answer):
      sendHolepunch(answer, to: asker)
    case .introduce(let toAsker, let key, let toTarget):
      guard let target = peers[key], environment.network.holepunches.mayIntroduce() else { return }
      sendHolepunch(toAsker, to: asker)
      sendHolepunch(toTarget, to: target)
    }
  }

  // MARK: Being asked

  /// A connect: a uTP connection to `endpoint` starts at once, and meets the other side's on the way. It's the answer to a
  /// rendezvous from here, or an introduction by `relay` to a peer that asked for this device.
  func receivedConnect(_ endpoint: PeerAddress, from relay: PeerSession) {
    let now = ContinuousClock.now
    holepunch.expire(at: now)
    // Only the peer that was asked answers: another's connect counts against its own limit.
    let isAnswer = holepunch.asked[endpoint]?.relay == relay.key
    // BEP 55: one that's connected already ignores it, as does one that doesn't want to connect, and neither says a word.
    guard isRunning, checkProgress == nil, environment.isNetworkAvailable(), !connecting.contains(endpoint), !isConnected(to: endpoint),
      !banned.contains(endpoint.host), !environment.network.addressFilter.blocks(endpoint), peers.count < maxPeers,
      hasRoom(for: endpoint.host), connecting.count < Self.maxConnecting, holepunchConditions(for: endpoint).allows(endpoint, from: relay.address)
    else { return }
    if !isAnswer, !holepunch.takeConnect(from: relay.key, at: now) { return }
    let gate = environment.network.holepunches
    guard gate.begin(asked: isAnswer) else { return }
    guard environment.connections.reserve() else { return gate.release() }
    holepunch.asked[endpoint] = nil
    holepunch.punching.insert(endpoint)
    if candidates[endpoint] == nil, candidates.count < 2000 {
      candidates[endpoint] = Candidate(source: .pex)
      holepunch.added.insert(endpoint)
    }
    connecting.insert(endpoint)
    punch(endpoint)
  }

  /// A connection by uTP alone that waits longer for its answer. Encryption and the handshake are those of every
  /// connection from here.
  func punch(_ address: PeerAddress) {
    let hashes = infoHashes
    let peerID = ourPeerID
    let ours = Handshake.ours(infoHash: hashes.wire, peerID: peerID, supportsV2: hashes.v2 != nil)
    let encryption = environment.configuration().encryption
    let environment = self.environment
    let network = environment.network
    // Unknown for a link until its metadata is there.
    let isPrivate = info?.isPrivate
    Task.detached(priority: .utility) { [weak self] in
      do {
        let transport = try await Self.openOutgoing(
          address: address, handshake: ours, encryption: encryption, plan: ConnectionPlan(attempts: [ConnectionPlan.utpNow]),
          transports: network.transports, factory: network.factory, isPrivate: isPrivate, handshakes: network.handshakes,
          timeout: Self.punchTimeout)
        let theirs: Handshake
        do {
          let limit = transport.channel.closeAfter(.seconds(10))
          defer { limit.cancel() }
          theirs = try Handshake.decode(try await transport.read(exactly: Handshake.length))
          guard hashes.matches(wireHash: theirs.infoHash) else { throw ChannelError.protocolViolation("wrong torrent") }
          guard theirs.peerID != peerID else { throw ChannelError.protocolViolation("connected to self") }
        } catch {
          transport.close()
          throw error
        }
        network.holepunches.finished(connected: true)
        guard let self else {
          transport.close()
          environment.connections.release()
          return
        }
        await self.punched(address, transport: transport, handshake: theirs)
      } catch {
        Trace.log("punch to \(address) failed: \(error)")
        network.holepunches.finished(connected: false)
        environment.connections.release()
        await self?.punchFailed(address)
      }
    }
  }

  func punched(_ address: PeerAddress, transport: PeerTransport, handshake: Handshake) {
    holepunch.punching.remove(address)
    holepunch.added.remove(address)
    attach(transport: transport, handshake: handshake, address: address, incoming: false, source: .pex)
  }

  /// A punch that didn't connect: a candidate that only it brought goes again, and another one counts it as a failure.
  func punchFailed(_ address: PeerAddress) {
    holepunch.punching.remove(address)
    guard holepunch.added.remove(address) == nil else {
      connecting.remove(address)
      candidates[address] = nil
      return
    }
    connectionFailed(address)
  }

  // MARK: Asking

  /// A connection from here failed. One that got no answer at all, which is what a closed router does, may be met halfway
  /// with another peer's help.
  func connectionFailed(_ address: PeerAddress, after error: any Error) {
    connectionFailed(address)
    var isSilent = false
    if case ChannelError.timedOut? = error as? ChannelError { isSilent = true }
    // The race reports TCP's error when it tried TCP. Whether uTP got an answer is in the book.
    if !isSilent, (environment.network.transports.book.knowledge(of: address)?.utpUnanswered ?? 0) > 0 { isSilent = true }
    guard isSilent else { return }
    askForRendezvous(to: address)
  }

  /// Asks the peer that passed `target` on to introduce this device to it, if it can and the limits allow it.
  func askForRendezvous(to target: PeerAddress) {
    let now = ContinuousClock.now
    holepunch.expire(at: now)
    guard isRunning, let hint = holepunch.hints[target], hint.flags & PEXMessage.holepunch != 0,
      // A peer that others reached failed for another reason while strangers reach this device too: a punch wouldn't help.
      !seemsReachable || hint.flags & PEXMessage.reachable == 0,
      holepunch.mayAsk(about: target, at: now), !connecting.contains(target), !isConnected(to: target), peers.count < maxPeers
    else { return }
    let known = Dictionary(uniqueKeysWithValues: peers.values.map { ($0.key, holepunchPeer($0)) })
    guard let key = holepunch.relay(for: target, among: known), let relay = peers[key],
      holepunchConditions(for: target).allows(target, from: relay.address), let message = HolepunchMessage.rendezvous(target),
      environment.network.holepunches.mayAsk()
    else { return }
    holepunch.sent(target, to: key, at: now)
    sendHolepunch(message, to: relay)
  }
}
