import Foundation

/// What a transfer keeps for seeding: who gets uploads and their turns, super seeding, what peers pass on, BEP 40's
/// priorities, and what each peer was told about this device being upload only.
struct ControllerSeeding: Sendable {
  var choker = Choker()
  /// Regular upload slots now, worked out with every round from what the line carried (`Choker.slots`). Nil before the first.
  var slots: Int?
  /// The slots above the set number while it's Automatic, and what the transfer had sent by the last round
  /// (TorrentController+UploadSlots.swift).
  var slotTuner = UploadSlotTuner()
  var sentAtRound: Int64?
  /// While super seeding (BEP 16). Peers that connected before it began aren't in it: they know everything already.
  var superSeeder: SuperSeeder?
  var peers: [PeerKey: PeerSeeding] = [:]
  /// When another seed was last seen, in seconds of `seedingClock`, so that automatic super seeding stays off a while.
  var lastOtherSeed: Int?
  /// BEP 40's priorities with addresses, worked out once, and what peers said this device's address is (`yourip`).
  var ranks: [PeerAddress: UInt32] = [:]
  var outsideVotes: [String: [UInt8]] = [:]
  var outside: String?
  var lastReplacement = 0
  var lastRound: Int?
  let started = ContinuousClock.now
}

/// One peer, for seeding.
struct PeerSeeding: Sendable {
  /// Pieces it was sent blocks of, and when, until another peer announces them.
  var served: [Int: Int] = [:]
  /// How fast what it was sent shows up at others.
  var passOn = DecayingRate(halfLife: 120)
  /// What it had been sent at the last round, and whether it was unchoked all of that round.
  var uploadedAtRound: Int64 = 0
  var wasUnchoked = false
  /// What it was told about this device being upload only (BEP 21), if it speaks the extension protocol.
  var toldUploadOnly: Bool?
  /// When its pieces last grew.
  var grewAt = 0
}

/// A rate that remembers a while: what's added fades by half every `halfLife` seconds.
struct DecayingRate: Sendable {
  let halfLife: Double
  private var value = 0.0
  private var at = 0.0

  init(halfLife: Double) { self.halfLife = halfLife }

  mutating func add(_ amount: Double, at now: Double) {
    decay(to: now)
    value += amount
  }

  mutating func rate(at now: Double) -> Double {
    decay(to: now)
    return value * log(2) / halfLife
  }

  private mutating func decay(to now: Double) {
    guard now > at else { return }
    value *= pow(0.5, (now - at) / halfLife)
    at = now
  }
}

extension PeerSession {
  /// It said it's upload only (BEP 21) and lacks something: it skipped files and has all the others. Such peers aren't
  /// seeds, so they're counted apart, and they aren't disconnected the way seeds are.
  var isPartialSeed: Bool { extensions?.isUploadOnly == true && !isSeed }
}

/// Seeding: who gets uploads, super seeding (BEP 16), partial seeds (BEP 21) and the canonical peer priority (BEP 40).
///
/// - `rechoke` (TorrentController.swift) asks `chooseUploads` every ten seconds: the slots follow the line, Automatic ones
///   also above the set number (TorrentController+UploadSlots.swift), and the Choker decides with what was measured of each peer.
/// - Super seeding starts by itself while this is the only seed of a public torrent, and ends once another seed is
///   connected or counted. The person's own choice for the transfer is `ResumeState.superSeeding`.
/// - Whether this device is upload only is told again whenever that changes: with libtorrent's `upload_only` message to those
///   that know it, and with another extension handshake to the others (BEP 10 allows that).
/// - Candidates are tried in the order of their priority, and once a minute, while every place is taken, an idle peer
///   gives its place to a candidate with a higher priority.
extension TorrentController {
  /// Seconds since the transfer was made, for the parts that keep no clock of their own.
  var seedingClock: Int { Int((ContinuousClock.now - seeding.started).components.seconds) }

