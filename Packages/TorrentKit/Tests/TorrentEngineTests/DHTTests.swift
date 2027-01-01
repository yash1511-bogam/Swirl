import Foundation
import Testing
@testable import TorrentEngine

/// The DHT's parts on their own: IDs that fit addresses (BEP 42), tokens, votes and limits, the routing table, the peers it
/// keeps and their bloom filters (BEP 33), searches, messages from strangers, and Local Peer Discovery's announcements.
@Suite("DHT parts")
struct DHTTests {
  // MARK: BEP 42

  @Test func crc32cIsCastagnolis() {
    #expect(NodeIdentity.crc32c(Array("123456789".utf8)) == 0xE306_9283)
    #expect(NodeIdentity.crc32c([UInt8]()) == 0)
  }

  /// BEP 42's own examples: an address, the random number, and the ID the BEP lists for them.
  static let vectors: [(host: String, random: UInt8, id: String)] = [
    ("124.31.75.21", 1, "5fbfbff10c5d6a4ec8a88e4c6ab4c28b95eee401"),
    ("21.75.31.124", 86, "5a3ce9c14e7a08645677bbd1cfe7d8f956d53256"),
    ("65.23.51.170", 22, "a5d43220bc8f112a3d426c84764f8c2a1150e616"),
    ("84.124.73.14", 65, "1b0321dd1bb1fe518101ceef99462b947a01ff41"),
    ("43.213.53.83", 90, "e56f6cbf5b7c4be0237986d5243b87aa6d51305a"),
  ]

  @Test(arguments: 0..<5) func idsAreMadeAsBEP42Shows(index: Int) throws {
    let vector = Self.vectors[index]
    let listed = try #require(Data(hexString: vector.id))
    #expect(NodeIdentity.fits(listed, vector.host))
    let made = try #require(NodeIdentity.makeID(for: vector.host, random: vector.random))
    #expect(made[0] == listed[0])
    #expect(made[1] == listed[1])
    #expect(made[2] & 0xF8 == listed[2] & 0xF8)
    #expect(made[19] == vector.random)
    #expect(NodeIdentity.fits(made, vector.host))
  }

  @Test func idsThatDontFitTheirAddressAreTold() throws {
    let listed = try #require(Data(hexString: Self.vectors[0].id))
    #expect(!NodeIdentity.fits(listed, "124.31.75.22"))
    #expect(!NodeIdentity.fits(listed, "21.75.31.124"))
    #expect(!NodeIdentity.fits(Data(repeating: 0, count: 19), "124.31.75.21"))
    // Local networks are exempt.
    for host in ["10.1.2.3", "172.20.1.1", "192.168.1.20", "169.254.3.4", "127.0.0.1", "fe80::1", "fd00::5"] {
      #expect(NodeIdentity.fits(Data(repeating: 0, count: 20), host))
    }
    let six = try #require(NodeIdentity.makeID(for: "2001:db8:1::7"))
    #expect(NodeIdentity.fits(six, "2001:db8:1::7"))
    #expect(NodeIdentity.fits(six, "2001:db8:1::8"), "only the first 64 bits count")
    #expect(!NodeIdentity.fits(six, "2001:db9:1::7"))
  }

  @Test func smallNetworksAreTold() throws {
    #expect(NetworkKey("45.1.2.3") == NetworkKey("45.1.2.200"))
    #expect(NetworkKey("45.1.2.3") != NetworkKey("45.1.3.3"))
    #expect(NetworkKey("2001:db8:1:2::1") == NetworkKey("2001:db8:1:2:ffff::9"))
    #expect(NetworkKey("2001:db8:1:2::1") != NetworkKey("2001:db8:1:3::1"))
    #expect(NetworkKey("192.168.1.1") == nil)
  }

  // MARK: Tokens, votes and limits

  @Test func tokensLastFiveToTenMinutes() {
    var keeper = TokenKeeper(now: .zero)
    let token = keeper.token(for: "45.1.2.3", at: .zero)
    let at299 = keeper.isValid(token, for: "45.1.2.3", at: .seconds(299))
    let at599 = keeper.isValid(token, for: "45.1.2.3", at: .seconds(599))
    let elsewhere = keeper.isValid(token, for: "45.1.2.4", at: .seconds(599))
    let at600 = keeper.isValid(token, for: "45.1.2.3", at: .seconds(600))
    let madeUp = keeper.isValid(Data("made up".utf8), for: "45.1.2.3", at: .seconds(600))
    #expect(at299)
    #expect(at599)
    #expect(!elsewhere, "only from the address it was given to")
    #expect(!at600)
    #expect(!madeUp)
    var quiet = TokenKeeper(now: .zero)
    let early = quiet.token(for: "45.1.2.3", at: .seconds(10))
    let late = quiet.isValid(early, for: "45.1.2.3", at: .seconds(3600))
    #expect(!late, "a long pause forgets both secrets")
  }

