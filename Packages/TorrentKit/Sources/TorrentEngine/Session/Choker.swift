import Foundation

/// Who gets uploads. The controller asks it every ten seconds with what it measured of each peer, and it answers
/// which peers are unchoked: the regular slots, and one optimistic slot that goes around.
///
/// - **While downloading**, tit-for-tat: those that give us the most, the snubbed ones last.
/// - **While seeding**, round-robin with a time slice: a peer keeps its slot for `turnLength` or until it got `quota`
///   bytes, and then those that waited longest go first. Waiting counts for more for a peer that passes on quickly what it
///   got (other peers announce those pieces soon after), and for one that lacks pieces that few others have, so that rare
///   pieces spread first. Nobody waits forever, because everyone's waiting grows.
/// - **The optimistic slot** goes to the interested peer whose last one was longest ago, a newly connected one first, so
///   that new peers soon have something to trade.
/// - **How many slots**: as many as each still get a useful share of the line (`slots(rates:ceiling:)`), never more than
///   the setting says, or while it's Automatic, than the slots above it that made uploads faster (UploadSlots.swift).
///
/// It keeps no clock: the controller says the time in seconds, and the tests use their own.
struct Choker: Sendable {
  /// What the controller measured of one peer.
  struct Peer: Sendable, Equatable {
    var key: PeerKey
    var isInterested: Bool
    var isUnchoked: Bool
    /// Bytes a second it sends us, and we send it.
    var downloadRate: Double
    var uploadRate: Double
    /// Everything we ever sent it, for its share of a turn.
    var uploaded: Int64
    /// Bytes a second of what we sent it that other peers announced soon after: how fast it passes data on.
    var passOnRate: Double = 0
    /// How many of the rarest pieces it lacks, from 0 (it lacks none) to 1 (it lacks them all).
    var rarity: Double = 0
    /// BEP 40's canonical priority between it and us (`PeerRank`), for ties.
    var rank: UInt32 = 0
    /// It connected in the last minute.
    var isNew = false
    var isSnubbed = false
  }

  /// A peer's turns, while seeding.
  struct Turn: Sendable, Equatable {
    /// When its slot began, and what it had been sent by then, while it has one.
    var since: Double?
    var uploadedBefore: Int64 = 0
    /// Since when it waits for a slot.
    var waitingSince: Double
    /// When it last had the optimistic slot.
    var lastOptimistic = -Double.infinity
  }

  /// How long a seed's turn lasts, and how much it may get in it.
  static let turnLength = 60.0
  static func quota(pieceLength: Int) -> Int64 { max(Int64(pieceLength) * 4, 4 << 20) }
  /// How long the optimistic slot stays with one peer.
  static let optimisticLength = 30.0

  private(set) var turns: [PeerKey: Turn] = [:]
  private(set) var optimistic: PeerKey?
  private var optimisticSince = -Double.infinity

  init() {}