  /// The set number of regular upload slots, scaled by priority: the most while it's fixed, and where Automatic starts.
  var uploadSlotCeiling: Int { max(Int(Double(environment.configuration().uploadSlotsPerTorrent) * priority.connectionScale), 1) }
  var uploadSlots: Int { min(seeding.slots ?? uploadSlotCeiling, uploadSlotLimit) }

  var isSuperSeeding: Bool { seeding.superSeeder != nil }

  /// Whether a peer is told that this device wants nothing: while it's finished, but not while it shows that peer pieces
  /// one at a time, which would make it go away after the first one.
  func advertisesUploadOnly(to peer: PeerSession?) -> Bool {
    guard info != nil, isFinished else { return false }
    guard let peer else { return !isSuperSeeding }
    return seeding.superSeeder?.contains(peer.key) != true
  }

  /// For a new connection's extension handshake.
  var advertisesUploadOnly: Bool { advertisesUploadOnly(to: nil) }

  // MARK: Choosing who gets uploads

  /// The peers to unchoke now: the slots follow what the line carried in the last round, and the Choker decides.
  func chooseUploads() -> Set<PeerKey> {
    let now = seedingClock
    let elapsed = Double(max(now - (seeding.lastRound ?? now - 10), 1))
    seeding.lastRound = now
    let isSeeding = isFinished
    var rates: [(rate: Double, wantedMore: Bool)] = []
    for peer in peers.values {
      var state = seeding.peers[peer.key] ?? PeerSeeding(grewAt: now)
      if state.wasUnchoked, !peer.amChoking, peer.peerInterested {
        rates.append((Double(peer.uploaded - state.uploadedAtRound) / elapsed, !peer.uploadQueue.isEmpty || peer.isUploading))
      }
      state.uploadedAtRound = peer.uploaded
      seeding.peers[peer.key] = state
    }
    let slots = plannedUploadSlots(rates: rates, elapsed: elapsed, now: now)
    seeding.slots = slots
    // Of the pieces only this device or one peer has, how many each peer lacks: those it'll ask for first.
    var rare: [Int] = []
    if isSeeding, let availability = picker?.availability {
      for (piece, count) in availability.enumerated() where count <= 1 { rare.append(piece) }
      if rare.count > 2048 { rare = stride(from: 0, to: rare.count, by: rare.count / 2048 + 1).map { rare[$0] } }
    }
    let candidates = peers.values.map { peer -> Choker.Peer in
      var down = peer.downloadMeter, up = peer.uploadMeter
      var passOn = seeding.peers[peer.key]?.passOn
      let lacking = rare.isEmpty ? 0 : rare.count { peer.bitfield?[$0] != true }
      return Choker.Peer(
        key: peer.key, isInterested: peer.peerInterested, isUnchoked: !peer.amChoking, downloadRate: down.rate(), uploadRate: up.rate(),
        uploaded: peer.uploaded, passOnRate: passOn?.rate(at: Double(now)) ?? 0, rarity: rare.isEmpty ? 0 : Double(lacking) / Double(rare.count),
        rank: rank(of: peer), isNew: Date().timeIntervalSince(peer.connectedAt) < 60, isSnubbed: peer.snubbed)
    }
    let unchoke = seeding.choker.decide(candidates, slots: slots, isSeeding: isSeeding, pieceLength: info?.pieceLength ?? 1 << 14, now: Double(now))
    for peer in peers.values { seeding.peers[peer.key]?.wasUnchoked = unchoke.contains(peer.key) }
    return unchoke
  }

  /// A peer became interested: a free slot is used right away instead of at the next round.
  func becameInterested(_ peer: PeerSession) {
    // A transfer to the cloud only has what it can really send (TorrentController+CloudSeeding.swift).
    guard peer.amChoking, offeredPieces?.isEmpty == false else { return }
    guard peers.values.count(where: { !$0.amChoking }) < uploadSlots else { return }
    peer.amChoking = false
    peer.send(.unchoke)
    seeding.choker.started(peer.key, uploaded: peer.uploaded, now: Double(seedingClock))
  }

