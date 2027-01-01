import Foundation
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The hashes of single blocks (BEP 52): asked for, so that blocks of pieces too large for memory can be passed on one by
/// one, and answered, for every layer of a file's tree. Whoever sends them may send anything.
@Suite("Hashes of blocks", .serialized, .timeLimit(.minutes(3)))
struct BlockHashTests {
  static let pieceLength = 16 << 20
  static let blocksPerPiece = pieceLength / Merkle.blockSize
  /// A file of two pieces, the second one 5 bytes short, that's never written anywhere.
  static let length = 2 * pieceLength - 5

  static func block(_ index: Int) -> Data {
    let size = min(Merkle.blockSize, length - index * Merkle.blockSize)
    var data = Data(repeating: UInt8(truncatingIfNeeded: index &* 13 &+ 1), count: size)
    data[0] = UInt8(truncatingIfNeeded: index >> 8)
    data[1] = UInt8(truncatingIfNeeded: index)
    return data
  }

  static let leaves: [[Data]] = (0..<2).map { piece in (0..<blocksPerPiece).map { Hashing.sha256(block(piece * blocksPerPiece + $0)) } }
  static let pieceHashes = leaves.map { Merkle.root(of: $0, width: blocksPerPiece) }
  static let root = Merkle.root(of: pieceHashes, width: 2, padding: Merkle.zeroSubtreeHash(leafCount: blocksPerPiece))
  static let known = [root: pieceHashes[0] + pieceHashes[1]]

  static func info() throws -> TorrentInfo {
    let raw = Bencode.encode([
      "name": "big.bin", "piece length": .int(pieceLength), "meta version": 2,
      "file tree": ["big.bin": ["": ["length": .int(length), "pieces root": .bytes(root)]]],
    ])
    return try TorrentInfo.parse(rawInfo: raw, pieceLayers: known)
  }

  private static func split(_ data: Data) -> [Data] { stride(from: 0, to: data.count, by: 32).map { Data(data.dropFirst($0).prefix(32)) } }

  /// Answers a request the way a peer with the whole file does.
  private func answer(_ request: HashRequest, _ answers: inout PieceLayerAnswers, info: TorrentInfo) -> Data? {
    var answer = answers.answer(request, info: info, known: Self.known, has: { _ in true })
    if case .read(let pieces) = answer {
      for piece in pieces {
        let kept = answers.keep(Self.leaves[piece], ofPiece: piece, info: info, known: Self.known)
        #expect(kept)
      }
      answer = answers.answer(request, info: info, known: Self.known, has: { _ in true })
    }
    guard case .hashes(let data) = answer else { return nil }
    return data
  }

