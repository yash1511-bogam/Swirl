import Foundation

/// What a transfer keeps for the smaller parts of the protocol: see TorrentController+Fast.swift, +Requests.swift,
/// +BadData.swift, +SharedFiles.swift and +Selection.swift.
struct ProtocolParts {
  /// Pieces that peers aren't offered anymore (BEP 54), such as ones that a transfer to the cloud let go of.
  var withdrawn: Set<Int> = []
  /// Who wrote each block of the pieces on their way, for finding who sent wrong data.
  var writers: [Int: [BlockWriter]] = [:]
  var badData = BadDataLedger()
  /// Files that were looked for in other transfers (BEP 38).
  var shared = SharedFileState()
  /// The files that a link copied now names (BEP 53), or nil when it names all of them.
  var linkSelection: Set<Int>?
}

/// The Fast extension (BEP 6) and lt_donthave (BEP 54): pieces a peer may have while it's choked, suggestions, the rules
/// for the messages that only the Fast extension has, and pieces that are no longer offered.
extension TorrentController {
  // MARK: Rules

  /// Have all, have none, suggest, reject and allowed fast from a peer that didn't agree to the Fast extension. BEP 6 says
  /// the connection has to end then. False if it ended.
  func allowsFastMessage(from peer: PeerSession) -> Bool {
    guard peer.supportsFast else {
      disconnect(peer.key, reason: "fast extension message without the fast extension")
      return false
    }
    return true
  }

  /// A peer with few pieces, which can't give much back yet.
  func isStarting(_ peer: PeerSession) -> Bool { !peer.isSeed && (peer.bitfield?.setCount ?? 0) < AllowedFast.count }

  // MARK: Allowed fast

  /// Tells a starting peer which pieces it may have while it's choked: those of its canonical set that are here. Called
  /// once it said what it has, and again for each piece of the set that arrives.
  func offerAllowedFast(to peer: PeerSession) {
    guard peers[peer.key] === peer, peer.supportsFast, let info, let offered = offeredPieces, isStarting(peer) else { return }
    if peer.wire.fastSet == nil {
      guard let compact = peer.address.compact else { return }
      peer.wire.fastSet = AllowedFast.pieces(pieceCount: info.pieceCount, infoHash: infoHashes.wire, address: [UInt8](compact.dropLast(2)))
    }
    for piece in peer.wire.fastSet ?? [] where piece < offered.count && offered[piece] && !peer.wire.offeredFast.contains(piece) {
      peer.wire.offeredFast.insert(piece)
      peer.send(.allowedFast(piece))
    }
  }

  /// The most a choked peer gets of its allowed-fast pieces: the whole set, but no more than this.
  static let fastBudget = 32 << 20

  /// Whether a choked peer may have this block: it's of a piece it was offered (BEP 6), it's still starting, and it
  /// hasn't had the whole set yet. BEP 6 lets a peer refuse such requests once the other has more than a few pieces.
  func mayHaveWhileChoked(_ request: BlockRequest, _ peer: PeerSession) -> Bool {
    guard peer.supportsFast, peer.wire.offeredFast.contains(request.piece), isStarting(peer), let info else { return false }
    return peer.wire.fastBytes + request.length <= min(AllowedFast.count * info.pieceLength, Self.fastBudget)
  }

  /// A peer that's choked now: what it asked for of its allowed-fast pieces stays, the rest is refused (BEP 6).
  func refuseRequestsOnChoke(_ peer: PeerSession) {
    let keeps = isStarting(peer)
    var kept: [BlockRequest] = []
    for request in peer.uploadQueue {
      if keeps, peer.wire.offeredFast.contains(request.piece) {
        kept.append(request)
      } else if peer.supportsFast {
        peer.send(.reject(request))
      }
    }
    peer.uploadQueue = kept
  }

  func receiveAllowedFast(_ piece: Int, peer: PeerSession) {
    guard allowsFastMessage(from: peer) else { return }
    // It doesn't mean that the peer has the piece, only that it gives it if it has it.
    guard piece >= 0, info.map({ piece < $0.pieceCount }) ?? true, peer.wire.allowedForUs.count < PeerWire.maximumAllowed else { return }
    guard peer.wire.allowedForUs.insert(piece).inserted, peer.peerChoking else { return }
    fillRequests(peer)
  }

  // MARK: Suggestions

  func receiveSuggest(_ piece: Int, peer: PeerSession) {
    guard allowsFastMessage(from: peer) else { return }
    guard piece >= 0, info.map({ piece < $0.pieceCount }) ?? true else { return }
    peer.wire.suggested.removeAll { $0 == piece }
    peer.wire.suggested.insert(piece, at: 0)
    if peer.wire.suggested.count > PeerWire.maximumSuggested { peer.wire.suggested.removeLast() }
    fillRequests(peer)
  }