  /// A peer isn't interested anymore. While super seeding, one that lacks the piece it's shown doesn't want that piece.
  func lostInterest(_ peer: PeerSession) {
    guard let piece = seeding.superSeeder?.shown(to: peer.key), !Self.has(peer, piece) else { return }
    seeding.superSeeder?.declined(by: peer.key)
    showNextPiece(to: peer)
  }

  // MARK: Peers coming and going

  /// After the handshakes were sent: a peer that connects while super seeding is shown pieces one at a time.
  func greeted(_ peer: PeerSession) {
    let now = seedingClock
    var state = PeerSeeding(grewAt: now)
    if peer.handshake.supportsExtensionProtocol { state.toldUploadOnly = advertisesUploadOnly }
    seeding.peers[peer.key] = state
    if isSuperSeeding { seeding.superSeeder?.add(peer.key) }
  }

  func seedingPeerLost(_ peer: PeerSession) {
    if peer.isSeed { seeding.lastOtherSeed = seedingClock }
    seeding.peers[peer.key] = nil
    seeding.choker.remove(peer.key)
    seeding.superSeeder?.remove(peer.key)
  }

  /// A peer said what it has (a bitfield, have all or have none). Its allowed-fast pieces (BEP 6) go to it then, but not
  /// while it's shown pieces one at a time, and it's shown its first piece.
  func availabilityKnown(_ peer: PeerSession) {
    // Read first: the assignment changes `seeding`, which the clock reads.
    let now = seedingClock
    seeding.peers[peer.key]?.grewAt = now
    guard seeding.superSeeder?.contains(peer.key) == true else { return offerAllowedFast(to: peer) }
    // It had the piece it was shown before it was shown it.
    if let piece = seeding.superSeeder?.shown(to: peer.key), Self.has(peer, piece) { seeding.superSeeder?.declined(by: peer.key) }
    showNextPiece(to: peer)
  }

  /// Whether a peer said it has a piece.
  static func has(_ peer: PeerSession?, _ piece: Int) -> Bool {
    guard let bitfield = peer?.bitfield, piece >= 0, piece < bitfield.count else { return false }
    return bitfield[piece]
  }

  /// A peer announced a piece: it may have passed on what it was sent, someone may have passed on what they were shown,
  /// and the peer itself may have finished what it was shown.
  func seedingHave(_ piece: Int, from peer: PeerSession) {
    let now = seedingClock
    seeding.peers[peer.key]?.grewAt = now
    // Whoever was sent blocks of it, has it, and didn't give it to this peer through this device, passed it on. Only seeding
    // asks about that.
    if isFinished, let info, seeding.peers[peer.key]?.served[piece] == nil {
      let size = Double(info.pieceSize(piece))
      var passers: [PeerKey] = []
      for (key, state) in seeding.peers where key != peer.key && state.served[piece] != nil && Self.has(peers[key], piece) { passers.append(key) }
      for key in passers {
        seeding.peers[key]?.served[piece] = nil
        seeding.peers[key]?.passOn.add(size, at: Double(now))
      }
    }
    guard seeding.superSeeder != nil else { return }
    seeding.superSeeder?.noteHave(piece, from: peer.key)
    for other in peers.values where seeding.superSeeder?.shown(to: other.key) == piece { showNextPiece(to: other) }
  }

  /// Blocks of a piece went to a peer, for how fast it passes them on.
  func noteServed(_ piece: Int, to key: PeerKey) {
    guard seeding.peers[key] != nil else { return }
    let now = seedingClock
    seeding.peers[key]?.served[piece] = now
    guard let served = seeding.peers[key]?.served, served.count > Self.servedMemory else { return }
    for old in served.sorted(by: { $0.value < $1.value }).prefix(Self.servedMemory / 4).map(\.key) { seeding.peers[key]?.served[old] = nil }
  }

  /// How many pieces sent to a peer are remembered at most.
  static let servedMemory = 512