  @Test func oneNetworkCannotMoveTheID() {
    var votes = AddressVotes()
    for i in 1...50 { votes.add("77.1.2.3", from: PeerAddress(host: "203.0.113.\(i)", port: 6881), at: .zero) }
    #expect(votes.agreed(at: .zero) == nil)
    // Nodes on the local network see this device's local address.
    for i in 1...20 { votes.add("192.168.1.5", from: PeerAddress(host: "192.168.1.\(i + 20)", port: 6881), at: .zero) }
    #expect(votes.agreed(at: .zero) == nil)
    for i in 1...8 { votes.add("77.1.2.3", from: PeerAddress(host: "45.\(i).1.1", port: 6881), at: .zero) }
    #expect(votes.agreed(at: .zero) == "77.1.2.3")
    #expect(votes.agreed(at: .seconds(31 * 60)) == nil, "votes run out")
  }

  @Test func votesNeedTwoThirds() {
    var votes = AddressVotes()
    for i in 1...9 { votes.add("77.1.2.3", from: PeerAddress(host: "45.\(i).1.1", port: 6881), at: .zero) }
    for i in 1...9 { votes.add("88.1.2.3", from: PeerAddress(host: "46.\(i).1.1", port: 6881), at: .zero) }
    #expect(votes.agreed(at: .zero) == nil)
    // A network votes once: its latest counts.
    for i in 1...9 { votes.add("77.1.2.3", from: PeerAddress(host: "46.\(i).1.2", port: 6881), at: .seconds(1)) }
    #expect(votes.agreed(at: .seconds(1)) == "77.1.2.3")
  }

  @Test func askingTooOftenIsDropped() {
    var limiter = QueryLimiter()
    var allowed = 0
    for _ in 0..<40 where limiter.allows("45.1.2.3", at: .zero) { allowed += 1 }
    #expect(allowed == Int(QueryLimiter.burst))
    let other4 = limiter.allows("45.1.2.4", at: .zero)
    let later = limiter.allows("45.1.2.3", at: .seconds(1))
    #expect(other4, "others may still ask")
    #expect(later, "the allowance grows back")
    var flood = QueryLimiter()
    var total = 0
    for i in 0..<1000 where flood.allows("45.\(i / 250).\(i % 250).1", at: .zero) { total += 1 }
    #expect(total == Int(QueryLimiter.totalBurst))
  }

  // MARK: Routing table

  private static let zero = Data(repeating: 0, count: 20)

  /// An ID in bucket 0 of a node whose ID is all zeros, told apart by `n`.
  private static func far(_ n: Int) -> Data {
    var id = Data(repeating: 0, count: 20)
    id[0] = 0x80
    id[18] = UInt8(n >> 8 & 0xFF)
    id[19] = UInt8(n & 0xFF)
    return id
  }

  @Test func aBucketTakesOneNodeOfEachNetwork() {
    var table = RoutingTable(ownID: Self.zero, family: .ipv4)
    for i in 1...20 { table.heard(Self.far(i), at: PeerAddress(host: "203.0.113.\(i)", port: 6881), answered: true, now: .zero, fits: false) }
    #expect(table.count == 1)
    for i in 1...20 { table.heard(Self.far(100 + i), at: PeerAddress(host: "45.\(i).1.1", port: 6881), answered: true, now: .zero, fits: true) }
    #expect(table.count == RoutingTable.k)
    // One node per address, in the whole table.
    var other = Self.zero
    other[0] = 0x40
    let samePlace = table.heard(other, at: PeerAddress(host: "45.1.1.1", port: 7000), answered: true, now: .zero, fits: true)
    #expect(samePlace == .ignored)
    // Someone else's claim of a known ID at another address isn't taken.
    let claim = table.heard(Self.far(101), at: PeerAddress(host: "46.1.1.1", port: 6881), answered: false, now: .zero, fits: true)
    #expect(claim == .ignored)
    let own = table.heard(Self.zero, at: PeerAddress(host: "46.2.1.1", port: 6881), answered: true, now: .zero, fits: true)
    #expect(own == .ignored)
  }

