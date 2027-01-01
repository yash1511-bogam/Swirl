import Foundation

/// Hashes of v2 files beyond the piece layers that magnet links leave out (BEP 52): what peers ask for, from any layer of a
/// file's tree, and the hashes of single blocks that pieces too large for memory need on their way to the cloud.
extension TorrentController {
  // MARK: Answering

  /// Answers a peer that asks for hashes. Those below the pieces' layer are made from what's on disk, which takes a read,
  /// so the peer waits for them.
  func answerHashRequest(_ request: HashRequest, from peer: PeerSession) {
    peer.hashesAsked += 1
    guard let info, peer.hashesAsked <= 40 else { return peer.send(.hashReject(request)) }
    switch layerAnswers.answer(request, info: info, known: pieceLayers, has: { self.canRead($0) }) {
    case .hashes(let hashes): peer.send(.hashes(request, hashes: hashes))
    case .refused: peer.send(.hashReject(request))
    case .read(let pieces):
      guard layerAnswers.wait(request, from: peer.key, for: pieces, sizes: { info.pieceSize($0) }) else { return peer.send(.hashReject(request)) }
      readBlockHashes()
    }
  }

  /// Whether a piece is on disk here and checked, so that the hashes of its blocks can be read for peers.
  func canRead(_ piece: Int) -> Bool {
    guard stream == nil, storage is DiskStorage, hasPlace, checkProgress == nil, !isLooking, let picker, piece >= 0, piece < picker.pieceCount else { return false }
    return picker.have[piece]
  }

  /// Reads the next piece that peers wait for, off the actor.
  func readBlockHashes() {
    guard let info, let disk = storage as? DiskStorage, let piece = layerAnswers.nextRead() else { return }
    Task { [weak self] in
      let hashes = await disk.blockHashes(ofPiece: piece, info: info)
      await self?.blockHashesRead(piece, hashes)
    }
  }

  /// A piece was read for peers. Those who waited for it are answered, and the next one is read.
  func blockHashesRead(_ piece: Int, _ hashes: [Data]?) {
    guard let info else { return }
    if let hashes { _ = layerAnswers.keep(hashes, ofPiece: piece, info: info, known: pieceLayers) }
    for (request, key) in layerAnswers.read(piece) {
      guard let peer = peers[key] else { continue }
      switch layerAnswers.answer(request, info: info, known: pieceLayers, has: { self.canRead($0) }) {
      case .hashes(let data): peer.send(.hashes(request, hashes: data))
      case .refused: peer.send(.hashReject(request))
      case .read(let missing):
        // A piece that couldn't be read isn't read again for the same request.
        if missing.allSatisfy({ layerAnswers.queued.contains($0) }) { layerAnswers.keepWaiting(request, from: key) } else { peer.send(.hashReject(request)) }
      }
    }
    readBlockHashes()
  }

  // MARK: Asking

  /// The largest piece that's kept whole in memory on its way to the cloud. Larger ones are passed on block by block.
  var largestPieceInMemory: Int { environment.memory.largestPieceInMemory }

  /// Starts proving the blocks of the pieces that pass block by block among those that the destination needs next, if
  /// the torrent has v2 hashes for them. Called with every window that the destination gives, which has only those.
  func proveBlocks(in window: [Int]) {
    guard stream != nil, let info, info.version != .v1 else { return }
    let large = Array(window.lazy.filter { $0 >= 0 && $0 < info.pieceCount }.prefix(BlockProofs.tracked))
    guard !large.isEmpty else { return }
    var new: [BlockCheck] = []
    for piece in large where !blockProofs.tracks(piece) {
      guard let hash = layerAnswers.pieceHash(piece, info: info, known: pieceLayers), let check = BlockCheck(info: info, piece: piece, pieceHash: hash) else { continue }
      new.append(check)
    }
    blockProofs.track(new, order: large)
    requestBlockHashes()
  }

