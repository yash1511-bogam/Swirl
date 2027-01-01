import Foundation

/// What one peer did lately, for the rules for clients that only take.
struct PeerConduct: Sendable {
  /// How long this transfer wanted something the peer has, while it was connected.
  var wanted: Duration = .zero
  var lastLook: ContinuousClock.Instant
  /// Requests for pieces it had said it has.
  var lies = 0
}

/// Lasting bans from a transfer: bad data bans an address for every transfer and beyond the next start, and, as an
/// option, clients that only take are banned by what they do, not by the name they give, which anyone can fake.
extension TorrentController {
  /// Looked at every this many ticks.
  static let conductInterval = 30
  /// A peer that took this much from a transfer that wanted something of it for `patience`, and gave nothing back, only takes.
  static let takenWithoutGiving: Int64 = 32 << 20
  /// Less for clients whose peer IDs say they're made to take, such as Xunlei's: they're still only banned for what they do.
  static let takenByKnownTakers: Int64 = 8 << 20
  static let patience: Duration = .seconds(600)
  /// Requests for pieces it said it has, which no honest client makes.
  static let liesAllowed = 2

  /// The beginnings of peer IDs of clients that are known to download without uploading (Xunlei, Xfplay, QQDownload).
  static let knownTakers: [Data] = ["-XL", "-SD", "-XF", "-QD"].map { Data($0.utf8) }

  /// The transfer's own ban, which only it knows, also becomes a lasting one for every transfer: see AddressFilter.swift.
  func banLastingly(_ peer: PeerSession, for reason: AddressBan.Reason) {
    environment.network.addressFilter.banAutomatically(peer.address.host, for: reason, context: resume.name)
  }

  /// A peer asked for a block of a piece it said it has: it lies about what it has, or keeps throwing away what it gets.
  func noteRequest(_ request: BlockRequest, from peer: PeerSession) {
    // It comes before the request is checked, so its piece may be any number at all.
    let says = peer.bitfield.map { request.piece >= 0 && request.piece < $0.count && $0[request.piece] } ?? (peer.pendingHaveAll == true)
    guard says else { return }
    conduct[peer.key, default: PeerConduct(lastLook: .now)].lies += 1
  }

  /// Every `conductInterval` ticks, with the rule on: bans peers that only take, or that lie about what they have.
  func judgeConduct() {
    guard environment.configuration().blocklists.bansTakers, isRunning, let info else {
      conduct.removeAll()
      return
    }
    let now = ContinuousClock.now
    conduct = conduct.filter { peers[$0.key] != nil }
    let size = info.totalSize
    var found: [(PeerKey, AddressBan.Reason)] = []
    for (key, peer) in peers {
      var record = conduct[key] ?? PeerConduct(lastLook: now)
      // Only while there was something to want of it, and nothing of this transfer was finished.
      if peer.amInterested, !isFinished { record.wanted += now - record.lastLook }
      record.lastLook = now
      conduct[key] = record
      let isKnownTaker = Self.knownTakers.contains { peer.peerID.starts(with: $0) }
      let limit = isKnownTaker ? Self.takenByKnownTakers : Self.takenWithoutGiving
      if record.lies > Self.liesAllowed {
        found.append((key, .fakeProgress))
      } else if peer.uploaded > size + size / 10 + (16 << 20), (peer.bitfield?.fraction ?? 0) < 1, peer.pendingHaveAll != true {
        // It took more than the whole transfer and still says it isn't done.
        found.append((key, .fakeProgress))
      } else if !isFinished, record.wanted >= Self.patience, peer.downloaded == 0, peer.uploaded >= limit {
        found.append((key, .tookWithoutGiving))
      }
    }
    for (key, reason) in found {
      guard let peer = peers[key] else { continue }
      banned.insert(peer.address.host)
      banLastingly(peer, for: reason)
      let why = AddressBan(address: peer.address.host, reason: reason, ends: nil).reasonText
      log(.warning, String(localized: "Banned \(peer.address.host): \(why)"))
      disconnect(key, reason: "banned")
    }
  }
}
