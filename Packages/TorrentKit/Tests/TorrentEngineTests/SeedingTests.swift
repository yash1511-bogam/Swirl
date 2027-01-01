import Foundation
import Network
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Seeding: super seeding in a swarm of twenty and with a peer that the test plays, who gets uploads and how many at
/// once, BEP 40's priorities, the upload speed that Swirl finds by itself, and partial seeds (BEP 21). The swarm and the
/// line run in rounds with fixed numbers, so nothing here depends on the clock or on how fast the computer is.
@Suite("Seeding", .serialized, .timeLimit(.minutes(3)))
struct SeedingTests {
  private let workspace = LoopbackTransferTests.Workspace()

  // MARK: Super seeding

  /// The first seed of a swarm of twenty sends less than 1.2 times the data before everyone has it with super seeding, and
  /// far more without it.
  @Test func superSeedingSpreadsTheFirstCopyWithLittleUpload() {
    let pieces = 64
    let with = Self.simulate(pieces: pieces, peers: 20, superSeeding: true)
    let without = Self.simulate(pieces: pieces, peers: 20, superSeeding: false)
    #expect(with.isComplete && without.isComplete)
    let ratioWith = Double(with.seedSent) / Double(pieces), ratioWithout = Double(without.seedSent) / Double(pieces)
    #expect(with.seedSent >= pieces)
    #expect(ratioWith < 1.2, "With super seeding, the seed sent \(ratioWith) times the data")
    #expect(ratioWith < ratioWithout, "\(ratioWith) times the data with super seeding, \(ratioWithout) without")
  }