  @Test func provesBlocksWithWhatPeersSend() throws {
    let info = try Self.info()
    let proofs = BlockProofs()
    var answers = PieceLayerAnswers()
    let checks = try (0..<2).map { try #require(BlockCheck(info: info, piece: $0, pieceHash: Self.pieceHashes[$0])) }
    proofs.track(checks, order: [0, 1])
    #expect(proofs.pieces == [0, 1])
    let all = Bitfield(count: 2, allSet: true)
    let requests = proofs.requests(for: 1, has: all)
    #expect(requests.count == BlockProofs.perPeer)
    #expect(requests.allSatisfy { $0.baseLayer == 0 && $0.length == 512 && $0.proofLayers == 9 && $0.piecesRoot == Self.root })
    // All of it is asked already.
    #expect(proofs.requests(for: 1, has: all).isEmpty)
    #expect(proofs.requests(for: 2, has: all).isEmpty)
    var proven: [Int] = []
    proofs.whenProven { _ in }
    for request in requests {
      let answered = answer(request, &answers, info: info)
      let data = try #require(answered)
      #expect(data.count == (512 + 1) * 32)
      var flipped = data
      flipped[flipped.startIndex + 100] ^= 1
      #expect(proofs.receive(request, flipped) == .wrong)
      #expect(proofs.receive(request, data.dropLast(32)) == .wrong)
      #expect(proofs.receive(request, data + Data(count: 32)) == .wrong)
      #expect(proofs.receive(request, Data()) == .wrong)
      // Answers to questions that weren't asked.
      let changes: [(inout HashRequest) -> Void] = [{ $0.proofLayers += 1 }, { $0.length = 256 }, { $0.index += 1 }, { $0.piecesRoot = Data(count: 32) }, { $0.baseLayer = 1 }]
      for change in changes {
        var other = request
        change(&other)
        #expect(proofs.receive(other, data) == .ignored)
      }
      guard case .proven(let piece) = proofs.receive(request, data) else { Issue.record("Refused a proof"); continue }
      proven.append(piece)
      #expect(proofs.receive(request, data) == .ignored, "took it twice")
    }
    #expect(proven == [0, 0, 1, 1])
    #expect(proofs.isProven(0) && proofs.isProven(1))
    #expect(proofs.check(piece: 0, offset: 700 * Merkle.blockSize, block: Self.block(700)) == .right)
    var wrong = Self.block(700)
    wrong[50] ^= 2
    #expect(proofs.check(piece: 0, offset: 700 * Merkle.blockSize, block: wrong) == .wrong)
    #expect(proofs.check(piece: 1, offset: (Self.blocksPerPiece - 1) * Merkle.blockSize, block: Self.block(2 * Self.blocksPerPiece - 1)) == .right)
    #expect(proofs.check(piece: 7, offset: 0, block: Self.block(0)) == .unknown)
    proofs.forget(0)
    #expect(proofs.check(piece: 0, offset: 0, block: Self.block(0)) == .unknown)
    proofs.reset()
    #expect(proofs.isEmpty)
  }

  /// Someone who doesn't answer, says no, or leaves, isn't waited for.
  @Test func asksSomeoneElse() throws {
    let info = try Self.info()
    let proofs = BlockProofs()
    proofs.track([try #require(BlockCheck(info: info, piece: 0, pieceHash: Self.pieceHashes[0]))], order: [0])
    let all = Bitfield(count: 2, allSet: true), start = ContinuousClock.now
    let first = proofs.requests(for: 1, has: all, now: start)
    #expect(first.count == 2)
    #expect(proofs.requests(for: 2, has: all, now: start + .seconds(1)).isEmpty)
    proofs.refused(first[0], by: 1)
    #expect(proofs.requests(for: 2, has: all, now: start + .seconds(2)) == [first[0]])
    // What it didn't answer in time is asked again, but not what it said no to.
    #expect(proofs.requests(for: 1, has: all, now: start + .seconds(20)) == [first[1]])
    proofs.lost(2)
    #expect(proofs.requests(for: 3, has: all, now: start + .seconds(21)) == [first[0]])
    #expect(proofs.requests(for: 4, has: Bitfield(count: 2), now: start + .seconds(60)).isEmpty, "it doesn't have the piece")
    #expect(proofs.canProve(0, peers: [(key: PeerKey(1), has: all)]))
    proofs.refused(first[1], by: 1)
    #expect(!proofs.canProve(0, peers: [(key: PeerKey(1), has: all)]))
    #expect(!proofs.canProve(0, peers: [(key: PeerKey(5), has: Bitfield(count: 2))]))
    proofs.forgetRefusals()
    #expect(proofs.canProve(0, peers: [(key: PeerKey(1), has: all)]))
    // Right after asking for blocks, their hashes are asked of the same peer.
    let after = proofs.requests(after: [BlockRequest(piece: 0, offset: 600 * Merkle.blockSize, length: Merkle.blockSize)], for: 9, now: start + .seconds(100))
    #expect(after.map(\.index) == [512])

    // Someone who answered wrong isn't waited for, and isn't asked the same again.
    let fresh = BlockProofs()
    fresh.track([try #require(BlockCheck(info: info, piece: 0, pieceHash: Self.pieceHashes[0]))], order: [0])
    let asked = fresh.requests(for: 1, has: all, now: start)
    #expect(fresh.receive(asked[0], Data(count: 32), from: 1) == .wrong)
    #expect(fresh.requests(for: 2, has: all, now: start + .seconds(1)) == [asked[0]])
    #expect(fresh.requests(for: 1, has: all, now: start + .seconds(30)) == [asked[1]])
  }

  /// A piece that leaves the window stays until there are too many, so that what was proven of it isn't asked for again.
  @Test func keepsPiecesThatLeaveTheWindow() throws {
    let info = try Self.info()
    let proofs = BlockProofs()
    let check = try #require(BlockCheck(info: info, piece: 1, pieceHash: Self.pieceHashes[1]))
    proofs.track([check], order: [1])
    proofs.track([], order: [0])
    #expect(proofs.pieces == [1])
    #expect(proofs.tracks(1))
  }

  @Test func answersFromEveryLayer() throws {
    let info = try Self.info()
    var answers = PieceLayerAnswers()
    // The file's tree has 11 layers above its blocks: 10 up to the pieces, and one more to the root.
    for base in 0..<11 {
      let request = HashRequest(piecesRoot: Self.root, baseLayer: base, index: 0, length: 2, proofLayers: 11 - base - 1)
      let answered = answer(request, &answers, info: info)
      let data = try #require(answered, "layer \(base)")
      let hashes = Self.split(data)
      #expect(Merkle.root(from: Array(hashes.prefix(2)), at: 0, uncles: Array(hashes.dropFirst(2))) == Self.root, "layer \(base)")
    }
    // A run of blocks with the hashes up to its piece.
    let run = HashRequest(piecesRoot: Self.root, baseLayer: 0, index: 1024 + 512, length: 512, proofLayers: 9)
    let answered = answer(run, &answers, info: info)
    let hashes = Self.split(try #require(answered))
    #expect(Array(hashes.prefix(512)) == Array(Self.leaves[1][512...]))
    #expect(Merkle.verify(leaves: Array(hashes.prefix(512)), first: 512, uncles: Array(hashes.dropFirst(512)), piece: Self.pieceHashes[1], width: 1024))
  }

  @Test func answersOnlySensibleRequestsForBlocks() throws {
    let info = try Self.info()
    var answers = PieceLayerAnswers()
    let kept = [
      answers.keep(Self.leaves[0], ofPiece: 1, info: info, known: Self.known), answers.keep(Array(Self.leaves[0].dropLast()), ofPiece: 0, info: info, known: Self.known),
      answers.keep(Self.leaves[0], ofPiece: 2, info: info, known: Self.known),
    ]
    #expect(kept == [false, false, false], "they aren't those pieces' own")
    let good = HashRequest(piecesRoot: Self.root, baseLayer: 0, index: 512, length: 512, proofLayers: 9)
    let notHere = answers.answer(good, info: info, known: Self.known, has: { _ in false })
    #expect(notHere == .refused)
    for (base, index, length, proof) in [
      (0, 0, 1, 0), (0, 0, 3, 0), (0, 1, 2, 0), (0, 2048, 2, 0), (0, 0, 2, 11), (0, 0, 2048, 0), (11, 0, 2, 0), (12, 0, 2, 0), (-1, 0, 2, 0),
      (Int(UInt32.max), 0, 2, 0), (0, Int(UInt32.max), 2, 0), (0, 0, Int(UInt32.max), 0), (0, 0, 2, Int(UInt32.max)), (3, 0, 512, 0),
    ] {
      let request = HashRequest(piecesRoot: Self.root, baseLayer: base, index: index, length: length, proofLayers: proof)
      let answer = answers.answer(request, info: info, known: Self.known, has: { _ in true })
      #expect(answer == .refused, "\(request)")
    }
    let stranger = answers.answer(HashRequest(piecesRoot: Data(count: 32), baseLayer: 0, index: 0, length: 2, proofLayers: 0), info: info, known: Self.known, has: { _ in true })
    #expect(stranger == .refused)
  }

  /// Reading for peers has limits: so many requests wait at once, from one peer and from all of them, and only so much is read.
  @Test func limitsWhatWaitsForReading() {
    var answers = PieceLayerAnswers()
    let request = HashRequest(piecesRoot: Self.root, baseLayer: 0, index: 0, length: 512, proofLayers: 9)
    let start = ContinuousClock.now
    let small: (Int) -> Int = { _ in 1 << 20 }
    let waits = [
      answers.wait(request, from: 1, for: [0], sizes: small, now: start), answers.wait(request, from: 1, for: [0], sizes: small, now: start),
      // One peer waits for two at most.
      answers.wait(request, from: 1, for: [0], sizes: small, now: start),
      // A huge piece uses up what may be read for a while.
      answers.wait(request, from: 2, for: [1], sizes: { _ in 256 << 20 }, now: start),
      answers.wait(request, from: 3, for: [2], sizes: small, now: start + .seconds(1)), answers.wait(request, from: 3, for: [2], sizes: small, now: start + .seconds(10)),
    ]
    #expect(waits == [true, true, false, true, false, true])
    #expect(answers.queued == [0, 1, 2])
    let reads = [answers.nextRead(), answers.nextRead()]
    #expect(reads == [0, nil], "one at a time")
    let answered = answers.read(0)
    #expect(answered.count == 4)
    #expect(answers.waiting.isEmpty)
    #expect(answers.queued == [1, 2])
    answers.keepWaiting(request, from: 3)
    answers.lost(3)
    #expect(answers.waiting.isEmpty)
    #expect(answers.queued.isEmpty)
  }

  // MARK: A real seed

  private let workspace = LoopbackTransferTests.Workspace()

  private func seed(_ options: TorrentCreator.Options) async throws -> (TorrentSession, TorrentID, Metainfo) {
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: options)
    let session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    do {
      let id = try await session.add(torrentFile: torrent)
      try await LoopbackTransferTests.waitForCompletion(session, id: id)
      return (session, id, try Metainfo(data: torrent))
    } catch {
      await session.shutdown()
      throw error
    }
  }

  private func connect(to session: TorrentSession, _ hash: Data) async throws -> TCPChannel {
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await session.listeningPort))
    try await channel.open()
    try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: true).encoded())
    _ = try Handshake.decode(try await channel.receive(exactly: 68))
    return channel
  }

  /// The answer to a request, leaving out everything else the seed says.
  private func ask(_ request: HashRequest, on channel: TCPChannel) async throws -> Data? {
    try await channel.send(PeerMessage.hashRequest(request).encoded())
    while true {
      let header = try await channel.receive(exactly: 4)
      let length = Int(header.uint32BE(at: 0))
      guard length <= PeerMessage.maximumLength else { throw ChannelError.protocolViolation("oversized message") }
      switch try PeerMessage.decode(try await channel.receive(exactly: length)) {
      case .hashes(let answered, let hashes) where answered == request: return hashes
      case .hashReject(let refused) where refused == request: return nil
      default: continue
      }
    }
  }

  /// A seed reads the hashes of blocks from disk for whoever asks, at any layer, and turns down what makes no sense.
  @Test func seedsAnswerFromDisk() async throws {
    defer { workspace.cleanup() }
    var options = TorrentCreator.Options()
    options.format = .v2
    options.pieceLength = 64 * 1024
    let (session, _, metainfo) = try await seed(options)
    defer { Task { await session.shutdown() } }
    let file = try #require(metainfo.info.files.first { $0.name == "a.raw" })
    let root = try #require(file.piecesRoot)
    // 700,000 bytes in pieces of 4 blocks: 11 pieces, 16 in the tree, so 6 layers above the blocks.
    let channel = try await connect(to: session, metainfo.info.infoHashes.wire)
    defer { channel.close() }
    for (base, index, length) in [(0, 4, 4), (0, 40, 4), (1, 0, 2), (2, 8, 8), (3, 0, 4)] {
      let request = HashRequest(piecesRoot: root, baseLayer: base, index: index, length: length, proofLayers: 6 - base - 1)
      let hashes = Self.split(try #require(try await ask(request, on: channel), "\(request)"))
      #expect(hashes.count == length + max(6 - base - length.trailingZeroBitCount, 0), "\(request)")
      #expect(Merkle.root(from: Array(hashes.prefix(length)), at: index, uncles: Array(hashes.dropFirst(length))) == root, "\(request)")
    }
    for request in [
      HashRequest(piecesRoot: root, baseLayer: 0, index: 0, length: 1024, proofLayers: 5), HashRequest(piecesRoot: root, baseLayer: 0, index: 999_996, length: 4, proofLayers: 5),
      HashRequest(piecesRoot: Data(count: 32), baseLayer: 0, index: 0, length: 4, proofLayers: 5), HashRequest(piecesRoot: root, baseLayer: 0, index: 0, length: 4, proofLayers: 6),
      HashRequest(piecesRoot: root, baseLayer: 6, index: 0, length: 2, proofLayers: 0),
    ] {
      #expect(try await ask(request, on: channel) == nil, "\(request)")
    }
    channel.close()
    await session.shutdown()
  }
}