  @Test func idsThatFitPushOutThoseThatDont() {
    var table = RoutingTable(ownID: Self.zero, family: .ipv4)
    for i in 1...8 { table.heard(Self.far(i), at: PeerAddress(host: "45.\(i).1.1", port: 6881), answered: false, now: .zero, fits: false) }
    let fitting = PeerAddress(host: "46.1.1.1", port: 6881)
    let added = table.heard(Self.far(99), at: fitting, answered: true, now: .zero, fits: true)
    #expect(added == .added)
    #expect(table.count == RoutingTable.k)
    // One that doesn't fit only waits as a spare.
    let stranger = PeerAddress(host: "47.1.1.1", port: 6881)
    let waiting = table.heard(Self.far(98), at: stranger, answered: true, now: .zero, fits: false)
    #expect(waiting != .added)
    #expect(!table.contains(stranger))
  }

  @Test func aNodeThatStopsAnsweringMakesRoomForASpare() {
    var table = RoutingTable(ownID: Self.zero, family: .ipv4)
    for i in 1...8 { table.heard(Self.far(i), at: PeerAddress(host: "45.\(i).1.1", port: 6881), answered: true, now: .zero, fits: true) }
    let spare = PeerAddress(host: "46.1.1.1", port: 6881)
    _ = table.heard(Self.far(50), at: spare, answered: true, now: .zero, fits: true)
    #expect(!table.contains(spare))
    let first = PeerAddress(host: "45.1.1.1", port: 6881)
    table.failed(first)
    #expect(table.contains(first))
    table.failed(first)
    #expect(!table.contains(first))
    #expect(table.contains(spare))
    // Good for 15 minutes, then questionable.
    let node = table.node(at: spare)!
    #expect(table.state(node, at: .seconds(60)) == .good)
    #expect(table.state(node, at: .seconds(16 * 60)) == .questionable)
  }