  @Test func superSeederShowsOnePieceAtATimeUntilItSpread() {
    var seeder = SuperSeeder(pieceCount: 8)
    seeder.add(1)
    seeder.add(2)
    var counts = [UInt16](repeating: 0, count: 8)
    var one = Bitfield(count: 8), two = Bitfield(count: 8)
    let everyoneLacks: (Int) -> Bool = { _ in true }
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 0) == 0)
    // Nothing more while it's on its way; the other peer is shown another piece, and may only ask for that one.
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 1) == nil)
    #expect(seeder.next(for: 2, has: two, availability: counts, isLackedElsewhere: everyoneLacks, now: 1) == 1)
    #expect(seeder.allows(0, for: 1) && !seeder.allows(1, for: 1) && seeder.allows(1, for: 2) && !seeder.allows(5, for: 2))
    #expect(seeder.allows(5, for: 3), "A peer from before super seeding knows everything")
    // It has its piece, but nobody else has: it waits.
    one[0] = true
    counts[0] = 1
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 2) == nil)
    // Another peer announced it: the next piece, one that nobody was shown yet.
    two[0] = true
    counts[0] = 2
    seeder.noteHave(0, from: 2)
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 3) == 2)
    // A peer that doesn't want its piece is shown another, and never that one again.
    seeder.declined(by: 2)
    #expect(seeder.next(for: 2, has: two, availability: counts, isLackedElsewhere: everyoneLacks, now: 4) == 3)
    #expect(seeder.untold(to: 2, has: two) == [2, 4, 5, 6, 7])
    // One that can't pass its piece on gets the next one after a while all the same.
    one[2] = true
    counts[2] = 1
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 10) == nil)
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: everyoneLacks, now: 10 + SuperSeeder.stalledAfter) == 4)
    // Nobody else needs it: no waiting at all.
    one[4] = true
    counts[4] = 1
    #expect(seeder.next(for: 1, has: one, availability: counts, isLackedElsewhere: { _ in false }, now: 71) == 5)
    // A piece that two peers have isn't shown again, unless a peer gets nothing from anyone.
    seeder.remove(2)
    counts[2] = 2
    counts[4] = 2
    var three = Bitfield(count: 8)
    for piece in [1, 3, 5, 6, 7] { three[piece] = true }
    seeder.add(3)
    #expect(seeder.next(for: 3, has: three, availability: counts, isLackedElsewhere: everyoneLacks, now: 72) == nil)
    #expect(seeder.next(for: 3, has: three, availability: counts, isLackedElsewhere: everyoneLacks, isStarved: true, now: 73) == 0)
  }

  /// Super seeding switched on for a transfer: a new peer hears of one piece at a time, may only ask for that one, hears of
  /// the next once it has it (nobody else needs it here), gets no allowed-fast pieces, and hears of all the others once it's
  /// switched off again, with libtorrent's upload_only message.
  @Test func superSeedingShowsAPlayedPeerOnePieceAtATime() async throws {
    defer { workspace.cleanup() }
    let pieceLength = 16 * 1024
    let (torrent, metainfo) = try content(pieces: 12, pieceLength: pieceLength)
    let seed = workspace.session("seed", directory: workspace.root.appending(path: "content"), encryption: .disabled)
    defer { Task { await seed.shutdown() } }
    await seed.start()
    var configuration = await seed.configuration
    configuration.seeding.superSeedsAutomatically = false
    await seed.updateConfiguration(configuration)
    let id = try await seed.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seed, id: id)
    await seed.setSuperSeeding([id], true)
    #expect(await Self.eventually { await seed.details(for: id)?.snapshot.isSuperSeeding == true })
    let count = metainfo.info.pieceCount
    let peer = try await Self.connect(to: seed, infoHash: metainfo.info.infoHashes.wire)
    try await peer.send(.extended(id: 0, payload: Data("d1:md11:upload_onlyi3eee".utf8)))
    try await peer.send(.haveNone)
    #expect(await peer.waitFor { Self.haves(in: $0).count == 1 })
    let first = try #require(Self.haves(in: peer.received).first)
    #expect(peer.received.contains(.haveNone) && !peer.received.contains(.haveAll))
    #expect(PeerWirePartsTests.allowed(in: peer.received).isEmpty)
    #expect(PeerWirePartsTests.extensionHandshake(in: peer.received)?.isUploadOnly == false)
    try await peer.send(.interested)
    #expect(await peer.waitFor { $0.contains(.unchoke) })
    let refused = BlockRequest(piece: (first + 1) % count, offset: 0, length: pieceLength)
    let given = BlockRequest(piece: first, offset: 0, length: metainfo.info.pieceSize(first))
    try await peer.send(.request(refused))
    try await peer.send(.request(given))
    #expect(await peer.waitFor { $0.contains(.reject(refused)) && Self.pieces(in: $0).contains(first) })
    try await peer.send(.have(first))
    #expect(await peer.waitFor { Self.haves(in: $0).count == 2 })
    await seed.setSuperSeeding([id], false)
    #expect(await peer.waitFor { Set(Self.haves(in: $0)) == Set(0..<count) })
    // With the ID the peer gave libtorrent's message in its handshake.
    #expect(await peer.waitFor { $0.contains(.extended(id: 3, payload: Data([1]))) })
    #expect(await seed.details(for: id)?.snapshot.isSuperSeeding == false)
    peer.channel.close()
    await seed.shutdown()
  }

  // MARK: Partial seeds

  /// A peer that skipped files and has all the others says so (BEP 21): it's counted as a partial seed, not as a seed, and
  /// stays, while a seed that comes goes again, because two seeds have nothing for each other.
  @Test func partialSeedsAreCountedApartAndStay() async throws {
    defer { workspace.cleanup() }
    let (torrent, metainfo) = try content(pieces: 24, pieceLength: 16 * 1024)
    let seed = workspace.session("seed", directory: workspace.root.appending(path: "content"), encryption: .disabled)
    defer { Task { await seed.shutdown() } }
    await seed.start()
    let id = try await seed.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seed, id: id)
    let hash = metainfo.info.infoHashes.wire, count = metainfo.info.pieceCount
    let partial = try await Self.connect(to: seed, infoHash: hash)
    try await partial.send(.extended(id: 0, payload: Self.uploadOnly))
    var half = Bitfield(count: count)
    for piece in 0..<(count / 2) { half[piece] = true }
    try await partial.send(.bitfield(half.bytes))
    // This seed says that it's upload only too, and that it takes libtorrent's message for that.
    #expect(await partial.waitFor { PeerWirePartsTests.extensionHandshake(in: $0) != nil })
    let theirs = PeerWirePartsTests.extensionHandshake(in: partial.received)
    #expect(theirs?.isUploadOnly == true && theirs?.messageIDs["upload_only"] == ExtensionHandshake.ourUploadOnlyID)
    let full = try await Self.connect(to: seed, infoHash: hash)
    try await full.send(.extended(id: 0, payload: Self.uploadOnly))
    try await full.send(.bitfield(Bitfield(count: count, allSet: true).bytes))
    #expect(await Self.eventually { full.isClosed })
    let isCounted = await Self.eventually {
      guard let details = await seed.details(for: id) else { return false }
      return details.snapshot.connectedPartialSeeds == 1 && details.peers.contains { $0.isPartialSeed && !$0.isSeed }
    }
    #expect(isCounted)
    let snapshot = try #require(await seed.details(for: id)?.snapshot)
    #expect(snapshot.connectedSeeds == 0 && snapshot.connectedPeers == 1)
    // A partial seed doesn't start super seeding: it has nothing to pass on.
    #expect(!snapshot.isSuperSeeding)
    #expect(!partial.isClosed)
    partial.channel.close()
    await seed.shutdown()
  }

  @Test func extensionHandshakeSaysUploadOnly() throws {
    let ours = try ExtensionHandshake(payload: ExtensionHandshake.ours(metadataSize: 100, listenPort: 6881, pexEnabled: true, uploadOnly: true).encoded())
    #expect(ours.isUploadOnly && ours.messageIDs["upload_only"] == ExtensionHandshake.ourUploadOnlyID)
    #expect(try ExtensionHandshake(payload: Self.uploadOnly).isUploadOnly)
    #expect(try !ExtensionHandshake(payload: Data("d1:md11:upload_onlyi3eee".utf8)).isUploadOnly)
    // Anything but 1 is no.
    #expect(try !ExtensionHandshake(payload: Data("d1:mde11:upload_onlyi7ee".utf8)).isUploadOnly)
    #expect(try !ExtensionHandshake(payload: Data("d1:mde11:upload_only3:yese".utf8)).isUploadOnly)
  }

  // MARK: Who gets uploads

  @Test func slotsFollowTheLine() {
    // Before anything was measured, the setting.
    #expect(Choker.slots(rates: [], ceiling: 6) == 6)
    // A fast line: everyone reaches its mark, and the setting is the most.
    #expect(Choker.slots(rates: Array(repeating: (rate: 200.0 * 1024, wantedMore: true), count: 6), ceiling: 6) == 6)
    // 6 KiB/s for six is 1 KiB/s each: only the first reaches its mark, so two slots, which get 3 KiB/s each.
    #expect(Choker.slots(rates: Array(repeating: (rate: 1024.0, wantedMore: true), count: 6), ceiling: 6) == 2)
    // 20 KiB/s for four is 5 KiB/s each, past the marks of 1 to 4 KiB/s: all four count, and one more to grow.
    #expect(Choker.slots(rates: Array(repeating: (rate: 5.0 * 1024, wantedMore: true), count: 4), ceiling: 10) == 5)
    // A peer that asked for little says nothing about the line.
    #expect(Choker.slots(rates: [(rate: 8192, wantedMore: true), (rate: 100, wantedMore: false), (rate: 8192, wantedMore: true)], ceiling: 8) == 3)
    // Never fewer than one, never more than the setting.
    #expect(Choker.slots(rates: [(rate: 0, wantedMore: true)], ceiling: 6) == 1)
    #expect(Choker.slots(rates: Array(repeating: (rate: 1e9, wantedMore: true), count: 50), ceiling: 4) == 4)
  }

  @Test func seedsTakeTurns() {
    var choker = Choker()
    var peers = (1...6).map {
      Choker.Peer(key: PeerKey($0), isInterested: true, isUnchoked: false, downloadRate: 0, uploadRate: 0, uploaded: 0, rank: UInt32($0))
    }
    var hadTurn = Set<PeerKey>()
    for round in 0..<12 {
      let unchoked = choker.decide(peers, slots: 2, isSeeding: true, pieceLength: 1 << 18, now: Double(round * 10))
      // Two regular slots and the optimistic one.
      #expect(unchoked.count == 3)
      hadTurn.formUnion(unchoked)
      for index in peers.indices {
        peers[index].isUnchoked = unchoked.contains(peers[index].key)
        if peers[index].isUnchoked { peers[index].uploaded += 1 << 20 }
      }
    }
    #expect(hadTurn.count == 6, "Everyone had a turn within two minutes")
    // Of those that waited as long, one that passes on what it gets goes first.
    var fresh = Choker()
    let waiting = [
      Choker.Peer(key: 1, isInterested: true, isUnchoked: false, downloadRate: 0, uploadRate: 0, uploaded: 0, rank: 9),
      Choker.Peer(key: 2, isInterested: true, isUnchoked: false, downloadRate: 0, uploadRate: 0, uploaded: 0, passOnRate: 50_000, rank: 1),
      Choker.Peer(key: 3, isInterested: true, isUnchoked: false, downloadRate: 0, uploadRate: 0, uploaded: 0, rank: 5),
    ]
    #expect(fresh.decide(waiting, slots: 1, isSeeding: true, pieceLength: 1 << 18, now: 0) == [2, 1])
    // While downloading, those that give the most, the snubbed ones last; the optimistic slot goes to the one with the higher rank.
    var leeching = Choker()
    let givers = [
      Choker.Peer(key: 1, isInterested: true, isUnchoked: false, downloadRate: 10, uploadRate: 0, uploaded: 0, rank: 1),
      Choker.Peer(key: 2, isInterested: true, isUnchoked: false, downloadRate: 500, uploadRate: 0, uploaded: 0, rank: 2),
      Choker.Peer(key: 3, isInterested: true, isUnchoked: false, downloadRate: 900, uploadRate: 0, uploaded: 0, rank: 3, isSnubbed: true),
    ]
    #expect(leeching.decide(givers, slots: 1, isSeeding: false, pieceLength: 1 << 14, now: 0) == [2, 3])
    // Peers that don't want anything get nothing.
    var idle = Choker()
    let bored = [Choker.Peer(key: 1, isInterested: false, isUnchoked: true, downloadRate: 0, uploadRate: 0, uploaded: 0)]
    #expect(idle.decide(bored, slots: 4, isSeeding: true, pieceLength: 1 << 14, now: 0).isEmpty)
  }

  // MARK: BEP 40

  @Test func canonicalPeerPriority() {
    func address(_ host: String, _ port: UInt16 = 6881) -> PeerAddress { PeerAddress(host: host, port: port) }
    // BEP 40's own examples, which both ends work out the same.
    #expect(PeerRank.priority(address("123.213.32.10"), address("98.76.54.32")) == 0xEC2D_7224)
    #expect(PeerRank.priority(address("98.76.54.32"), address("123.213.32.10")) == 0xEC2D_7224)
    #expect(PeerRank.priority(address("123.213.32.10"), address("123.213.32.234")) == 0x9956_8189)
    // What's hashed, as libtorrent's tests have it: both ports, lowest first, for the same address; both addresses, lowest
    // first, in the same /24; masked with FF.FF.FF.55 in the same /16; with FF.FF.55.55 otherwise.
    #expect(PeerRank.priority(address("230.12.123.3", 0x4D2), address("230.12.123.3", 0x12C)) == NodeIdentity.crc32c([0x01, 0x2C, 0x04, 0xD2]))
    #expect(PeerRank.priority(address("230.12.123.1"), address("230.12.123.3")) == NodeIdentity.crc32c([0xE6, 0x0C, 0x7B, 0x01, 0xE6, 0x0C, 0x7B, 0x03]))
    #expect(PeerRank.priority(address("230.12.23.1"), address("230.12.123.3")) == NodeIdentity.crc32c([0xE6, 0x0C, 0x17, 0x01, 0xE6, 0x0C, 0x7B, 0x01]))
    #expect(PeerRank.priority(address("230.120.23.1"), address("230.12.123.3")) == NodeIdentity.crc32c([0xE6, 0x0C, 0x51, 0x01, 0xE6, 0x78, 0x15, 0x01]))
    // IPv6: the first 64 bits masked as widely, the rest as it is.
    let six: [UInt8] =
      [0xFF, 0xFF, 0x0F, 0xFF, 0x55, 0x55, 0x55, 0x55, 0, 0, 0, 0, 0, 0, 0, 1] + [0xFF, 0xFF, 0xFF, 0xFF, 0x55, 0x55, 0x55, 0x55, 0, 0, 0, 0, 0, 0, 0, 1]
    #expect(PeerRank.priority(address("ffff:ffff:ffff:ffff::1"), address("ffff:0fff:ffff:ffff::1")) == NodeIdentity.crc32c(six))
    // Two kinds of address have none; without its own outside address, a device still spreads its choices.
    #expect(PeerRank.priority(address("10.0.0.1"), address("2001:db8::1")) == nil)
    #expect(PeerRank.fallback(address("98.76.54.32")) != PeerRank.fallback(address("123.213.32.10")))
    #expect(NodeIdentity.crc32c(Array("123456789".utf8)) == 0xE306_9283)
  }

  // MARK: The upload speed it finds

  /// A line that carries 100 KiB/s up, where downloads of 1000 KiB/s suffer once uploads go above 80 KiB/s and get only 40%
  /// at 100 KiB/s. Swirl finds that, and downloads are slowed down in only a few seconds of the hour.
  @Test func findsTheUploadSpeedThatSlowsDownloads() throws {
    func line(_ limit: Double?) -> (up: Double, down: Double) {
      let up = min(limit ?? .infinity, 100 * 1024)
      let harm = max(0, (up - 80 * 1024) / (20 * 1024))
      return (up, 1000 * 1024 * (1 - 0.6 * harm))
    }
    var tuner = UploadTuner()
    var limit: Double?
    var slowed = 0
    for now in 0..<3600 {
      let (up, down) = line(limit)
      if down < 990 * 1024 { slowed += 1 }
      limit = tuner.next(UploadTuner.Second(upload: up, download: down, isDownloading: true), now: now)
    }
    #expect(slowed < 360, "Downloads were slowed down for \(slowed) seconds")
    let held = try #require(tuner.limit)
    #expect(held >= 70 * 1024 && held <= 81 * 1024, "Uploads are held to \(held / 1024) KiB/s")
    #expect(tuner.status.limit == Int(held) && tuner.status.hurtsAt != nil)
  }

  @Test func uploadSpeedNeverGoesAboveTheLimitAndLeavesSeedsAlone() {
    // With the person's 50 KiB/s, nothing hurts and nothing is ever held higher.
    var bounded = UploadTuner()
    for now in 0..<1210 {
      let up = min(bounded.limit ?? .infinity, 50 * 1024)
      let held = bounded.next(UploadTuner.Second(upload: up, download: 1000 * 1024, isDownloading: true, ceiling: 50 * 1024), now: now)
      #expect((held ?? 0) <= 50 * 1024)
    }
    #expect(bounded.limit == nil, "Nothing slowed downloads, so nothing is held")
    // Nothing downloads: uploads can't hurt it, so they're never held back.
    var seeding = UploadTuner()
    for now in 0..<1200 { _ = seeding.next(UploadTuner.Second(upload: 100 * 1024, download: 0, isDownloading: false), now: now) }
    #expect(seeding.limit == nil && !seeding.isTesting)
  }

  // MARK: Settings

  @Test func seedingSettingsReadOldAndDamagedData() throws {
    let empty = try JSONDecoder().decode(SeedingSettings.self, from: Data("{}".utf8))
    #expect(empty == SeedingSettings() && empty.superSeedsAutomatically && !empty.findsUploadSpeed)
    let later = try JSONDecoder().decode(SeedingSettings.self, from: Data(#"{"version":9,"findsUploadSpeed":true,"superSeedsAutomatically":"no","more":1}"#.utf8))
    #expect(later.findsUploadSpeed && later.superSeedsAutomatically && later.version == 9)
    let again = try JSONDecoder().decode(SeedingSettings.self, from: JSONEncoder().encode(SeedingSettings(superSeedsAutomatically: false, findsUploadSpeed: true)))
    #expect(!again.superSeedsAutomatically && again.findsUploadSpeed)
  }

  // MARK: Helpers

  /// A swarm in rounds: a seed that sends four pieces a round, and twenty peers that each send one and take two. A peer
  /// asks whoever sends it something for the rarest piece it lacks that the other has, as clients do; from the seed it
  /// only sees what super seeding shows it. What's sent in a round arrives at its end, and is announced.
  static func simulate(pieces: Int, peers count: Int, superSeeding: Bool) -> (seedSent: Int, rounds: Int, isComplete: Bool) {
    let seedSends = 4, peerSends = 1, peerTakes = 2
    var has = Array(repeating: Bitfield(count: pieces), count: count)
    var availability = [UInt16](repeating: 0, count: pieces)
    var seeder = SuperSeeder(pieceCount: pieces)
    if superSeeding { for peer in 0..<count { seeder.add(PeerKey(peer)) } }
    var seedSent = 0, round = 0
    while has.contains(where: { !$0.isComplete }), round < 5000 {
      round += 1
      if superSeeding {
        let before = has
        for peer in 0..<count where !before[peer].isComplete {
          _ = seeder.next(
            for: PeerKey(peer), has: before[peer], availability: availability,
            isLackedElsewhere: { piece in (0..<count).contains { $0 != peer && !before[$0][piece] } }, now: round)
        }
      }
      var taking = [Int](repeating: 0, count: count)
      var incoming = [Set<Int>](repeating: [], count: count)
      // The seed first, then the peers, each round in another order.
      let sources: [Int?] = [nil] + (0..<count).map { Optional(($0 + round) % count) }
      for source in sources {
        var sent = 0
        for step in 0..<count where sent < (source == nil ? seedSends : peerSends) {
          let peer = (step + round * 3) % count
          guard peer != source, taking[peer] < peerTakes, !has[peer].isComplete else { continue }
          var best: Int?
          var bestKey = (Int.max, Int.max)
          for piece in 0..<pieces where !has[peer][piece] && !incoming[peer].contains(piece) {
            let isOffered = source.map { has[$0][piece] } ?? (!superSeeding || seeder.allows(piece, for: PeerKey(peer)))
            guard isOffered else { continue }
            let key = (Int(availability[piece]), (piece + peer * 7) % pieces)
            if key < bestKey {
              best = piece
              bestKey = key
            }
          }
          guard let piece = best else { continue }
          incoming[peer].insert(piece)
          taking[peer] += 1
          sent += 1
          if source == nil { seedSent += 1 }
        }
      }
      for peer in 0..<count {
        for piece in incoming[peer].sorted() {
          has[peer][piece] = true
          availability[piece] += 1
          if superSeeding { seeder.noteHave(piece, from: PeerKey(peer)) }
        }
      }
    }
    return (seedSent, round, has.allSatisfy(\.isComplete))
  }

  /// An extension handshake that says upload only, and takes libtorrent's message for it as 3.
  static let uploadOnly = Data("d1:md11:upload_onlyi3ee11:upload_onlyi1ee".utf8)

  static func haves(in messages: [PeerMessage]) -> [Int] {
    var found: [Int] = []
    for case .have(let piece) in messages { found.append(piece) }
    return found
  }

  static func pieces(in messages: [PeerMessage]) -> [Int] {
    var found: [Int] = []
    for case .piece(let index, _, _) in messages { found.append(index) }
    return found
  }

  /// A peer that the test plays, connected to `session` for the torrent with `infoHash`.
  static func connect(to session: TorrentSession, infoHash: Data) async throws -> PlayedPeer {
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await session.listeningPort))
    try await channel.open()
    try await channel.send(Handshake.ours(infoHash: infoHash, peerID: Data.random(count: 20), supportsV2: false).encoded())
    _ = try Handshake.decode(try await channel.receive(exactly: 68))
    return PlayedPeer(channel)
  }

  /// Waits until `condition` holds, at most `seconds`.
  static func eventually(within seconds: Double = 20, _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return await condition()
  }

  /// A file of random bytes, a little short of `pieces` whole pieces, in the workspace's content folder, and its torrent.
  private func content(pieces: Int, pieceLength: Int) throws -> (Data, Metainfo) {
    let folder = workspace.root.appending(path: "content")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var generator = SystemRandomNumberGenerator()
    let data = Data((0..<(pieces * pieceLength - 1000)).map { _ in UInt8.random(in: 0...255, using: &generator) })
    let url = folder.appending(path: "shared.bin")
    try data.write(to: url)
    var options = TorrentCreator.Options()
    options.format = .v1
    options.pieceLength = pieceLength
    let torrent = try TorrentCreator().create(from: url, options: options)
    return (torrent, try Metainfo(data: torrent))
  }
}
