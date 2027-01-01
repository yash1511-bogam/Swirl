import Foundation

/// Which of two connections to the same peer stays, when it's connected both ways.
///
/// When two peers connect to each other at once, often over TCP one way and uTP the other, each side ends up with two
/// connections. If each closed the newer one, both would be gone. So both decide alike, from what both know: the
/// connection opened by the side with the smaller peer ID stays. Two that went the same way keep the older one, unless
/// that one has been silent for so long that it's probably dead.
enum TwinRule {
  enum Keep: Equatable {
    case existing
    case new
  }

  /// A connection that hasn't received anything for this long gives way to a new one in the same direction.
  static let silence: Duration = .seconds(60)

  static func keep(existingIsIncoming: Bool, newIsIncoming: Bool, ours: Data, theirs: Data, existingSilentFor: Duration = .zero) -> Keep {
    guard existingIsIncoming != newIsIncoming else { return existingSilentFor > silence ? .new : .existing }
    // Connected to itself, or a peer that claims this side's ID: nothing new.
    guard ours != theirs else { return .existing }
    let oursOpens = ours.lexicographicallyPrecedes(theirs)
    // The new one was opened by this side if it's outgoing.
    let newOpenedByUs = !newIsIncoming
    return newOpenedByUs == oursOpens ? .new : .existing
  }
}

/// TCP and uTP side by side, for one transfer: one connection for a peer that's connected both ways, peer exchange's
/// flags, and what each kind uploads.
extension TorrentController {
  enum Twin: Equatable {
    case none
    /// The new connection goes.
    case keepExisting
    /// The one there is goes, and the new one takes its place.
    case replace(PeerKey)
  }

  /// Whether a new connection is a second one to a peer that's connected already: the same peer ID, or the same address
  /// where both are addresses the peer can be reached at. TCP's incoming connections come from a port of the system's
  /// choice, but uTP's come from the peer's own port.
  func twin(of handshake: Handshake, address: PeerAddress, incoming: Bool, kind: PeerChannelKind) -> Twin {
    let isReachable = !incoming || kind == .utp
    let existing = peers.values.first { peer in
      peer.peerID == handshake.peerID || (isReachable && peer.address == address && (!peer.isIncoming || peer.transport.kind == .utp))
    }
    guard let existing else { return .none }
    let keep = TwinRule.keep(
      existingIsIncoming: existing.isIncoming, newIsIncoming: incoming, ours: ourPeerID, theirs: handshake.peerID,
      existingSilentFor: ContinuousClock.now - existing.lastReceived)
    return keep == .new ? .replace(existing.key) : .keepExisting
  }

  /// "Only TCP" was chosen: uTP connections end, and their peers are tried again by TCP soon.
  func dropUTPPeers() {
    for (key, peer) in peers where peer.transport.kind == .utp {
      let address = peer.connectableAddress
      disconnect(key, reason: "only TCP")
      if let address { candidates[address]?.retryAfter = .now }
    }
    connectPeers()
  }

  /// What this transfer uploads over each kind of connection now, for the rule that keeps TCP from pushing uTP aside.
  func transportLoad() -> MixedModeRule.Load {
    var load = MixedModeRule.Load()
    for peer in peers.values where !peer.amChoking && peer.peerInterested {
      var meter = peer.uploadMeter
      let rate = meter.rate()
      guard rate > 0 || peer.isUploading else { continue }
      if peer.transport.kind == .utp {
        load.utpRate += rate
        load.utpPeers += 1
      } else {
        load.tcpRate += rate
        load.tcpPeers += 1
      }
    }
    return load
  }

  /// The limits a peer's uploads take besides the transfer's and the global ones: TCP's share while uTP gives way.
  func transportLimiters(for peer: PeerSession) -> [RateLimiter] {
    peer.transport.kind == .utp ? [] : [environment.network.transports.tcpUpload]
  }

  // MARK: Peer exchange

  /// BEP 11's flags for the peers that are passed on, by their addresses.
  func pexFlags(for addresses: [PeerAddress]) -> [PeerAddress: UInt8] {
    let wanted = Set(addresses)
    let book = environment.network.transports.book
    var flags: [PeerAddress: UInt8] = [:]
    for peer in peers.values {
      guard let address = peer.connectableAddress, wanted.contains(address) else { continue }
      var value: UInt8 = 0
      if peer.extensions?.prefersEncryption == true { value |= PEXMessage.prefersEncryption }
      if peer.isSeed || peer.extensions?.isUploadOnly == true { value |= PEXMessage.seed }
      if peer.transport.kind == .utp || book.knowledge(of: address)?.saysUTP == true { value |= PEXMessage.utp }
      if peer.extensions?.messageIDs["ut_holepunch"] != nil { value |= PEXMessage.holepunch }
      // Only a connection from here shows that others can reach it.
      if !peer.isIncoming { value |= PEXMessage.reachable }
      if value != 0 { flags[address] = value }
    }
    return flags
  }

  /// What peer exchange says about the peers it hands over: which of them speak uTP, so that uTP is tried first with them.
  func learnTransports(from message: PEXMessage) {
    let book = environment.network.transports.book
    for (address, flags) in message.flags where flags & PEXMessage.utp != 0 && address.isValidPeer { book.saysUTP(address) }
  }
}