  @Test func theNearestAreFoundWithoutSortingEveryNode() {
    let own = Data.random(count: 20)
    var table = RoutingTable(ownID: own, family: .ipv4)
    for i in 0..<600 {
      table.heard(Data.random(count: 20), at: PeerAddress(host: "10.\(i / 250).\(i % 250).1", port: 6881), answered: true, now: .zero, fits: true)
    }
    for _ in 0..<20 {
      let target = Data.random(count: 20)
      let expected = table.nodes.sorted { RoutingTable.isNearer($0.id, than: $1.id, to: target) }.prefix(8).map(\.id)
      #expect(table.closest(to: target, count: 8).map(\.id) == Array(expected))
    }
    #expect(table.closest(to: own, count: 3).count == 3)
    for bucket in [0, 5, 37, 159] { #expect(RoutingTable.bucketIndex(table.randomID(inBucket: bucket), own: own) == bucket) }
  }

  @Test func theTableFollowsANewID() {
    var table = RoutingTable(ownID: Self.zero, family: .ipv4)
    for i in 1...8 { table.heard(Self.far(i), at: PeerAddress(host: "45.\(i).1.1", port: 6881), answered: true, now: .zero, fits: true) }
    var newID = Self.zero
    newID[0] = 0x80
    let rebuilt = table.rebuilt(around: newID, now: .zero)
    #expect(rebuilt.ownID == newID)
    #expect(rebuilt.count == 8)
    #expect(rebuilt.saved().count == 8)
  }

  // MARK: Stored peers and BEP 33

  static let bep33 = """
    F6C3F5EA A07FFD91 BDE89F77 7F26FB2B FF37BDB8 FB2BBAA2 FD3DDDE7 BACFFF75 EE7CCBAE
    FE5EEDB1 FBFAFF67 F6ABFF5E 43DDBCA3 FD9B9FFD F4FFD3E9 DFF12D1B DF59DB53 DBE9FA5B
    7FF3B8FD FCDE1AFB 8BEDD7BE 2F3EE71E BBBFE93B CDEEFE14 8246C2BC 5DBFF7E7 EFDCF24F
    D8DC7ADF FD8FFFDF DDFFF7A4 BBEEDF5C B95CE81F C7FCFF1F F4FFFFDF E5F7FDCB B7FD79B3
    FA1FC77B FE07FFF9 05B7B7FF C7FEFEFF E0B8370B B0CD3F5B 7F2BD93F EB4386CF DD6F7FD5
    BFAF2E9E BFFFFEEC D67ADBF7 C67F17EF D5D75EBA 6FFEBA7F FF47A91E B1BFBB53 E8ABFB57
    62ABE8FF 237279BF EFBFEEF5 FFC5FEBF DFE5ADFF ADFEE1FB 737FFFFB FD9F6AEF FEEE76B6
    FD8F72EF
    """

  @Test func bloomFiltersAreBEP33s() throws {
    var filter = BloomFilter()
    #expect(filter.estimate == 0)
    for i in 0...255 { filter.insert("192.0.2.\(i)") }
    for i in 0...0x3E7 { filter.insert("2001:db8::\(String(i, radix: 16))") }
    let expected = try #require(Data(hexString: Self.bep33.filter { !$0.isWhitespace }.lowercased()))
    #expect(filter.data == expected)
    #expect(abs(filter.estimate - 1224.9308) < 0.001)
    #expect(filter.mightContain("192.0.2.7"))
    let full = try #require(BloomFilter(bits: Data(repeating: 0xFF, count: 256)))
    #expect(full.count == nil, "a full filter is made up")
    #expect(BloomFilter(bits: Data(repeating: 0, count: 255)) == nil)
  }

  @Test func storedPeersHaveLimits() throws {
    var store = PeerStore()
    let hash = Data(repeating: 7, count: 20)
    for i in 0..<400 { store.add(hash, host: "45.\(i / 250).\(i % 250).9", port: 6881, isSeed: i % 2 == 0, at: .zero) }
    #expect(store.peers(for: hash, family: .ipv4, preferringNonSeeds: false, limit: 1000, at: .zero).count == PeerStore.perTorrent)
    #expect(!store.hasRoom(for: hash, host: "46.1.1.1"))
    // One entry per address: announcing again only updates it.
    let updated = store.add(hash, host: "45.0.0.9", port: 7000, isSeed: true, at: .seconds(60))
    #expect(updated)
    #expect(store.count == PeerStore.perTorrent)
    let filters = try #require(store.filters(for: hash, family: .ipv4, at: .seconds(60)))
    #expect(filters.seeds.mightContain("45.0.0.9"))
    #expect(store.filters(for: hash, family: .ipv6, at: .seconds(60)) == nil)
    #expect(store.peers(for: hash, family: .ipv4, preferringNonSeeds: true, limit: 1, at: .seconds(60)).count == 1)
    store.expire(at: .seconds(30 * 60 + 1))
    #expect(store.count == 1, "only the one announced again is left")
    store.expire(at: .seconds(31 * 60 + 1))
    #expect(store.count == 0)

    var crowded = PeerStore()
    var kept = 0
    for i in 0..<100 where crowded.add(Data(repeating: UInt8(i), count: 20), host: "46.1.1.1", port: 1, isSeed: true, at: .zero) { kept += 1 }
    #expect(kept == PeerStore.perAddress)
  }

  // MARK: Searches

  @Test func oneNetworkCannotTakeOverASearch() {
    let target = Data.random(count: 20)
    var search = DHTSearch(target: target)
    var ids: [PeerAddress: Data] = [:]
    for i in 1...40 {
      var id = target
      id[19] ^= UInt8(i)
      let address = PeerAddress(host: "203.0.113.\(i)", port: 6881)
      ids[address] = id
      search.add(address, id: id)
    }
    for i in 1...20 {
      let address = PeerAddress(host: "45.\(i).1.1", port: 6881)
      ids[address] = Data.random(count: 20)
      search.add(address, id: ids[address])
    }
    var askedHostile = 0
    while let next = search.next() {
      let isHostile = next.host.hasPrefix("203.0.113.")
      if isHostile { askedHostile += 1 }
      search.answered(DHTContact(id: ids[next]!, address: next), token: Data("t".utf8), fits: !isHostile)
    }
    #expect(askedHostile == DHTSearch.perNetwork)
    let targets = search.storageTargets()
    #expect(targets.filter { $0.contact.address.host.hasPrefix("203.0.113.") }.count <= 1)
    #expect(targets.filter(\.fits).count == DHTSearch.k)
    #expect(search.nearest(8, fitting: false).filter { $0.contact.address.host.hasPrefix("203.0.113.") }.count == 1)
  }

  @Test func aSearchWithoutBEP42StillEnds() {
    let target = Data.random(count: 20)
    var search = DHTSearch(target: target)
    var ids: [PeerAddress: Data] = [:]
    for i in 1...200 {
      let address = PeerAddress(host: "45.\(i).1.1", port: 6881)
      ids[address] = Data.random(count: 20)
      search.add(address, id: ids[address])
    }
    while let next = search.next() { search.answered(DHTContact(id: ids[next]!, address: next), token: Data("t".utf8), fits: false) }
    #expect(search.asked.count < 100)
    #expect(search.storageTargets().count == DHTSearch.k)
  }

  // MARK: Messages from strangers

  @Test func messagesAreReadAndWrittenBack() throws {
    let id = Data.random(count: 20)
    let target = Data.random(count: 20)
    let question = KRPC.query(
      transaction: Data([1, 2]), method: "get_peers", arguments: [KRPC.key("info_hash"): .bytes(target), KRPC.key("want"): ["n6", "x9"]],
      id: id, readOnly: true, version: nil)
    let parsed = try #require(KRPCMessage.parse(question))
    #expect(parsed.isReadOnly)
    guard case .query(let query) = parsed.body else {
      Issue.record("not a question")
      return
    }
    #expect(query.method == .getPeers)
    #expect(query.id == id)
    #expect(query.infoHash == target)
    #expect(query.want == [.ipv6])

    let asker = PeerAddress(host: "45.1.2.3", port: 6881)
    let node = DHTContact(id: Data.random(count: 20), address: PeerAddress(host: "45.9.9.9", port: 7000))
    let node6 = DHTContact(id: Data.random(count: 20), address: PeerAddress(host: "2001:db8::9", port: 7000))
    let answer = KRPC.response(
      transaction: Data([1, 2]),
      [
        KRPC.key("id"): .bytes(id), KRPC.key("nodes"): .bytes(KRPC.compact([node], family: .ipv4) + Data([1])),
        KRPC.key("nodes6"): .bytes(KRPC.compact([node6], family: .ipv6)),
        KRPC.key("values"): [.bytes(PeerAddress(host: "45.5.5.5", port: 1).compact!), .bytes(Data([1, 2, 3])), .bytes(PeerAddress(host: "2001:db8::5", port: 2).compact!)],
        KRPC.key("token"): .bytes(Data(repeating: 1, count: 100)), KRPC.key("BFsd"): .bytes(Data(repeating: 0, count: 255)),
      ], to: asker, version: KRPC.version)
    let reply = try #require(KRPCMessage.parse(answer))
    #expect(reply.seenAt == asker)
    guard case .response(let response) = reply.body else {
      Issue.record("not an answer")
      return
    }
    #expect(response.nodes == [node])
    #expect(response.nodes6 == [node6])
    #expect(response.values == [PeerAddress(host: "45.5.5.5", port: 1), PeerAddress(host: "2001:db8::5", port: 2)])
    #expect(response.token == nil, "a token that long isn't one")
    #expect(response.seeds == nil, "a filter of the wrong size isn't one")
  }

  @Test func damagedMessagesAreRefused() {
    let damaged: [String] = [
      "", "d", "de", "le", "i5e", "d1:t0:1:y1:qe", "d1:ti5e1:y1:qe", "d1:t2:aa1:y2:qqe", "d1:t2:aa1:y1:x1:q4:ping1:ad2:id20:aaaaaaaaaaaaaaaaaaaaee",
      "d1:t2:aa1:y1:q1:q4:ping1:ad2:id3:abcee", "d1:t2:aa1:y1:q1:q4:ping1:a5:helloe", "d1:t2:aa1:y1:r1:rd2:id19:aaaaaaaaaaaaaaaaaaaee",
      "d1:t2:aa1:y1:r1:r4:nonee", "d1:t2:aa1:y1:q1:q0:1:ad2:id20:aaaaaaaaaaaaaaaaaaaaee", "d1:t33:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1:y1:qe",
      "d1:t2:aa1:y1:q1:q4:ping1:ad2:id20:aaaaaaaaaaaaaaaaaaaae", "d1:t2:aa1:y1:q1:q4:ping1:ad2:id20:aaaaaaaaaaaaaaaaaaaaeeXYZ",
    ]
    for text in damaged { #expect(KRPCMessage.parse(Data(text.utf8)) == nil, "\(text)") }
    #expect(KRPCMessage.parse(Data(repeating: UInt8(ascii: "l"), count: 3000) + Data(repeating: UInt8(ascii: "e"), count: 3000)) == nil)
    guard case .error(let code)? = KRPCMessage.parse(Data("d1:eli201e5:Errore1:t2:aa1:y1:ee".utf8))?.body else {
      Issue.record("an error wasn't read")
      return
    }
    #expect(code == 201)
    // Questions with damaged parts are taken without them.
    let odd = Data("d1:ad2:id20:aaaaaaaaaaaaaaaaaaaa6:target3:abc4:wanti1e4:porti99999e5:token0:e1:q9:find_node1:t2:aa1:y1:qe".utf8)
    guard case .query(let query)? = KRPCMessage.parse(odd)?.body else {
      Issue.record("a question with odd parts wasn't read")
      return
    }
    #expect(query.target == nil)
    #expect(query.want == nil)
    #expect(query.port == nil)
    #expect(query.token == nil)
  }

  @Test func randomBytesNeverBreakTheReader() {
    var random = SplitMix(seed: 42)
    let valid = KRPC.query(transaction: Data([9, 9]), method: "find_node", arguments: [KRPC.key("target"): .bytes(Data(repeating: 3, count: 20))],
      id: Data(repeating: 1, count: 20), readOnly: false, version: KRPC.version)
    for round in 0..<3000 {
      var bytes: Data
      if round % 2 == 0 {
        bytes = Data((0..<Int(random.next() % 300)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
      } else {
        bytes = valid
        for _ in 0..<Int(random.next() % 4 + 1) { bytes[Int(random.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: random.next()) }
      }
      guard let message = KRPCMessage.parse(bytes) else { continue }
      #expect((1...32).contains(message.transaction.count))
      if case .query(let query) = message.body { #expect(query.id.count == 20) }
      if case .response(let response) = message.body {
        #expect(response.id.count == 20)
        #expect((response.nodes + response.nodes6).allSatisfy { $0.id.count == 20 && $0.address.isValidPeer })
      }
    }
  }

  // MARK: Local Peer Discovery

  @Test func localDiscoveryReadsAnnouncementsOfBothKinds() throws {
    let hash = Data(repeating: 0xAB, count: 20)
    let message = LocalPeerDiscovery.message([hash], port: 6881, cookie: "mine", family: .ipv6)
    #expect(String(decoding: message, as: UTF8.self).contains("Host: [ff15::efc0:988f]:6771\r\n"))
    let four = LocalPeerDiscovery.message([hash], port: 6881, cookie: "mine", family: .ipv4)
    #expect(String(decoding: four, as: UTF8.self).contains("Host: 239.192.152.143:6771\r\n"))
    let sender = PeerAddress(host: "fe80::1%4", port: 6771)
    #expect(LocalPeerDiscovery.read(message, from: sender, cookie: "mine") == nil, "its own come back with its cookie")
    let found = try #require(LocalPeerDiscovery.read(message, from: sender, cookie: "theirs"))
    #expect(found.hashes == [hash])
    #expect(found.peer == PeerAddress(host: "fe80::1%4", port: 6881))
    let noPort = Data("BT-SEARCH * HTTP/1.1\r\nPort: 0\r\nInfohash: \(hash.hexString)\r\n\r\n\r\n".utf8)
    #expect(LocalPeerDiscovery.read(noPort, from: sender, cookie: "x") == nil)
    let badHash = Data("BT-SEARCH * HTTP/1.1\r\nPort: 7000\r\nInfohash: abc\r\n\r\n\r\n".utf8)
    #expect(LocalPeerDiscovery.read(badHash, from: sender, cookie: "x") == nil)
    #expect(LocalPeerDiscovery.read(Data(repeating: 0x41, count: 3000), from: sender, cookie: "x") == nil)
    var many = "BT-SEARCH * HTTP/1.1\r\nPort: 7000\r\n"
    for i in 0..<LocalPeerDiscovery.hashesTaken + 5 { many += "Infohash: \(Data(repeating: UInt8(i), count: 20).hexString)\r\n" }
    #expect(LocalPeerDiscovery.read(Data(many.utf8), from: sender, cookie: "x")?.hashes.count == LocalPeerDiscovery.hashesTaken)
  }

  @Test func announcementsOnlyCountFromNearby() throws {
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "192.168.1.7", port: 1), []))
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "fe80::7%3", port: 1), []))
    #expect(!LocalPeerDiscovery.isNearby(PeerAddress(host: "45.1.2.3", port: 1), []))
    let home = try #require(NetworkKey("2001:db8:5::1"))
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "2001:db8:5::7", port: 1), [home]))
    #expect(!LocalPeerDiscovery.isNearby(PeerAddress(host: "2001:db8:6::7", port: 1), [home]))
  }
}

/// A small generator that gives the same numbers every time, so that the test checks the same inputs on every run.
struct SplitMix: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}