  /// The peers to unchoke now, with `slots` regular ones and one optimistic one.
  mutating func decide(_ peers: [Peer], slots: Int, isSeeding: Bool, pieceLength: Int, now: Double) -> Set<PeerKey> {
    let present = Set(peers.map(\.key))
    turns = turns.filter { present.contains($0.key) }
    for peer in peers where turns[peer.key] == nil { turns[peer.key] = Turn(waitingSince: now) }
    let interested = peers.filter(\.isInterested)
    let slots = max(slots, 1)
    let chosen: [PeerKey]
    if isSeeding {
      chosen = roundRobin(interested, slots: slots, quota: Self.quota(pieceLength: pieceLength), now: now)
    } else {
      chosen = interested.sorted { a, b in
        if a.isSnubbed != b.isSnubbed { return !a.isSnubbed }
        if a.downloadRate != b.downloadRate { return a.downloadRate > b.downloadRate }
        if a.uploadRate != b.uploadRate { return a.uploadRate > b.uploadRate }
        return a.rank > b.rank
      }.prefix(slots).map(\.key)
    }
    var unchoked = Set(chosen)
    // The optimistic slot moves on after a while, or when its peer is gone, lost interest or got a regular slot.
    let keepsOptimistic = optimistic.map { key in
      now - optimisticSince < Self.optimisticLength && interested.contains { $0.key == key } && !unchoked.contains(key)
    } ?? false
    if !keepsOptimistic {
      optimistic = interested.filter { !unchoked.contains($0.key) }.min { a, b in
        let lastA = turns[a.key]?.lastOptimistic ?? -.infinity, lastB = turns[b.key]?.lastOptimistic ?? -.infinity
        if lastA != lastB { return lastA < lastB }
        if a.isNew != b.isNew { return a.isNew }
        return a.rank > b.rank
      }?.key
      optimisticSince = now
      if let optimistic { turns[optimistic]?.lastOptimistic = now }
    }
    if let optimistic { unchoked.insert(optimistic) }
    for peer in peers {
      let isOn = unchoked.contains(peer.key)
      guard var turn = turns[peer.key] else { continue }
      if isOn, turn.since == nil {
        turn.since = now
        turn.uploadedBefore = peer.uploaded
      } else if !isOn, turn.since != nil {
        turn.since = nil
        turn.waitingSince = now
      } else if !isOn, !peer.isInterested {
        // Waiting only counts while it wants something.
        turn.waitingSince = now
      }
      turns[peer.key] = turn
    }
    return unchoked
  }

  /// A peer got a free slot between two rounds: its turn starts now.
  mutating func started(_ key: PeerKey, uploaded: Int64, now: Double) {
    var turn = turns[key] ?? Turn(waitingSince: now)
    if turn.since == nil {
      turn.since = now
      turn.uploadedBefore = uploaded
    }
    turns[key] = turn
  }

  mutating func remove(_ key: PeerKey) {
    turns[key] = nil
    if optimistic == key { optimistic = nil }
  }

  /// While seeding: those whose turn isn't over keep their slots, and the free ones go to those that waited the longest,
  /// longer for those that pass data on and those that lack rare pieces.
  private func roundRobin(_ interested: [Peer], slots: Int, quota: Int64, now: Double) -> [PeerKey] {
    var keeping: [(key: PeerKey, since: Double)] = []
    var waiting: [Peer] = []
    for peer in interested {
      if peer.isUnchoked, let since = turns[peer.key]?.since, now - since < Self.turnLength,
        peer.uploaded - (turns[peer.key]?.uploadedBefore ?? peer.uploaded) < quota, peer.key != optimistic
      {
        keeping.append((peer.key, since))
      } else {
        waiting.append(peer)
      }
    }
    // With fewer slots than before, the turns that began first end first.
    keeping.sort { $0.since > $1.since }
    var chosen = keeping.prefix(slots).map(\.key)
    let passing = waiting.map(\.passOnRate).filter { $0 > 0 }
    let usual = passing.isEmpty ? 1 : max(passing.reduce(0, +) / Double(passing.count), 1)
    func score(_ peer: Peer) -> Double {
      // One whose turn just ended waits from now on.
      let since = peer.isUnchoked ? now : turns[peer.key]?.waitingSince ?? now
      let waited = max(now - since, 0) + 1
      return waited * (1 + min(peer.passOnRate / usual, 2) + min(max(peer.rarity, 0), 1))
    }
    let ranked = waiting.sorted { a, b in
      let scoreA = score(a), scoreB = score(b)
      if scoreA != scoreB { return scoreA > scoreB }
      return a.rank > b.rank
    }
    for peer in ranked where chosen.count < slots { chosen.append(peer.key) }
    return chosen
  }