  /// While super seeding, a peer may only ask for what it was shown.
  func seedingAllows(_ piece: Int, for peer: PeerSession) -> Bool { seeding.superSeeder?.allows(piece, for: peer.key) ?? true }

  /// A peer's extension handshake arrived, again or for the first time: what it says this device's address is counts
  /// toward BEP 40's priorities.
  func extensionHandshakeArrived(_ peer: PeerSession) {
    guard let reported = peer.extensions?.yourIP, reported.count == 4 || reported.count == 16, !peer.address.isLocalNetwork else { return }
    if seeding.outsideVotes[peer.address.host] == nil, seeding.outsideVotes.count >= Self.votes, let other = seeding.outsideVotes.keys.first {
      seeding.outsideVotes[other] = nil
    }
    seeding.outsideVotes[peer.address.host] = Array(reported)
  }

  static let votes = 64

  /// libtorrent's `upload_only` message: the peer is upload only from now on, or not anymore.
  func receivedUploadOnly(_ payload: Data, from peer: PeerSession) {
    guard peer.extensions != nil, let flag = payload.first else { return }
    peer.extensions?.isUploadOnly = flag != 0
  }

  // MARK: Every second

  /// Super seeding starts and ends, pieces are shown, peers hear whether this device is upload only, and a better placed
  /// candidate may take an idle peer's place.
  func seedingTick() {
    let now = seedingClock
    if peers.values.contains(where: \.isSeed) { seeding.lastOtherSeed = now }
    let wants = wantsSuperSeeding
    if wants, !isSuperSeeding, let info {
      seeding.superSeeder = SuperSeeder(pieceCount: info.pieceCount)
      log(.info, String(localized: "Super seeding: each peer gets one piece at a time and passes it on"))
    } else if !wants, isSuperSeeding {
      endSuperSeeding()
    }
    if isSuperSeeding {
      for peer in peers.values where seeding.superSeeder?.contains(peer.key) == true {
        // A piece it lacks and doesn't ask for: it doesn't want that one.
        if let piece = seeding.superSeeder?.shown(to: peer.key), !Self.has(peer, piece), !peer.peerInterested,
          now - (seeding.superSeeder?.viewers[peer.key]?.shownAt ?? now) >= Self.declineAfter
        {
          seeding.superSeeder?.declined(by: peer.key)
        }
        // One that said nothing about what it has has nothing.
        if peer.bitfield != nil || now - (seeding.peers[peer.key]?.grewAt ?? now) >= 2 { showNextPiece(to: peer) }
      }
    }
    tellUploadOnly()
    if now % 300 == 0 { seeding.ranks.removeAll(keepingCapacity: true) }
    makeRoomForBetterPeers(now: now)
  }

  /// A piece shown that's neither asked for nor wanted is replaced after this many seconds.
  static let declineAfter = 20
  /// How long another seed keeps automatic super seeding off, in seconds.
  static let otherSeedsMemory = 1800

  // MARK: Super seeding

  /// Whether this transfer super seeds now: what the person chose, or the automatic rule, while it's a full seed here. By
  /// itself it only starts where there are at least two peers to pass pieces to each other, because with a single one it
  /// would only be slower; once on, it stays on while this is the only seed.
  var wantsSuperSeeding: Bool {
    guard isRunning, info != nil, resume.destination == nil, checkProgress == nil, picker?.have.isComplete == true, isFinished else { return false }
    if let choice = resume.superSeeding { return choice }
    guard superSeedsByItself else { return false }
    let downloaders = peers.values.count { !$0.isSeed && !$0.isPartialSeed }
    return isSuperSeeding || max(downloaders, swarm.leechers ?? 0, swarmEstimate?.peers ?? 0) >= 2
  }

