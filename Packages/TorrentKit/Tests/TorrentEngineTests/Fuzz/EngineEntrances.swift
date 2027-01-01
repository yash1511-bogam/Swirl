import Foundation
@testable import TorrentCore
@testable import TorrentEngine

/// TorrentEngine's entrances for the attack tests. Packages/TorrentKit/Fuzz links the files of this folder, and
/// FuzzRegressionTests replays what once broke one of them, so both run the same code.
///
/// Each takes any bytes. What it can't read is refused, which is fine. What it reads has to hold together, and a thrown
/// `Violation` says where it doesn't: that's a finding, like a crash. Exchanges talk to a peer, a server or a session on
/// this Mac, only over the loopback interface, and end by themselves in a few seconds whatever the input says.
enum EngineFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)
  /// `isolated` says that nothing but the input's own work runs meanwhile, so that its coverage means something.
  typealias Exchange = (name: String, maxLength: Int, isolated: Bool, seeds: @Sendable () -> [Data], run: @Sendable (Data) async throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("peer-message", 1 << 16, { peerMessageSeeds }, { try peerMessage($0) }),
    ("peer-extension", 1 << 16, { extensionSeeds }, { try peerExtension($0) }),
    ("peer-hashes", 1 << 14, { hashSeeds }, { try peerHashes($0) }),
    ("udp-sort", 1 << 13, { sortSeeds }, { try udpSort($0) }),
    ("bridge-arguments", 1 << 14, { bridgeSeeds }, { try bridgeArguments($0) }),
    ("feed", 1 << 18, { feedSeeds }, { try feed($0) }),
    ("opml", 1 << 18, { opmlSeeds }, { try opml($0) }),
    ("pickle", 1 << 18, { pickleSeeds }, { try pickle($0) }),
    ("router", 1 << 16, { routerSeeds }, { try router($0) }),
    ("tracker-http-answer", 1 << 16, { httpAnswerSeeds }, { try httpAnswer($0) }),
    ("montgomery", 1 << 9, { montgomerySeeds }, { try montgomery($0) }),
    ("utp-packet", 1 << 13, { utpPacketSeeds }, { try utpPacket($0) }),
    ("utp-connection", 1 << 14, { utpConnectionSeeds }, { try utpConnection($0) }),
    ("krpc", 1 << 12, { krpcSeeds }, { try krpc($0) }),
    ("holepunch", 1 << 12, { holepunchSeeds }, { try holepunch($0) }),
    ("peer-wire", 1 << 13, { peerWireSeeds }, { try peerWire($0) }),
    ("upnp", 1 << 16, { upnpSeeds }, { try upnp($0) }),
    ("pcp", 1 << 11, { pcpSeeds }, { try pcp($0) }),
    ("blocklist", 1 << 16, { blocklistSeeds }, { try blocklist($0) }),
    ("watched-file", 1 << 17, { watchedSeeds }, { try watchedFile($0) }),
    ("client-import", 1 << 17, { importSeeds }, { try clientImport($0) }),
    ("backup", 1 << 16, { backupSeeds }, { try backup($0) }),
    ("feed-rule", 1 << 15, { ruleSeeds }, { try feedRule($0) }),
    ("web-seed", 1 << 16, { webSeedSeeds }, { try webSeed($0) }),
    ("diagnostics", 1 << 8, { diagnosticsSeeds }, { try diagnostics($0) }),
    ("unpack", 1 << 17, { unpackSeeds }, { try unpack($0) }),
    ("local-discovery-message", 1 << 12, { discoveryMessageSeeds }, { try localDiscoveryMessage($0) }),
  ]

  static let exchanges: [Exchange] = [
    ("mse", 1 << 13, true, { mseSeeds }, { try await mse($0) }),
    ("tracker-http", 1 << 16, false, { httpTrackerSeeds }, { try await httpTracker($0) }),
    ("tracker-udp", 1 << 13, false, { udpTrackerSeeds }, { try await udpTracker($0) }),
    ("dht", 1 << 13, false, { dhtSeeds }, { try await dht($0) }),
    ("local-discovery", 1 << 11, false, { discoverySeeds }, { try await localDiscovery($0) }),
    ("library", 1 << 16, false, { librarySeeds }, { try await library($0) }),
    ("stream-request", 1 << 14, false, { streamSeeds }, { try await streamRequest($0) }),
    ("peer-sequence", 1 << 13, false, { sequenceSeeds }, { try await peerSequence($0) }),
  ]

  /// Shuts down what the exchanges keep between inputs. Only tests need it: the fuzzer runs until it's ended.
  static func finish() async { await FuzzLab.shared.shutdown() }

  typealias Bytes = FuzzBytes

  // MARK: Peer messages

  /// A message's body, as it arrives after its length, and the same bytes as a handshake and as a bitfield.
  static func peerMessage(_ input: Data) throws {
    if let message = try? PeerMessage.decode(input) {
      let written = message.encoded()
      guard written.count >= 4, Int(written.uint32BE(at: 0)) == written.count - 4 else { throw Violation("a message's length doesn't fit it") }
      guard let again = try? PeerMessage.decode(Data(written.dropFirst(4))), again == message else {
        throw Violation("a message changed on its way through writing and reading: \(message)")
      }
    }
    if input.count >= Handshake.length, let handshake = try? Handshake.decode(Data(input.prefix(Handshake.length))) {
      guard handshake.encoded() == input.prefix(Handshake.length) else { throw Violation("a handshake doesn't write back the same") }
      _ = (handshake.supportsExtensionProtocol, handshake.supportsFastExtension, handshake.supportsDHT, handshake.supportsV2)
      _ = PeerIdentity.clientName(for: handshake.peerID)
    }
    // A bitfield is only taken for the number of pieces it was made for.
    let count = input.count * 8 - Int(input.last ?? 0) % 8
    if count >= 0, let bits = Bitfield(bytes: input, count: count) {
      guard bits.bytes == input, bits.setCount <= count, bits.setIndices.count == bits.setCount, bits.setIndices.allSatisfy({ $0 < count }) else {
        throw Violation("a bitfield doesn't add up")
      }
    }
  }

  /// The extension protocol (BEP 10): its handshake, metadata exchange (BEP 9), peer exchange (BEP 11), and the compact
  /// addresses inside them (BEP 23, BEP 7, BEP 5).
  static func peerExtension(_ input: Data) throws {
    guard let kind = input.first else { return }
    let payload = Data(input.dropFirst())
    switch kind % 5 {
    case 0:
      guard let handshake = try? ExtensionHandshake(payload: payload) else { return }
      guard handshake.metadataSize.map({ $0 > 0 && $0 < 64 << 20 }) ?? true, handshake.listenPort != 0,
        handshake.requestQueueLength.map({ (1...2000).contains($0) }) ?? true, handshake.messageIDs.values.allSatisfy({ $0 > 0 })
      else { throw Violation("an extension handshake was taken with values out of range") }
      guard (try? ExtensionHandshake(payload: handshake.encoded())) == handshake else { throw Violation("an extension handshake doesn't read back the same") }
    case 1:
      guard let message = try? MetadataMessage(payload: payload) else { return }
      guard (try? MetadataMessage(payload: message.encoded())) == message else { throw Violation("a metadata message doesn't read back the same") }
    case 2:
      guard let message = try? PEXMessage(payload: payload) else { return }
      guard message.added.count <= 200 else { throw Violation("peer exchange took \(message.added.count) peers at once") }
      guard let again = try? PEXMessage(payload: message.encoded()), again.added.count <= 100 else { throw Violation("peer exchange doesn't read back what it writes") }
    case 3:
      for address in PeerAddress.parseCompact(payload) + PeerAddress.parseCompact6(payload) {
        guard let compact = address.compact else { throw Violation("\(address) has no compact form") }
        let again = address.isIPv6 ? PeerAddress.parseCompact6(compact) : PeerAddress.parseCompact(compact)
        guard again == [address] else { throw Violation("\(address) doesn't read back the same") }
        _ = (address.isValidPeer, address.isLocalNetwork, PeerAddress.numericHost(address.host))
      }
    default:
      for node in DHTNode.parseNodes(payload) {
        guard node.id.count == 20, node.address.isValidPeer else { throw Violation("a DHT node was taken that can't be one") }
      }
    }
  }

  // MARK: Hashes

  /// v2 hashes that peers send or ask for (BEP 52): piece layers for torrents from links, and the hashes of single blocks
  /// of pieces that go on block by block. Everything that's taken has to be the truth, which is known here.
  static func peerHashes(_ input: Data) throws {
    let fixture = HashFixture.shared
    var bytes = Bytes(input)
    var requests = PieceLayerRequests(fixture.bare) ?? PieceLayerRequests([], pieceLength: fixture.info.pieceLength)
    var answers = PieceLayerAnswers()
    let proofs = BlockProofs()
    var checks: [Int: BlockCheck] = [:]
    while !bytes.isEmpty {
      switch bytes.byte() % 6 {
      case 0:
        // An answer for the piece layer, true or damaged, to a request that was asked or made up.
        var request = requests.next(for: 1, except: [], now: .now).first ?? fixture.request(&bytes)
        if bytes.bool() { request = fixture.change(request, &bytes) }
        var data = answers.hashes(for: request, in: fixture.layers, pieceLength: fixture.info.pieceLength) ?? bytes.chunk()
        fixture.damage(&data, &bytes)
        if case .hashes(let hashes, let part) = requests.receive(request, data) {
          guard let layer = fixture.layers[part.root] else { throw Violation("hashes were taken for a file that has none") }
          let truth = (0..<hashes.count).map { Data(layer.dropFirst((part.index + $0) * 32).prefix(32)) }
          guard hashes == truth else { throw Violation("hashes that aren't the piece layer's were taken") }
        }
      case 1:
        // A peer asks, for any layer, and this answers from the layers and from what's on disk.
        let request = fixture.request(&bytes)
        let has = bytes.byte()
        let answer = answers.answer(request, info: fixture.info, known: fixture.layers) { has & 1 == 1 || $0 % 2 == 0 }
        switch answer {
        case .read(let pieces):
          for piece in pieces.prefix(8) {
            guard piece >= 0, piece < fixture.info.pieceCount else { throw Violation("asked to read piece \(piece)") }
            guard answers.keep(fixture.blockHashes(piece), ofPiece: piece, info: fixture.info, known: fixture.layers) else {
              throw Violation("the true hashes of piece \(piece)'s blocks weren't kept")
            }
          }
          if case .hashes(let data) = answers.answer(request, info: fixture.info, known: fixture.layers, has: { _ in true }), data.count % 32 != 0 {
            throw Violation("an answer of \(data.count) bytes")
          }
        case .hashes(let data): guard data.count % 32 == 0, !data.isEmpty else { throw Violation("an answer of \(data.count) bytes") }
        case .refused: break
        }
      case 2:
        // Hashes of blocks that don't lead to the piece's hash are never kept.
        let piece = bytes.number(below: fixture.info.pieceCount)
        var hashes = fixture.blockHashes(piece)
        if !hashes.isEmpty, !bytes.bool() { hashes[bytes.number(below: hashes.count)] = bytes.bytes(32) }
        let isTrue = hashes == fixture.blockHashes(piece)
        if answers.keep(hashes, ofPiece: piece, info: fixture.info, known: fixture.layers) != isTrue {
          throw Violation(isTrue ? "the true hashes of a piece's blocks weren't kept" : "wrong hashes of a piece's blocks were kept")
        }
      case 3:
        // A run of blocks' hashes, true or damaged, for checking blocks one at a time.
        let piece = bytes.number(below: fixture.info.pieceCount)
        guard var check = checks[piece] ?? fixture.pieceHash(piece).flatMap({ BlockCheck(info: fixture.info, piece: piece, pieceHash: $0) }) else { break }
        let first = check.missingRuns.first ?? 0
        var data = fixture.blockAnswer(piece, first: first, run: check.run, uncles: check.unclesPerRun)
        fixture.damage(&data, &bytes)
        let all = stride(from: 0, to: data.count, by: 32).map { Data(data.dropFirst($0).prefix(32)) }
        let accepted = check.add(Array(all.prefix(check.run)), first: first, uncles: Array(all.dropFirst(check.run)))
        if accepted, data != fixture.blockAnswer(piece, first: first, run: check.run, uncles: check.unclesPerRun) {
          throw Violation("damaged hashes of blocks were taken")
        }
        checks[piece] = check
        try fixture.checkBlocks(check, &bytes)
      case 4:
        // The same through the engine's record of what was asked of whom.
        let piece = bytes.number(below: fixture.info.pieceCount)
        guard let hash = fixture.pieceHash(piece), let check = BlockCheck(info: fixture.info, piece: piece, pieceHash: hash) else { break }
        proofs.track([check], order: [piece])
        let have = Bitfield(count: fixture.info.pieceCount, allSet: true)
        for request in proofs.requests(for: 1, has: have).prefix(2) {
          let first = request.index - check.place.firstBlock
          guard request.piecesRoot == check.place.root, first >= 0, first < check.place.width else { continue }
          var data = fixture.blockAnswer(piece, first: first, run: request.length, uncles: check.unclesPerRun)
          fixture.damage(&data, &bytes)
          _ = proofs.receive(bytes.bool() ? request : fixture.change(request, &bytes), data)
        }
        let offset = bytes.number(below: 2) * Merkle.blockSize
        let block = fixture.block(piece, offset: offset)
        if !block.isEmpty, proofs.check(piece: piece, offset: offset, block: block) == .wrong { throw Violation("a true block of piece \(piece) was called wrong") }
      default:
        _ = Merkle.verify(
          leaves: (0..<(1 << bytes.number(below: 4))).map { _ in bytes.bytes(32) }, first: Int(bytes.word()), uncles: (0..<bytes.number(below: 6)).map { _ in bytes.bytes(32) },
          piece: bytes.bytes(32), width: 1 << bytes.number(below: 12))
      }
    }
  }

  // MARK: UDP sorting

  /// What the shared UDP socket of the listening port takes each datagram for.
  static func udpSort(_ input: Data) throws {
    switch DatagramSorter.kind(of: input) {
    case .tracker(let action, let transaction):
      guard input.count >= 8, input.first == 0, action <= 3, action == input.uint32BE(at: 0), transaction == input.uint32BE(at: 4) else {
        throw Violation("a datagram was taken for a tracker's answer")
      }
    case .utp(let type, let connectionID):
      guard input.count >= 20, let first = input.first, first & 0x0F == 1, type == first >> 4, type <= 4, connectionID == input.uint16BE(at: 2) else {
        throw Violation("a datagram was taken for uTP")
      }
    case .dht:
      guard input.first == UInt8(ascii: "d"), input.last == UInt8(ascii: "e") else { throw Violation("a datagram was taken for the DHT") }
    case .unknown: break
    }
  }

  // MARK: Seeds

  private static var peerMessageSeeds: [Data] {
    let request = BlockRequest(piece: 1, offset: 16_384, length: 16_384)
    let hashes = HashRequest(piecesRoot: Data(count: 32), baseLayer: 1, index: 0, length: 2, proofLayers: 3)
    let messages: [PeerMessage] = [
      .keepAlive, .choke, .unchoke, .interested, .notInterested, .have(7), .bitfield(Data([0xFF, 0x80])), .request(request),
      .piece(index: 1, begin: 0, block: Data(repeating: 7, count: 64)), .cancel(request), .port(6881), .suggest(3), .haveAll, .haveNone,
      .reject(request), .allowedFast(2), .extended(id: 0, payload: Data("d1:md11:ut_metadatai1eee".utf8)), .hashRequest(hashes),
      .hashes(hashes, hashes: Data(count: 96)), .hashReject(hashes), .unknown(id: 99),
    ]
    let handshake = Handshake.ours(infoHash: Data(repeating: 0xAB, count: 20), peerID: Data("-qB5020-abcdefghijkl".utf8), supportsV2: true)
    return messages.map { Data($0.encoded().dropFirst(4)) } + [handshake.encoded() + Data([1, 2, 3])]
  }

  private static var extensionSeeds: [Data] {
    let ours = ExtensionHandshake.ours(metadataSize: 31_235, listenPort: 6881, pexEnabled: true, uploadOnly: false).encoded()
    let peers = [PeerAddress(host: "203.0.113.5", port: 6881), PeerAddress(host: "2001:db8::7", port: 51413)]
    return [
      Data([0]) + ours,
      Data([0]) + Data("d1:md11:ut_metadatai3e6:ut_pexi0e7:unknowni300ee13:metadata_sizei-1e1:pi0e4:reqqi99999e6:yourip4:\u{7F}\0\0\u{1}e".utf8),
      Data([1]) + MetadataMessage.request(piece: 0).encoded(), Data([1]) + MetadataMessage.data(piece: 1, totalSize: 20_000, payload: Data(count: 100)).encoded(),
      Data([1]) + MetadataMessage.reject(piece: 2).encoded(), Data([1]) + Data("d8:msg_typei7e5:piecei0ee".utf8),
      Data([2]) + PEXMessage(added: peers, dropped: [peers[0]]).encoded(), Data([3]) + (peers.compactMap(\.compact).reduce(Data(), +)),
      Data([4]) + Data(repeating: 0x11, count: 20) + (peers[0].compact ?? Data()),
    ]
  }

  private static var sortSeeds: [Data] {
    var tracker = Data()
    tracker.appendBE(UInt32(1))
    tracker.appendBE(UInt32(0xDEAD_BEEF))
    tracker.append(Data(count: 12))
    var utp = Data([0x41, 0x01])
    utp.appendBE(UInt16(4242))
    utp.append(Data(count: 16))
    return [tracker, utp, Data("d1:t2:aa1:y1:qe".utf8), Data([0x21]), Data()]
  }
}
