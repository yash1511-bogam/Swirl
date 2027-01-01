import Foundation
import Network
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Peers can send whatever they like.
@Suite("Hostile peers", .serialized, .timeLimit(.minutes(3)))
struct HostilePeerTests {
  private let workspace = LoopbackTransferTests.Workspace()

  /// A peer that's played by the test.
  private func connect(to session: TorrentSession, _ hash: Data) async throws -> (TCPChannel, Handshake) {
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await session.listeningPort))
    do {
      try await channel.open()
      try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: true).encoded())
      let theirs = try Handshake.decode(try await channel.receive(exactly: 68))
      return (channel, theirs)
    } catch {
      channel.close()
      throw error
    }
  }

  private func seed(_ options: TorrentCreator.Options = .init()) async throws -> (TorrentSession, TorrentID, Metainfo) {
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

  /// One such message used to end the app.
  @Test(arguments: [Int.max, Int.max / 16384 + 1, 1 << 50, 100_000, -1, Int.min]) func survivesRequestsForMetadata(piece: Int) async throws {
    defer { workspace.cleanup() }
    let (session, id, metainfo) = try await seed()
    defer { Task { await session.shutdown() } }
    let (channel, _) = try await connect(to: session, metainfo.info.infoHashes.wire)
    defer { channel.close() }
    try await channel.send(PeerMessage.extended(id: 0, payload: Data("d1:md11:ut_metadatai3eee".utf8)).encoded())
    try await channel.send(PeerMessage.extended(id: 2, payload: Data("d8:msg_typei0e5:piecei\(piece)ee".utf8)).encoded())
    try await channel.send(PeerMessage.extended(id: 1, payload: Data("d8:msg_typei0e5:piecei\(piece)ee".utf8)).encoded())
    try await Task.sleep(for: .milliseconds(300))
    #expect(await session.details(for: id) != nil)
    channel.close()
    await session.shutdown()
  }

  /// Someone who asks for a lot and never reads it can't make the app keep it all in memory.
  @Test func waitsForPeersToTakeWhatTheyAskFor() async throws {
    let (near, far) = try await Self.pair()
    let outbox = PeerOutbox(transport: PeerTransport(channel: near))
    defer {
      outbox.close()
      far.close()
    }
    let block = PeerMessage.piece(index: 0, begin: 0, block: Data(count: 16384))
    let feeding = Task {
      var count = 0
      while await outbox.waitForRoom(), !Task.isCancelled {
        outbox.send(block)
        count += 1
      }
      return count
    }
    try await Task.sleep(for: .seconds(1))
    #expect(outbox.queued < PeerOutbox.comfortable + 2 * 16384)
    // Small messages don't wait, so the connection ends when far too many of them pile up.
    for _ in 0..<600 { outbox.send(block) }
    try await Task.sleep(for: .milliseconds(300))
    outbox.close()
    #expect(await feeding.value < 2000)
    #expect(await outbox.waitForRoom() == false)
    far.close()
  }

  /// Two ends of a connection over the loopback interface. MemoryTests use it too.
  static func pair() async throws -> (TCPChannel, TCPChannel) {
    let listener = try NWListener(using: .tcp)
    let (accepted, connections) = AsyncStream<TCPChannel>.makeStream()
    let (ready, state) = AsyncStream<Void>.makeStream()
    listener.newConnectionHandler = { connections.yield(TCPChannel(accepted: $0)) }
    listener.stateUpdateHandler = { if $0 == .ready { state.yield() } }
    listener.start(queue: .global())
    defer { listener.cancel() }
    for await _ in ready { break }
    let far = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: try #require(listener.port?.rawValue)))
    try await far.open()
    for await near in accepted {
      do {
        try await near.open()
      } catch {
        near.close()
        far.close()
        throw error
      }
      return (near, far)
    }
    throw CancellationError()
  }

  @Test func limitsConnectionsOfOneComputer() {
    let doorway = Doorway()
    #expect((0..<20).count { _ in doorway.enter("1.2.3.4") } == Doorway.fromOneHost)
    #expect(doorway.enter("1.2.3.5"))
    doorway.leave("1.2.3.4")
    #expect(doorway.enter("1.2.3.4"))
    #expect(!doorway.enter("1.2.3.4"))
    #expect((0..<200).count { doorway.enter("10.0.0.\($0)") } == Doorway.total - Doorway.fromOneHost - 1)
  }

  // MARK: Hashes

  /// Its metadata comes from a link, so the hashes of the pieces have to come from peers too.
  @Test func checksV2TorrentsFromLinks() async throws {
    defer { workspace.cleanup() }
    var options = TorrentCreator.Options()
    options.format = .v2
    options.pieceLength = 16 * 1024
    let (seeder, id, metainfo) = try await seed(options)
    defer { Task { await seeder.shutdown() } }
    let leecher = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await leecher.shutdown() } }
    await leecher.start()
    #expect(try await leecher.add(magnet: MagnetLink.magnetURI(for: metainfo.info, trackers: [])) == id)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    try await LoopbackTransferTests.waitForCompletion(leecher, id: id)
    try LoopbackTransferTests.assertIdentical(
      workspace.seedDirectory.appending(path: "Holiday Album"), workspace.leechDirectory.appending(path: "Holiday Album"))
    // They're kept, so it can be checked and shared after opening the app again.
    await leecher.shutdown()
    let again = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await again.shutdown() } }
    await again.start()
    await again.recheck([id])
    try await LoopbackTransferTests.waitForCompletion(again, id: id)
    await again.shutdown()
    await seeder.shutdown()
  }

  @Test(arguments: [(2, 2), (3, 4), (21, 32), (512, 512), (513, 1024), (3000, 4096)]) func provesHashes(pieces: Int, width: Int) {
    let pieceLength = 65536
    let hashes = (0..<pieces).map { Hashing.sha256(Data("\($0)".utf8)) }
    let layer = hashes.reduce(into: Data()) { $0 += $1 }
    let root = Merkle.root(of: hashes, width: Merkle.nextPowerOfTwo(pieces), padding: Merkle.zeroSubtreeHash(leafCount: 4))
    var requests = PieceLayerRequests([(root, pieces)], pieceLength: pieceLength), answers = PieceLayerAnswers()
    #expect(requests.missing.count == (pieces + min(width, 512) - 1) / min(width, 512))
    var found: [Int: [Data]] = [:]
    while !requests.missing.isEmpty {
      let next = requests.next(for: 1, except: [])
      #expect(!next.isEmpty)
      for request in next {
        guard let answer = answers.hashes(for: request, in: [root: layer], pieceLength: pieceLength) else { Issue.record("No answer"); return }
        var wrong = answer
        wrong[wrong.count / 2] ^= 1
        guard case .wrong = requests.receive(request, wrong) else { Issue.record("Accepted a wrong hash"); return }
        guard case .wrong = requests.receive(request, answer.dropLast(32)) else { Issue.record("Accepted too few hashes"); return }
        guard case .hashes(let hashes, let part) = requests.receive(request, answer) else { Issue.record("Refused hashes"); return }
        found[part.index] = hashes
        guard case .ignored = requests.receive(request, answer) else { Issue.record("Took it twice"); return }
      }
    }
    #expect(found.keys.sorted().flatMap { found[$0]! } == hashes)
    #expect(requests.complete == [root: layer])
  }

  @Test func answersOnlySensibleRequestsForHashes() {
    let root = Merkle.root(of: [Data(count: 32), Data(count: 32)], width: 2)
    let known = [root: Data(count: 64)]
    var answers = PieceLayerAnswers()
    for (base, index, length, proof) in [(0, 0, 2, 0), (Int(UInt32.max), 0, 2, 0), (2, 2, 2, 0), (2, 1, 2, 0), (2, 0, 0, 0), (2, 0, 3, 0), (2, 0, 8192, 0),
      (2, Int(UInt32.max) - 1, 2, 0), (2, 0, 2, Int(UInt32.max))] {
      let request = HashRequest(piecesRoot: root, baseLayer: base, index: index, length: length, proofLayers: proof)
      #expect(answers.hashes(for: request, in: known, pieceLength: 65536) == nil, "\(request)")
    }
    #expect(answers.hashes(for: HashRequest(piecesRoot: root, baseLayer: 2, index: 0, length: 2, proofLayers: 0), in: known, pieceLength: 65536) == Data(count: 64))
    #expect(answers.hashes(for: HashRequest(piecesRoot: Data(count: 32), baseLayer: 2, index: 0, length: 2, proofLayers: 0), in: known, pieceLength: 65536) == nil)
  }

  // MARK: Player

  /// Only someone who was given an address can use it, and no web page.
  @Test func keepsStrangersFromThePlayer() async throws {
    defer { workspace.cleanup() }
    let (session, id, _) = try await seed()
    defer { Task { await session.shutdown() } }
    let index = try #require(await session.details(for: id)?.files.first { $0.length > 1000 }?.index)
    let url = try #require(await session.streamURL(for: id, file: index))
    func status(_ url: URL, method: String = "GET", host: String? = nil) async throws -> Int? {
      let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: UInt16(url.port!)))
      defer { channel.close() }
      try await channel.open()
      try await channel.send(Data("\(method) \(url.path(percentEncoded: true)) HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(url.port!)")\r\nRange: bytes=0-9\r\n\r\n".utf8))
      let answer = String(decoding: try await channel.receive(exactly: 12), as: UTF8.self)
      channel.close()
      return Int(answer.suffix(3))
    }
    #expect(try await status(url) == 206)
    #expect(try await status(url, method: "HEAD") == 206)
    #expect(try await status(url, host: "evil.example:\(url.port!)") == 404)
    #expect(try await status(url, host: "127.0.0.1.evil.example") == 404)
    #expect(try await status(url, method: "POST") == 404)
    #expect(try await status(URL(string: "http://127.0.0.1:\(url.port!)/\(id.rawValue)/\(index)/x")!) == 404)
    #expect(try await status(URL(string: "http://127.0.0.1:\(url.port!)/\(String(repeating: "0", count: 32))/\(id.rawValue)/\(index)/x")!) == 404)
    await session.shutdown()
  }
}