  /// The automatic rule: a public torrent whose only seed is this device, as far as connections, trackers and the DHT
  /// tell. Their counts include this device.
  var superSeedsByItself: Bool {
    guard environment.configuration().seeding.superSeedsAutomatically, !isPrivate else { return false }
    if let last = seeding.lastOtherSeed, seedingClock - last < Self.otherSeedsMemory { return false }
    if (swarm.seeders ?? resume.swarmSeeds ?? 0) > 1 { return false }
    return (swarmEstimate?.seeds ?? 0) <= 1
  }

  /// The person switched super seeding on or off for this transfer. What it would do by itself anyway isn't kept as a
  /// choice, so that it goes on following the rule.
  func setSuperSeeding(_ isOn: Bool) {
    resume.superSeeding = isOn == superSeedsByItself ? nil : isOn
    resumeDirty = true
    saveResume()
    if isRunning { seedingTick() }
    environment.stateChanged()
  }

  /// Shows a peer its next piece, if it may have one now.
  func showNextPiece(to peer: PeerSession) {
    guard let picker, seeding.superSeeder?.contains(peer.key) == true else { return }
    let now = seedingClock, key = peer.key
    let others = peers.values.filter { $0.key != key && !$0.isSeed && !$0.isPartialSeed }.map(\.bitfield)
    let lacks = { (piece: Int) in others.contains { $0.map { $0.count <= piece || !$0[piece] } ?? true } }
    let isStarved = peer.bitfield?.isComplete != true && now - (seeding.peers[key]?.grewAt ?? now) >= Self.starvedAfter
    guard
      let piece = seeding.superSeeder?.next(
        for: key, has: peer.bitfield, availability: picker.availability, isLackedElsewhere: lacks, isStarved: isStarved, now: now),
      offers(piece)
    else { return }
    peer.send(.have(piece))
  }

  /// A peer whose pieces haven't grown for this many seconds may be shown a piece that others have too.
  static let starvedAfter = 60

  /// Ends super seeding: those that were shown pieces one at a time hear about all the others now.
  func endSuperSeeding() {
    guard let seeder = seeding.superSeeder else { return }
    seeding.superSeeder = nil
    for peer in peers.values where seeder.contains(peer.key) {
      for piece in seeder.untold(to: peer.key, has: peer.bitfield) where offers(piece) { peer.send(.have(piece)) }
    }
    log(.info, String(localized: "Super seeding ended"))
  }

  /// Tells peers whether this device is upload only, where that changed since they were told.
  func tellUploadOnly() {
    for peer in peers.values {
      guard let told = seeding.peers[peer.key]?.toldUploadOnly else { continue }
      let now = advertisesUploadOnly(to: peer)
      guard now != told else { continue }
      seeding.peers[peer.key]?.toldUploadOnly = now
      if let id = peer.extensions?.messageIDs["upload_only"] {
        peer.send(.extended(id: id, payload: Data([now ? 1 : 0])))
      } else {
        let config = environment.configuration()
        let handshake = ExtensionHandshake.ours(
          metadataSize: info?.rawInfo.count, listenPort: advertisedPort(over: peer.address.family), pexEnabled: config.pexEnabled && !isPrivate,
          uploadOnly: now, client: advertisedClient, holepunch: advertisesHolepunch)
        peer.send(.extended(id: 0, payload: handshake.encoded()))
      }
    }
  }

  // MARK: BEP 40

  /// The canonical priority with a peer: with the address it says it sees this device at, if it said one.
  func rank(of peer: PeerSession) -> UInt32 {
    if let cached = seeding.ranks[peer.address] { return cached }
    var ours: PeerAddress?
    // The port is the one peers of this kind reach: an address it says of the other kind is replaced below.
    if let seen = peer.extensions?.yourIP { ours = Self.address(Array(seen), port: environment.announcedPort(.tcp, peer.address.family)) }
    if ours?.isIPv6 != peer.address.isIPv6 { ours = outsideAddress(like: peer.address) }
    return remember(ours.flatMap { PeerRank.priority($0, peer.address) } ?? PeerRank.fallback(peer.address), for: peer.address)
  }