  /// Suggests pieces that the cache for uploads has to peers that get something from this transfer, so that they ask for
  /// those next and the disk isn't read again for them (BEP 6). Called with every rechoke.
  func suggestCachedPieces() {
    let takers = peers.values.filter { $0.supportsFast && !$0.amChoking && $0.peerInterested && $0.bitfield != nil }
    guard !takers.isEmpty, let offered = offeredPieces else { return }
    let cached = environment.reading.cache.cachedPieces(of: id, limit: 16).filter { $0 >= 0 && $0 < offered.count && offered[$0] }
    guard !cached.isEmpty else { return }
    for peer in takers {
      guard let has = peer.bitfield, has.count == offered.count else { continue }
      if peer.wire.suggestedToThem.count >= PeerWire.maximumSuggestedToThem { peer.wire.suggestedToThem = [] }
      for piece in cached.lazy.filter({ !has[$0] && !peer.wire.suggestedToThem.contains($0) }).prefix(2) {
        peer.wire.suggestedToThem.insert(piece)
        peer.send(.suggest(piece))
      }
    }
  }

  // MARK: Rejects

  func receiveReject(_ request: BlockRequest, peer: PeerSession) {
    guard allowsFastMessage(from: peer) else { return }
    if peer.outstanding.removeValue(forKey: request) != nil {
      picker?.cancel(request, peer: peer.key)
      // It doesn't give this piece while it chokes us after all.
      if peer.peerChoking { peer.wire.allowedForUs.remove(request.piece) }
    } else if !peer.wire.recent.contains(request.piece) {
      // BEP 6 says that the connection should end after a reject for something that was never asked for.
      disconnect(peer.key, reason: "reject for a request that was never sent")
    }
  }

  // MARK: Pieces that are offered (BEP 54)

  /// The pieces peers are offered: those that are here and checked, without those that were withdrawn. For a transfer to
  /// the cloud those it can really send now (TorrentController+CloudSeeding.swift), and nil before that's known.
  var offeredPieces: Bitfield? {
    guard var have = resume.destination == nil ? picker?.have : cloudSeed.offerable else { return nil }
    for piece in parts.withdrawn where piece < have.count { have[piece] = false }
    return have
  }

  /// Whether a peer may be sent this piece now.
  func offers(_ piece: Int) -> Bool {
    guard let picker, piece >= 0, piece < picker.pieceCount else { return false }
    guard let have = resume.destination == nil ? picker.have : cloudSeed.offerable, piece < have.count else { return false }
    return have[piece] && !parts.withdrawn.contains(piece)
  }

  /// A piece passed its check: it's offered again if it had been withdrawn, it's offered to starting peers whose allowed-fast
  /// set has it, and failed copies of it say now who sent wrong data (TorrentController+BadData.swift).
  func pieceVerified(_ piece: Int) async {
    parts.withdrawn.remove(piece)
    for peer in peers.values where peer.wire.fastSet?.contains(piece) == true { offerAllowedFast(to: peer) }
    await comparePassedPiece(piece)
  }

  /// Stops offering pieces to peers, and tells those that heard of them (BEP 54), such as when a transfer that seeds from
  /// the cloud lets go of some. What peers asked for of them is refused.
  func withdraw(_ pieces: [Int]) {
    guard let offered = offeredPieces else { return }
    let gone = Set(pieces.filter { $0 >= 0 && $0 < offered.count && offered[$0] })
    guard !gone.isEmpty else { return }
    parts.withdrawn.formUnion(gone)
    let ordered = gone.sorted()
    for peer in peers.values {
      if peer.wire.heardPieces, let id = peer.extensions?.messageIDs[DontHaveMessage.name] {
        for piece in ordered { peer.send(.extended(id: id, payload: DontHaveMessage.encode(piece: piece))) }
      }
      peer.wire.offeredFast.subtract(gone)
      // What it asked for of them doesn't come: refused with the Fast extension, and silently without it, as BEP 54 says.
      let refused = peer.uploadQueue.filter { gone.contains($0.piece) }
      guard !refused.isEmpty else { continue }
      peer.uploadQueue.removeAll { gone.contains($0.piece) }
      if peer.supportsFast { refused.forEach { peer.send(.reject($0)) } }
    }
  }

  /// Offers withdrawn pieces again, once they're here again.
  func offerAgain(_ pieces: [Int]) {
    var back: [Int] = []
    for piece in Set(pieces) where parts.withdrawn.contains(piece) {
      parts.withdrawn.remove(piece)
      if offers(piece) { back.append(piece) }
    }
    guard !back.isEmpty else { return }
    back.sort()
    for peer in peers.values {
      for piece in back { peer.send(.have(piece)) }
      peer.wire.heardPieces = true
    }
  }

  func receiveDontHave(_ payload: Data, peer: PeerSession) {
    guard let piece = DontHaveMessage.decode(payload) else { return disconnect(peer.key, reason: "bad dont have") }
    peer.wire.suggested.removeAll { $0 == piece }
    guard let info else {
      peer.pendingHaves.removeAll { $0 == piece }
      return
    }
    guard piece < info.pieceCount else { return disconnect(peer.key, reason: "bad dont have") }
    guard peer.bitfield?[piece] == true else { return }
    peer.bitfield?[piece] = false
    picker?.peerLost(piece: piece)
    if !peer.supportsFast {
      // It won't say no to what it was asked for of the piece, just as after a choke (BEP 54).
      for request in peer.outstanding.keys.filter({ $0.piece == piece }) {
        peer.outstanding[request] = nil
        picker?.cancel(request, peer: peer.key)
      }
    }
    updateInterest(peer)
  }
}
