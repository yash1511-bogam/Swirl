import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: The DHT's messages

  /// One DHT message (KRPC, BEP 5), with what BEP 32 (IPv6), BEP 33 (scrapes), BEP 42 (where the asker was seen) and BEP 43
  /// (read-only nodes) add. What's taken has the sizes the BEPs give, an answer's nodes and peers are usable addresses of
  /// their kind and no more than are kept, and a question or an answer written again from what was taken reads the same.
  static func krpc(_ input: Data) throws {
    guard let message = KRPCMessage.parse(input) else { return }
    guard (1...32).contains(message.transaction.count) else { throw Violation("a transaction of \(message.transaction.count) bytes was taken") }
    if let seen = message.seenAt, seen.compact == nil { throw Violation("\(seen) was taken for where this node was seen") }
    switch message.body {
    case .query(let query):
      guard query.id.count == 20, query.target.map({ $0.count == 20 }) ?? true, query.infoHash.map({ $0.count == 20 }) ?? true,
        query.token.map({ (1...64).contains($0.count) }) ?? true, query.port.map({ (1...65535).contains($0) }) ?? true, query.want.map({ !$0.isEmpty }) ?? true
      else { throw Violation("a question was taken with values out of range: \(query)") }
      let name: String =
        switch query.method {
        case .ping: "ping"
        case .findNode: "find_node"
        case .getPeers: "get_peers"
        case .announcePeer: "announce_peer"
        case .other(let other): other
        }
      // A name that wasn't UTF-8 is longer once it's written as UTF-8.
      guard (1...32).contains(name.utf8.count) else { return }
      var arguments: [Data: BencodeValue] = [:]
      func set(_ key: String, _ value: BencodeValue?) { if let value { arguments[KRPC.key(key)] = value } }
      set("target", query.target.map { .bytes($0) })
      set("info_hash", query.infoHash.map { .bytes($0) })
      set("token", query.token.map { .bytes($0) })
      set("port", query.port.map { .integer(Int64($0)) })
      let wanted: [BencodeValue]? = query.want.map { want in want.sorted { $0.rawValue < $1.rawValue }.map { .bytes(KRPC.key($0 == .ipv4 ? "n4" : "n6")) } }
      set("want", wanted.map(BencodeValue.list))
      for (key, isSet) in [("implied_port", query.impliedPort), ("seed", query.isSeed), ("noseed", query.noSeed), ("scrape", query.scrape)] where isSet {
        set(key, .integer(1))
      }
      let written = KRPC.query(
        transaction: message.transaction, method: name, arguments: arguments, id: query.id, readOnly: message.isReadOnly, version: KRPC.version)
      guard let again = KRPCMessage.parse(written), case .query(let read) = again.body, read == query, again.isReadOnly == message.isReadOnly,
        again.transaction == message.transaction
      else { throw Violation("a question doesn't read the same once written again: \(query)") }
    case .response(let response):
      guard response.id.count == 20, response.nodes.count <= KRPC.contactLimit, response.nodes6.count <= KRPC.contactLimit,
        response.values.count <= KRPC.valueLimit, response.token.map({ (1...64).contains($0.count) }) ?? true
      else { throw Violation("an answer was taken with \(response.nodes.count) and \(response.nodes6.count) nodes and \(response.values.count) peers") }
      for (family, contacts) in [(AddressFamily.ipv4, response.nodes), (.ipv6, response.nodes6)] {
        for contact in contacts where contact.id.count != 20 || contact.address.family != family || !contact.address.isValidPeer {
          throw Violation("\(contact.address) was taken as a node of \(family)")
        }
      }
      if let peer = response.values.first(where: { !$0.isValidPeer || $0.compact == nil }) { throw Violation("\(peer) was taken as a peer") }
      var reply: [Data: BencodeValue] = [KRPC.key("id"): .bytes(response.id)]
      func set(_ key: String, _ value: BencodeValue?) { if let value { reply[KRPC.key(key)] = value } }
      set("nodes", response.nodes.isEmpty ? nil : .bytes(KRPC.compact(response.nodes, family: .ipv4)))
      set("nodes6", response.nodes6.isEmpty ? nil : .bytes(KRPC.compact(response.nodes6, family: .ipv6)))
      let values: [BencodeValue] = response.values.compactMap { $0.compact.map(BencodeValue.bytes) }
      set("values", values.isEmpty ? nil : .list(values))
      set("token", response.token.map { .bytes($0) })
      set("BFsd", response.seeds.map { .bytes($0.data) })
      set("BFpe", response.downloaders.map { .bytes($0.data) })
      _ = (response.seeds?.count, response.downloaders?.estimate)
      let seen = message.seenAt ?? PeerAddress(host: "192.0.2.1", port: 6881)
      let written = KRPC.response(transaction: message.transaction, reply, to: seen, version: nil)
      // Long lists of IPv6 peers don't fit into what's read; that's not what's checked here.
      guard written.count <= KRPC.largest else { return }
      // Where the asker was seen comes back as the same address, though not always in the same form: an IPv4 address inside
      // an IPv6 one may be written as that IPv4 address.
      guard let again = KRPCMessage.parse(written), case .response(let read) = again.body, read.id == response.id, read.nodes == response.nodes,
        read.nodes6 == response.nodes6, read.values == response.values, read.token == response.token, read.seeds == response.seeds,
        read.downloaders == response.downloaders, let echoed = again.seenAt, echoed.port == seen.port,
        PeerAddress.numericHost(echoed.host) == PeerAddress.numericHost(seen.host)
      else { throw Violation("an answer doesn't read the same once written again") }
      for contact in response.nodes + response.nodes6 { _ = NodeIdentity.fits(contact.id, contact.address.host) }
    case .error:
      break
    }
  }

  static var krpcSeeds: [Data] {
    let id = Data(repeating: 0x11, count: 20), hash = Data(repeating: 0x22, count: 20)
    func query(_ method: String, _ arguments: [Data: BencodeValue], readOnly: Bool = false) -> Data {
      KRPC.query(transaction: Data("aa".utf8), method: method, arguments: arguments, id: id, readOnly: readOnly, version: KRPC.version)
    }
    let want: BencodeValue = .list([.bytes(KRPC.key("n4")), .bytes(KRPC.key("n6")), .bytes(KRPC.key("n8"))])
    let peers = [PeerAddress(host: "203.0.113.5", port: 6881), PeerAddress(host: "2001:db8::7", port: 51413)]
    let nodes = [DHTContact(id: id, address: peers[0])], nodes6 = [DHTContact(id: hash, address: peers[1])]
    var bloom = BloomFilter()
    bloom.insert("203.0.113.5")
    let reply: [Data: BencodeValue] = [
      KRPC.key("id"): .bytes(id), KRPC.key("nodes"): .bytes(KRPC.compact(nodes, family: .ipv4)),
      KRPC.key("nodes6"): .bytes(KRPC.compact(nodes6, family: .ipv6)), KRPC.key("token"): .bytes(Data("tok".utf8)),
      KRPC.key("values"): .list(peers.compactMap { $0.compact.map(BencodeValue.bytes) }), KRPC.key("BFsd"): .bytes(bloom.data),
      KRPC.key("BFpe"): .bytes(BloomFilter().data),
    ]
    return [
      query("ping", [:]),
      query("find_node", [KRPC.key("target"): .bytes(hash), KRPC.key("want"): want], readOnly: true),
      query("get_peers", [KRPC.key("info_hash"): .bytes(hash), KRPC.key("noseed"): .integer(1), KRPC.key("scrape"): .integer(1)]),
      query(
        "announce_peer",
        [KRPC.key("info_hash"): .bytes(hash), KRPC.key("token"): .bytes(Data("tok".utf8)), KRPC.key("port"): .integer(6881), KRPC.key("implied_port"): .integer(1),
         KRPC.key("seed"): .integer(1)]),
      query("get", [KRPC.key("target"): .bytes(hash)]),
      KRPC.response(transaction: Data("bb".utf8), reply, to: PeerAddress(host: "198.51.100.9", port: 1234), version: KRPC.version),
      KRPC.response(transaction: Data("cc".utf8), [KRPC.key("id"): .bytes(id)], to: PeerAddress(host: "2001:db8::9", port: 4321), version: nil),
      KRPC.error(transaction: Data("dd".utf8), code: 203, "Invalid token"),
    ]
  }

  // MARK: Holepunching

  /// BEP 55's `ut_holepunch` message from a peer, and what this device does with a rendezvous and with peer exchange's
  /// hints, among peers and addresses of the input's choosing. A message that's taken reads the same once written; an
  /// address reaches as far as its bytes say, an IPv4 address inside an IPv6 one as that IPv4 address; and no stranger can
  /// have two peers introduced to an address of this device's segment, or to one of a private network from the internet.
  static func holepunch(_ input: Data) throws {
    var bytes = Bytes(input)
    let payload = bytes.chunk()
    let message = try? HolepunchMessage(payload: payload)
    if let message {
      guard payload.count <= HolepunchMessage.largest, message.kind == .error || message.code == 0 else {
        throw Violation("a holepunch message of \(payload.count) bytes was taken with code \(message.code)")
      }
      for answer in [message, message.connectToSame] + HolepunchMessage.Refusal.allCases.map({ message.refused($0) }) {
        guard let again = try? HolepunchMessage(payload: answer.encoded()), again == answer, again.address == message.address else {
          throw Violation("a holepunch message doesn't read the same once written: \(answer)")
        }
      }
      guard let made = HolepunchMessage.rendezvous(message.endpoint), (try? HolepunchMessage(payload: made.encoded()))?.endpoint == message.endpoint else {
        throw Violation("a rendezvous for \(message.endpoint) doesn't name it")
      }
    }
    let addresses = (0..<3).map { _ in strangerAddress(&bytes) }
    for address in addresses {
      let scope = HolepunchScope(address)
      guard scope == reach(address) else { throw Violation("\(address) was taken to reach \(scope), not \(reach(address))") }
      for sender in addresses where HolepunchScope.allows(address, from: sender) != mayPass(address, from: sender) {
        throw Violation("\(address) at the word of \(sender) was allowed: \(HolepunchScope.allows(address, from: sender))")
      }
    }
    // A rendezvous from a peer of the input's choosing, among others of its choosing.
    let asker = HolepunchPeer(
      key: 1, address: addresses[0], connectable: bytes.bool() ? addresses[1] : nil, speaksHolepunch: bytes.bool(), isUTP: bytes.bool())
    var peers = [asker]
    for key in 2..<(2 + UInt64(bytes.byte() % 4)) {
      let address = strangerAddress(&bytes)
      let connectable = bytes.bool() ? strangerAddress(&bytes) : nil
      peers.append(HolepunchPeer(key: key, address: address, connectable: connectable, speaksHolepunch: bytes.bool(), isUTP: bytes.bool()))
    }
    let ownHosts: Set<String> = bytes.bool() ? [addresses[2].host] : []
    if let rendezvous = message ?? HolepunchMessage.rendezvous(addresses[2]) {
      switch HolepunchRelay.decide(rendezvous, from: asker, peers: peers, ownHosts: ownHosts) {
      case .introduce(let toAsker, let key, let toTarget):
        let endpoint = rendezvous.endpoint
        guard rendezvous.kind == .rendezvous, asker.speaksHolepunch, key != asker.key, !asker.isAt(endpoint), !ownHosts.contains(endpoint.host),
          let target = peers.first(where: { $0.key == key }), target.speaksHolepunch, target.isAt(endpoint), mayPass(endpoint, from: asker.address)
        else { throw Violation("\(endpoint) was introduced at the word of \(asker.address)") }
        guard toAsker.kind == .connect, toAsker.endpoint == endpoint, toTarget.kind == .connect, mayPass(toTarget.endpoint, from: target.address) else {
          throw Violation("an introduction sent \(target.address) to \(toTarget.endpoint)")
        }
      case .refuse(let answer):
        guard answer.kind == .error, answer.address == rendezvous.address, answer.refusal != nil else { throw Violation("a rendezvous was refused with \(answer)") }
      case .ignore:
        break
      }
    }
    // Peer exchange from those peers, and the relays it names.
    var holepunch = ControllerHolepunch()
    let start = ContinuousClock.now
    var targets: [PeerAddress] = []
    for step in 0..<Int(bytes.byte() % 32) {
      let now = start + .seconds(step)
      let from = peers[Int(bytes.byte()) % peers.count]
      switch bytes.byte() % 3 {
      case 0:
        let added = (0..<Int(bytes.byte() % 8)).map { _ in strangerAddress(&bytes) }
        let flags = Dictionary(added.map { ($0, bytes.byte()) }, uniquingKeysWith: { $1 })
        targets += added
        holepunch.learn(added: added, dropped: targets.filter { _ in bytes.byte() == 0 }, flags: flags, from: from.key, introduces: from.speaksHolepunch, at: now)
      case 1:
        holepunch.lost(from.key)
      default:
        holepunch.expire(at: now)
      }
      guard holepunch.hints.count <= ControllerHolepunch.hintLimit,
        holepunch.hints.allSatisfy({ $0.key.isValidPeer && $0.value.relays.count <= ControllerHolepunch.relaysPerHint })
      else { throw Violation("\(holepunch.hints.count) hints were kept") }
      let known = Dictionary(peers.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
      for target in targets.suffix(8) {
        guard let key = holepunch.relay(for: target, among: known) else { continue }
        guard let relay = known[key], relay.speaksHolepunch, !relay.isAt(target), mayPass(target, from: relay.address) else {
          throw Violation("\(target) would be asked about at the word of peer \(key)")
        }
      }
    }
  }

  /// An address as strangers name one: in 4 or 16 bytes and a port, or as text.
  private static func strangerAddress(_ bytes: inout Bytes) -> PeerAddress {
    switch bytes.byte() % 3 {
    case 0:
      let raw = bytes.bytes(6)
      return PeerAddress.parseCompact(raw + Data(count: 6 - raw.count)).first ?? PeerAddress(host: "0.0.0.0", port: 0)
    case 1:
      let raw = bytes.bytes(18)
      return PeerAddress.parseCompact6(raw + Data(count: 18 - raw.count)).first ?? PeerAddress(host: "::", port: 0)
    default:
      return PeerAddress(host: String(decoding: bytes.chunk().prefix(64), as: UTF8.self), port: bytes.word())
    }
  }

  /// How far an address reaches, from its bytes, worked out without HolepunchScope.
  private static func reach(_ address: PeerAddress) -> HolepunchScope {
    var ipv4 = IPv4Bytes(address.host)
    if ipv4 == nil {
      guard address.isIPv6, let compact = address.compact, compact.count == 18 else { return .nearby }
      let b = [UInt8](compact.prefix(16))
      if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF {
        ipv4 = Array(b[12...])
      } else if (b[0] == 0xFE && b[1] & 0xC0 == 0x80) || b[0..<15].allSatisfy({ $0 == 0 }) {
        return .nearby
      } else {
        return b[0] & 0xE0 == 0x20 ? .global : .local
      }
    }
    guard let ipv4 else { return .nearby }
    switch (ipv4[0], ipv4[1]) {
    case (127, _), (0, _), (169, 254): return .nearby
    case (10, _), (192, 168), (172, 16...31), (100, 64...127): return .local
    default: return .global
    }
  }

  /// Whether `address` may be passed on or connected to at the word of a peer at `sender`.
  private static func mayPass(_ address: PeerAddress, from sender: PeerAddress) -> Bool {
    guard address.isValidPeer else { return false }
    switch reach(address) {
    case .global: return true
    case .local: return reach(sender) == .local
    case .nearby: return false
    }
  }

  static var holepunchSeeds: [Data] {
    let v4 = HolepunchMessage.rendezvous(PeerAddress(host: "203.0.113.5", port: 6881))?.encoded() ?? Data()
    let v6 = HolepunchMessage.connect(PeerAddress(host: "2001:db8::7", port: 51413))?.encoded() ?? Data()
    let refused = HolepunchMessage.rendezvous(PeerAddress(host: "198.51.100.1", port: 1))?.refused(.notConnected).encoded() ?? Data()
    // Addresses: compact IPv4, compact IPv6, and text; then the asker's choices, the other peers and peer exchange.
    let global4: [UInt8] = [0, 203, 0, 113, 9, 0x1A, 0xE1], private4: [UInt8] = [0, 192, 168, 1, 20, 0x1A, 0xE1]
    let mapped: [UInt8] = [1] + [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 127, 0, 0, 1, 0x1A, 0xE1]
    func text(_ host: String) -> [UInt8] { [2] + [UInt8](FuzzBytes.chunk(Data(host.utf8))) + [0x1A, 0xE1] }
    // The asker listens elsewhere and speaks it over uTP, and two others: one on the internet, one at home.
    let others: [UInt8] = [1, 1, 1, 2] + global4 + [1] + private4 + [1, 1] + private4 + [0, 1, 1]
    // This device isn't the third address. Then peer exchange from the second peer, with the holepunch flag, the first one
    // leaving, a while later, and the second one again with one of them dropped.
    let exchange: [UInt8] =
      [0, 5, 1, 0, 3] + global4 + mapped + text("::ffff:192.168.1.20") + [8, 8, 8, 9, 9, 9] + [0, 1] + [0, 2]
      + [1, 0, 1] + global4 + [8, 0, 9, 9, 9] + [2, 0, 1] + private4 + [8, 9, 9, 9, 9, 9]
    return [
      Data(FuzzBytes.chunk(v4)) + Data(global4 + private4 + global4 + others + exchange),
      Data(FuzzBytes.chunk(v6)) + Data(private4 + text("::ffff:127.0.0.1") + mapped + others + exchange),
      Data(FuzzBytes.chunk(refused)) + Data(text("fe80::1%en0") + text("::ffff:10.1.2.3") + text("2001:db8::1") + others + exchange),
      Data(FuzzBytes.chunk(Data([0, 1]) + Data(repeating: 0, count: 15) + Data([1, 0, 80]))) + Data(mapped + private4 + mapped + others),
    ]
  }

  // MARK: The smaller parts of the protocol

  /// What peers control of the Fast extension (BEP 6), lt_donthave (BEP 54) and the pace of requests: the allowed-fast set
  /// for any address and torrent, a don't-have's piece, the recent pieces against a plain list, and how many requests go
  /// to a peer for any speed, delay and `reqq`.
  static func peerWire(_ input: Data) throws {
    var bytes = Bytes(input)
    let payload = bytes.chunk()
    if let piece = DontHaveMessage.decode(payload) {
      guard piece >= 0, DontHaveMessage.encode(piece: piece) == payload else { throw Violation("a don't-have for piece \(piece) doesn't read back") }
    }
    let pieceCount = Int(bytes.uint32() % (1 << 22)), count = bytes.number(below: 65)
    let infoHash = bytes.bytes(20)
    let isIPv6 = bytes.bool()
    let address = [UInt8](bytes.bytes(isIPv6 ? 16 : 4))
    let set = AllowedFast.pieces(count: count, pieceCount: pieceCount, infoHash: infoHash, address: address)
    if infoHash.count == 20, address.count == 4 || address.count == 16 {
      guard set.count == min(count, pieceCount), Set(set).count == set.count, set.allSatisfy({ (0..<pieceCount).contains($0) }) else {
        throw Violation("an allowed-fast set of \(set.count) pieces for \(min(count, pieceCount))")
      }
      if address.count == 4 {
        let inside = [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + address
        guard AllowedFast.pieces(count: count, pieceCount: pieceCount, infoHash: infoHash, address: inside) == set else {
          throw Violation("an IPv4 address inside an IPv6 one got another allowed-fast set")
        }
      }
    } else if !set.isEmpty {
      throw Violation("an allowed-fast set came for an address of \(address.count) bytes")
    }
    var recent = RecentPieces(), plain: [Int] = []
    var delay = AnswerDelay()
    var now = 0.0
    while !bytes.isEmpty {
      switch bytes.byte() % 3 {
      case 0:
        let piece = Int(bytes.word() % 700)
        recent.insert(piece)
        if plain.last != piece { plain.append(piece) }
        let probe = Int(bytes.word() % 700)
        guard recent.contains(probe) == plain.suffix(RecentPieces.limit).contains(probe) else {
          throw Violation("piece \(probe) was taken for one asked for lately: \(recent.contains(probe))")
        }
      case 1:
        now += Double(bytes.word()) / 100
        delay.record(Double(bitPattern: UInt64(bytes.uint32()) << 32 | UInt64(bytes.uint32())), now: now)
        let seconds: ClosedRange<Double> = 0...120
        guard delay.average.map({ $0.isFinite && seconds.contains($0) }) ?? true, delay.shortest.map({ $0.isFinite && seconds.contains($0) }) ?? true else {
          throw Violation("answers take \(delay.average ?? 0) s, at least \(delay.shortest ?? 0) s")
        }
      default:
        let rate = Double(bitPattern: UInt64(bytes.uint32()) << 32 | UInt64(bytes.uint32()))
        // What a peer says it takes is read as 1 to 2000 (ExtensionHandshake).
        let stated: Int? = bytes.bool() ? 1 + Int(bytes.word() % 2_000) : nil
        let depth = RequestPacing.depth(rate: rate, shortestDelay: delay.shortest, stated: stated, snubbed: bytes.bool())
        guard depth >= 1, depth <= max(min(stated ?? RequestPacing.assumedLimit, RequestPacing.most), 1) else {
          throw Violation("\(depth) requests for a peer that takes \(stated ?? RequestPacing.assumedLimit)")
        }
        let expected = RequestPacing.expectedAnswer(rate: rate, delay: delay, queued: Int(bytes.word()))
        guard !expected.isNaN, expected >= 0 else { throw Violation("an answer was expected in \(expected) s") }
      }
    }
  }

  static var peerWireSeeds: [Data] {
    var wire = Data(FuzzBytes.chunk(DontHaveMessage.encode(piece: 1_234)))
    wire.appendBE(UInt32(1_000))
    wire.append(contentsOf: [0, 10] + [UInt8](repeating: 0xAA, count: 20) + [0, 80, 1, 2, 3])
    for step in 0..<40 { wire.append(contentsOf: [0, 0, UInt8(step % 7), 0, 3]) }
    wire.append(contentsOf: [1, 0, 100, 0x3F, 0xB9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9A, 2, 0x41, 0x30, 0, 0, 0, 0, 0, 0, 1, 0, 250, 0, 0, 0, 16])
    var mapped = Data(FuzzBytes.chunk(Data([0, 0, 0])))
    mapped.appendBE(UInt32(3))
    mapped.append(contentsOf: [0, 64] + [UInt8](repeating: 0x01, count: 20) + [1] + [UInt8](repeating: 0x20, count: 16))
    mapped.append(contentsOf: [1, 0, 1, 0x7F, 0xF0, 0, 0, 0, 0, 0, 0, 2, 0xFF, 0xF0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    return [wire, mapped]
  }
}