  func rank(of address: PeerAddress) -> UInt32 {
    if let cached = seeding.ranks[address] { return cached }
    return remember(outsideAddress(like: address).flatMap { PeerRank.priority($0, address) } ?? PeerRank.fallback(address), for: address)
  }

  private func remember(_ rank: UInt32, for address: PeerAddress) -> UInt32 {
    if seeding.ranks.count >= 4096 { seeding.ranks.removeAll(keepingCapacity: true) }
    seeding.ranks[address] = rank
    return rank
  }

  /// This device's address as peers of that kind see it: the router's outside address for IPv4, or else what at least two
  /// peers said.
  func outsideAddress(like peer: PeerAddress) -> PeerAddress? {
    let port = environment.announcedPort(.tcp, peer.family)
    if !peer.isIPv6, let outside = environment.network.portMapper.status.outsideAddress, !outside.isEmpty {
      let address = PeerAddress(host: outside, port: port)
      if !address.isIPv6, !address.isLocalNetwork, address.compact != nil {
        if seeding.outside != outside {
          seeding.outside = outside
          seeding.ranks.removeAll(keepingCapacity: true)
        }
        return address
      }
    }
    let size = peer.isIPv6 ? 16 : 4
    var counts: [[UInt8]: Int] = [:]
    for bytes in seeding.outsideVotes.values where bytes.count == size { counts[bytes, default: 0] += 1 }
    guard let best = counts.max(by: { $0.value < $1.value }), best.value >= 2 else { return nil }
    return Self.address(best.key, port: port)
  }

  static func address(_ bytes: [UInt8], port: UInt16) -> PeerAddress? {
    let compact = Data(bytes + [UInt8(port >> 8), UInt8(port & 0xFF)])
    switch bytes.count {
    case 4: return PeerAddress.parseCompact(compact).first
    case 16: return PeerAddress.parseCompact6(compact).first
    default: return nil
    }
  }

  /// Candidates with fewer failures first, and of those the one with the higher priority.
  func comesFirst(_ a: (key: PeerAddress, value: Candidate), _ b: (key: PeerAddress, value: Candidate)) -> Bool {
    if a.value.failures != b.value.failures { return a.value.failures < b.value.failures }
    return rank(of: a.key) > rank(of: b.key)
  }

  /// While every place is taken, a candidate with a higher priority than an idle peer takes that peer's place, one a minute.
  /// Idle means nothing went either way for a minute: such as a partial seed when this one is finished too.
  func makeRoomForBetterPeers(now: Int) {
    guard now - seeding.lastReplacement >= 60, peers.count >= maxPeers, checkProgress == nil else { return }
    seeding.lastReplacement = now
    let instant = ContinuousClock.now
    let connected = Set(peers.values.map(\.address))
    let ready = candidates.filter { $0.value.failures == 0 && $0.value.retryAfter <= instant && !connecting.contains($0.key) && !connected.contains($0.key) }
    guard let best = ready.keys.max(by: { rank(of: $0) < rank(of: $1) }) else { return }
    let idle = peers.values.filter { peer in
      peer.amChoking && peer.outstanding.isEmpty && peer.uploadQueue.isEmpty && !peer.isUploading && !peer.peerInterested
        && instant - peer.lastPiece > .seconds(60) && Date().timeIntervalSince(peer.connectedAt) > 120
    }
    guard let victim = idle.min(by: { rank(of: $0) < rank(of: $1) }), rank(of: best) > rank(of: victim) else { return }
    disconnect(victim.key, reason: "gave its place to a better placed peer")
  }

  // MARK: Snapshots

  /// Super seeding and partial seeds, for the lists.
  func fillSeeding(_ snapshot: inout TorrentSnapshot) {
    snapshot.isSuperSeeding = isSuperSeeding
    snapshot.superSeeds = resume.superSeeding ?? superSeedsByItself
    snapshot.connectedPartialSeeds = peers.values.count(where: \.isPartialSeed)
  }
}