  /// Asks peers for the hashes of blocks that are still missing. Called every second, and when there's something new.
  func requestBlockHashes() {
    guard !blockProofs.isEmpty else { return }
    // Someone who didn't have them may have them later.
    if tickCount % 60 == 0 { blockProofs.forgetRefusals() }
    for peer in peers.values where peer.handshake.supportsV2 {
      guard let has = peer.bitfield else { continue }
      for request in blockProofs.requests(for: peer.key, has: has) { peer.send(.hashRequest(request)) }
    }
  }

  /// Asks a peer for the hashes of the blocks it was just asked for, which it has to answer (BEP 52).
  func askForBlockHashes(after requests: [BlockRequest], from peer: PeerSession) {
    guard peer.handshake.supportsV2, !requests.isEmpty, !blockProofs.isEmpty else { return }
    for request in blockProofs.requests(after: requests, for: peer.key) { peer.send(.hashRequest(request)) }
  }

  /// Takes hashes of blocks that a peer sent. False if they aren't hashes of blocks, but of the piece layers.
  func receiveBlockHashes(_ request: HashRequest, _ data: Data, peer: PeerSession) -> Bool {
    guard blockProofs.expects(request) else { return false }
    switch blockProofs.receive(request, data, from: peer.key) {
    case .ignored: break
    case .wrong: blame(peer)
    case .proven: requestBlockHashes()
    }
    return true
  }

  /// A peer said it doesn't have the hashes of some blocks.
  func blockHashesRefused(_ request: HashRequest, by peer: PeerSession) {
    if request.baseLayer == 0 { blockProofs.refused(request, by: peer.key) }
  }

  /// Someone left: nothing is asked of them anymore, and nothing waits to be answered for them.
  func hashPeerLost(_ key: PeerKey) {
    blockProofs.lost(key)
    layerAnswers.lost(key)
  }

  /// A block that its proof says is wrong (`WrongBlock`). It's asked for again, and its sender is blamed like a piece that
  /// only it sent: the proof says who that was.
  func rejectBlock(_ request: BlockRequest, from peer: PeerSession) {
    wastedBytes += Int64(request.length)
    hashFailures += 1
    picker?.cancel(request, peer: peer.key)
    peer.hashFailures += 1
    guard peer.hashFailures >= 2 else { return }
    banned.insert(peer.address.host)
    banLastingly(peer, for: .corruptData)
    log(.warning, String(localized: "Banned \(peer.address.host) for sending corrupt data"))
    disconnect(peer.key, reason: "banned")
  }

  /// Hybrid pieces too large for memory pass block by block where a peer who speaks v2 can prove their blocks, and
  /// through the spill with their SHA-1 where nobody can: before a piece is started, by who has it, and later if its
  /// proofs don't come. Called every second.
  func proveOrSpill(_ stream: StreamingStorage) async {
    guard let info, info.version == .hybrid else { return }
    let known = peers.values.compactMap { peer in peer.bitfield.map { (speaksV2: peer.handshake.supportsV2, has: $0) } }
    if known.isEmpty {
      blockProofs.setProvers(nil)
    } else {
      var provers = Bitfield(count: info.pieceCount)
      for peer in known where peer.speaksV2 && peer.has.count == info.pieceCount {
        for piece in peer.has.setIndices { provers[piece] = true }
      }
      blockProofs.setProvers(provers)
    }
    var isChanged = false
    for piece in await stream.stalledBlocks() where !canProveBlocks(of: piece) {
      guard await stream.fallBackToSpill(piece) else { continue }
      // All of it is asked for again, for its SHA-1.
      _ = picker?.forget(piece)
      for peer in peers.values {
        for request in peer.outstanding.keys.filter({ $0.piece == piece }) {
          peer.outstanding[request] = nil
          peer.send(.cancel(request))
        }
      }
      isChanged = true
    }
    if isChanged { await updateWindow() }
  }

  /// Whether a piece's blocks can still be proven one by one: a peer has the piece, speaks v2 and didn't say no to it.
  /// If none does, the piece has to be checked as a whole.
  func canProveBlocks(of piece: Int) -> Bool {
    blockProofs.canProve(piece, peers: peers.values.compactMap { peer in peer.handshake.supportsV2 ? peer.bitfield.map { (key: peer.key, has: $0) } : nil })
  }
}