  /// How many regular slots a transfer uses: as many as each get a useful share of the line, like libtorrent's rate-based
  /// choker. Going down the upload rates of last round, fastest first, the first peer needs 1 KiB/s, the next 2 KiB/s and so
  /// on; the peers that reach their mark count, and one more for growing. So a slow line serves a few peers properly
  /// instead of many slowly, and a fast one as many as the setting allows.
  /// - Parameters:
  ///   - rates: Of each peer that was unchoked all of the last round, bytes a second, and whether it wanted more than it
  ///     got. One that asked for little says nothing about the line.
  ///   - ceiling: The most: the setting, or while it's Automatic what `UploadSlotTuner` allows.
  static func slots(rates: [(rate: Double, wantedMore: Bool)], ceiling: Int) -> Int {
    let ceiling = max(ceiling, 1)
    // Before anything was measured, the line gets the benefit of the doubt.
    guard !rates.isEmpty else { return ceiling }
    var count = 0
    var mark = step
    for entry in rates.sorted(by: { $0.rate > $1.rate }) {
      if entry.rate >= mark {
        count += 1
        mark += step
      } else if entry.wantedMore {
        break
      }
    }
    return min(max(count + 1, 1), ceiling)
  }

  /// What each further slot needs, in bytes a second.
  static let step = 1024.0
}

/// BEP 40: the canonical priority of a connection between two peers, which both ends work out the same. When there are
/// more peers than room for them, each keeps those it shares the highest priority with, so the swarm stays one well
/// connected whole instead of falling into groups of neighbours.
///
/// CRC32-C of both addresses, lowest first, after masking what's beyond the first byte in which they differ (IPv4: /16
/// and /24; IPv6: /32 and /48, of the first 64 bits); of both ports instead when the addresses are the same. The same as
/// libtorrent, the most common client, which sorts the addresses before masking them.
enum PeerRank {
  static func priority(_ one: PeerAddress, _ other: PeerAddress) -> UInt32? {
    guard let a = bytes(one), let b = bytes(other) else { return nil }
    return priority(a, port: one.port, b, port: other.port)
  }

  /// Nil when the two aren't of the same kind.
  static func priority(_ one: [UInt8], port onePort: UInt16, _ other: [UInt8], port otherPort: UInt16) -> UInt32? {
    guard one.count == other.count, one.count == 4 || one.count == 16 else { return nil }
    if one == other {
      let (low, high) = onePort <= otherPort ? (onePort, otherPort) : (otherPort, onePort)
      return NodeIdentity.crc32c([UInt8(low >> 8), UInt8(low & 0xFF), UInt8(high >> 8), UInt8(high & 0xFF)])
    }
    var (a, b) = one.lexicographicallyPrecedes(other) ? (one, other) : (other, one)
    let mask: [UInt8]
    if a.count == 4 {
      mask = !a[0..<2].elementsEqual(b[0..<2]) ? [0xFF, 0xFF, 0x55, 0x55] : !a[0..<3].elementsEqual(b[0..<3]) ? [0xFF, 0xFF, 0xFF, 0x55] : [0xFF, 0xFF, 0xFF, 0xFF]
    } else {
      mask =
        !a[0..<4].elementsEqual(b[0..<4])
        ? [0xFF, 0xFF, 0xFF, 0xFF, 0x55, 0x55, 0x55, 0x55]
        : !a[0..<6].elementsEqual(b[0..<6]) ? [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x55, 0x55, 0x55] : Array(repeating: 0xFF, count: 8)
    }
    for index in mask.indices {
      a[index] &= mask[index]
      b[index] &= mask[index]
    }
    return NodeIdentity.crc32c(a + b)
  }

  /// The address's own bytes: four for IPv4, sixteen for IPv6.
  static func bytes(_ address: PeerAddress) -> [UInt8]? {
    guard let compact = address.compact else { return nil }
    switch compact.count {
    case 6: return Array(compact.prefix(4))
    case 18: return Array(compact.prefix(16))
    default: return nil
    }
  }

  /// The priority with a peer when this device's own outside address isn't known yet: all zeros of the same kind stand in
  /// for it, which still spreads choices over the peers' networks.
  static func fallback(_ peer: PeerAddress) -> UInt32 {
    guard let theirs = bytes(peer) else { return 0 }
    return priority(Array(repeating: 0, count: theirs.count), port: 0, theirs, port: peer.port) ?? 0
  }
}
