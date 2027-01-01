import Foundation

/// Which blocks are asked of which peer, and how many at once: as many as cover the time the peer takes at the speed it
/// sends now (`RequestPacing`), never more than it said it takes (BEP 10's `reqq`), only of the pieces it allows while it
/// chokes us (BEP 6), its suggestions first, and at the end a second peer only for the blocks that are late.
extension TorrentController {
  /// How many late blocks one peer is asked for at once.
  static let lateBlocksAtOnce = 8
  /// How much sooner a second peer has to be expected to send a block before it's asked for it too, in seconds.
  static let lateMargin = 0.25

  func requestBlocks(from peer: PeerSession) {
    guard isRunning, var picker, peer.amInterested, let bits = peer.bitfield, checkProgress == nil, hasPlace, !isLooking else { return }
    var has = bits
    if peer.peerChoking {
      // While it chokes us, only what it allows then (BEP 6).
      guard peer.supportsFast, !peer.wire.allowedForUs.isEmpty else { return }
      has = Bitfield(count: bits.count)
      for piece in peer.wire.allowedForUs where piece < bits.count && bits[piece] { has[piece] = true }
      guard !has.isEmpty else { return }
    }
    let deficit = peer.requestQueueDepth() - peer.outstanding.count
    guard deficit > 0 else { return }
    let limiter = LimiterChain(limiters: [torrentDownload, shareDownload, environment.globalDownload])
    let available = limiter.available
    let allowed = available == Int.max ? deficit : min(deficit, available / PiecePicker.blockSize)
    guard allowed > 0 else { return }
    peer.wire.suggested.removeAll { $0 >= picker.pieceCount || picker.have[$0] }
    var requests = picker.nextRequests(for: peer.key, peerHas: has, limit: allowed, suggested: peer.wire.suggested, endGame: false)
    if requests.isEmpty, !peer.peerChoking, picker.isInEndGame {
      requests = lateBlocks(for: peer, has: has, picker: &picker, limit: min(allowed, Self.lateBlocksAtOnce))
    }
    self.picker = picker
    guard !requests.isEmpty else { return }
    let now = ContinuousClock.now
    var total = 0
    for request in requests {
      peer.outstanding[request] = now
      peer.wire.recent.insert(request.piece)
      peer.send(.request(request))
      total += request.length
    }
    limiter.consume(total)
    askForBlockHashes(after: requests, from: peer)
  }

  /// The last blocks, when every block was asked for already: this peer is asked too for those that it would likely send
  /// sooner than the peers that have them now, the latest first. Whichever arrives first counts, and the other request is
  /// cancelled then (`receiveBlock`), so that little is sent twice.
  func lateBlocks(for peer: PeerSession, has: Bitfield, picker: inout PiecePicker, limit: Int) -> [BlockRequest] {
    guard limit > 0 else { return [] }
    let now = ContinuousClock.now
    var meter = peer.downloadMeter
    let mine = RequestPacing.expectedAnswer(rate: meter.rate(), delay: peer.wire.delay, queued: peer.outstanding.count)
    var late: [(request: BlockRequest, remaining: Double)] = []
    for (request, owners) in picker.outstandingBlocks(peerHas: has, excluding: peer.key, limit: 1024) {
      var soonest = Double.infinity
      for key in owners {
        guard let owner = peers[key], let sent = owner.outstanding[request], !owner.snubbed else { continue }
        let waited = Self.seconds(now - sent), usual = owner.wire.delay.average ?? 5
        // Within what it usually takes, it's expected in the rest of that time. Beyond, it may never come.
        if waited <= 1.5 * usual + 0.5 { soonest = min(soonest, max(usual - waited, 0)) }
      }
      if mine + Self.lateMargin < soonest { late.append((request, soonest)) }
    }
    var result: [BlockRequest] = []
    for candidate in late.sorted(by: { $0.remaining > $1.remaining }) where result.count < limit {
      if picker.duplicate(candidate.request, for: peer.key) { result.append(candidate.request) }
    }
    return result
  }

  /// A block arrived that was asked for at `sent`: how soon the peer answers.
  func answered(_ peer: PeerSession, sent: ContinuousClock.Instant) {
    peer.wire.delay.record(Self.seconds(.now - sent))
  }

  /// A block that wasn't asked for, or not anymore. A late answer to a request that was cancelled or timed out is only
  /// wasted. Anything else a peer with the Fast extension mustn't send at all (BEP 6), and one without gets a few.
  func unaskedBlock(_ request: BlockRequest, bytes: Int, from peer: PeerSession) {
    wastedBytes += Int64(bytes)
    guard !peer.wire.recent.contains(request.piece) else { return }
    peer.wire.unasked += 1
    if peer.supportsFast || peer.wire.unasked > PeerWire.maximumUnasked { disconnect(peer.key, reason: "block that nobody asked for") }
  }

  static func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
  }
}
