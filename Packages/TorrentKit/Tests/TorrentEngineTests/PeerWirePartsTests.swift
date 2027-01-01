import Foundation
import Network
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// The smaller parts of the protocol, with peers that the test plays: allowed-fast pieces and suggestions (BEP 6), the
/// limit a peer states (BEP 10), lt_donthave (BEP 54), finding who sent wrong data, files that several torrents have
/// (BEP 38) and links to part of a torrent (BEP 53).
@Suite("Peer wire parts", .serialized, .timeLimit(.minutes(3)))
struct PeerWirePartsTests {
  private let workspace = LoopbackTransferTests.Workspace()

  // MARK: Pacing and bookkeeping

  @Test func pacesRequestsByDelayAndSpeed() {
    // Before anything is known, a few to start with; a snubbed peer gets one at a time.
    #expect(RequestPacing.depth(rate: 0, shortestDelay: nil, stated: nil, snubbed: false) == RequestPacing.starting)
    #expect(RequestPacing.depth(rate: 5_000_000, shortestDelay: 0.05, stated: nil, snubbed: true) == 1)
    // A peer that's near gets less time's worth than one that's far, at the same speed.
    #expect(RequestPacing.depth(rate: 1_000_000, shortestDelay: 0.005, stated: nil, snubbed: false) == 64)
    #expect(RequestPacing.depth(rate: 1_000_000, shortestDelay: 1, stated: nil, snubbed: false) == 155)
    // What a peer says it takes is never exceeded, nor what BEP 10 says to assume, nor Swirl's own most.
    #expect(RequestPacing.depth(rate: 50_000_000, shortestDelay: 0.01, stated: 2, snubbed: false) == 2)
    #expect(RequestPacing.depth(rate: 50_000_000, shortestDelay: 0.01, stated: nil, snubbed: false) == RequestPacing.assumedLimit)
    #expect(RequestPacing.depth(rate: 50_000_000, shortestDelay: 0.01, stated: 2000, snubbed: false) == RequestPacing.most)
    #expect(RequestPacing.depth(rate: .infinity, shortestDelay: 0.01, stated: 9, snubbed: false) == RequestPacing.fewest)
    var delay = AnswerDelay()
    let samples: [(Double, Double)] = [(0.4, 0), (0.1, 1), (0.3, 2), (-1, 3), (.nan, 4)]
    for (sample, at) in samples { delay.record(sample, now: at) }
    #expect(delay.shortest == 0.1)
    #expect(delay.average.map { $0 > 0.1 && $0 < 0.4 } == true)
    // The least of a minute ago is forgotten.
    delay.record(0.5, now: 40)
    delay.record(0.6, now: 80)
    #expect(delay.shortest == 0.5)
    #expect(RequestPacing.expectedAnswer(rate: 16_384, delay: delay, queued: 3) == 3.5)
  }

  @Test func remembersWhatWasAskedForLately() {
    var recent = RecentPieces()
    for piece in 0..<(RecentPieces.limit + 88) {
      recent.insert(piece)
      recent.insert(piece)
    }
    #expect(!recent.contains(0) && !recent.contains(87))
    #expect(recent.contains(88) && recent.contains(RecentPieces.limit + 87))
    #expect(DontHaveMessage.decode(DontHaveMessage.encode(piece: 77)) == 77)
    for wrong in [Data(), Data(count: 3), Data(count: 5), Data(count: 8)] { #expect(DontHaveMessage.decode(wrong) == nil) }
  }

  @Test func findsWhoSentWrongBlocks() {
    let honest = BadDataLedger.Sender(key: 1, host: "10.0.0.1"), liar = BadDataLedger.Sender(key: 2, host: "10.0.0.2")
    let good = (0..<3).map { Hashing.sha1(Data([UInt8($0)])) }
    var ledger = BadDataLedger()
    ledger.keep(BadDataLedger.FailedCopy(hashes: [good[0], Data(count: 20), good[2]], senders: [honest, liar, nil]), of: 7)
    #expect(ledger.hasCopies(of: 7))
    let (wrong, right) = ledger.passed(7, good: good)
    #expect(wrong == [liar] && right == [honest])
    #expect(!ledger.hasCopies(of: 7))
    // Nobody is blamed for a copy that doesn't fit, and only so much is kept.
    ledger.keep(BadDataLedger.FailedCopy(hashes: [good[0]], senders: [liar, honest]), of: 1)
    #expect(!ledger.hasCopies(of: 1))
    for piece in 0..<(BadDataLedger.maximumPieces + 6) { ledger.keep(BadDataLedger.FailedCopy(hashes: good, senders: [liar, liar, liar]), of: piece) }
    #expect(!ledger.hasCopies(of: 5) && ledger.hasCopies(of: 6) && ledger.copies.count == BadDataLedger.maximumPieces)
    #expect(BadDataLedger.onlySender(of: [liar, liar]) == liar.host)
    #expect(BadDataLedger.onlySender(of: [liar, nil]) == nil && BadDataLedger.onlySender(of: [liar, honest]) == nil)
    #expect(BadDataLedger.onlySender(of: []) == nil)
  }

  // MARK: Allowed fast, suggestions and the stated limit (BEP 6, BEP 10)

  /// A peer that's starting may have the pieces of its set while it's choked, and nothing else.
  @Test func seedOffersAllowedFastAndWithdrawsPieces() async throws {
    defer { workspace.cleanup() }
    let pieceLength = 16 * 1024
    let (data, torrent, metainfo) = try singleFile(pieces: 40, pieceLength: pieceLength)
    let seed = workspace.session("seed", directory: workspace.root.appending(path: "content"), encryption: .disabled)
    defer { Task { await seed.shutdown() } }
    await seed.start()
    let id = try await seed.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seed, id: id)
    let hash = metainfo.info.infoHashes.wire
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await seed.listeningPort))
    defer { channel.close() }
    try await channel.open()
    try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: false).encoded())
    _ = try Handshake.decode(try await channel.receive(exactly: 68))
    let peer = PlayedPeer(channel)
    defer { peer.channel.close() }
    try await peer.send(.extended(id: 0, payload: Data("d1:md11:lt_donthavei9eee".utf8)))
    try await peer.send(.haveNone)
    let expected = Set(AllowedFast.pieces(pieceCount: metainfo.info.pieceCount, infoHash: hash, address: [127, 0, 0, 1]))
    #expect(expected.count == AllowedFast.count)
    #expect(await peer.waitFor { Self.allowed(in: $0) == expected })
    let last = metainfo.info.pieceCount - 1
    let fast = try #require(expected.filter { $0 != last }.min())
    let others = (0..<last).filter { !expected.contains($0) }
    let refused = BlockRequest(piece: try #require(others.first), offset: 0, length: pieceLength)
    let given = BlockRequest(piece: fast, offset: 0, length: pieceLength)
    try await peer.send(.request(given))
    try await peer.send(.request(refused))
    #expect(await peer.waitFor { $0.contains(.piece(index: fast, begin: 0, block: Self.block(given, data, pieceLength))) && $0.contains(.reject(refused)) })
    // It stops offering a piece and says so (BEP 54); asked for it anyway, it refuses.
    let gone = try #require(others.dropFirst().first)
    await seed.withdrawPieces([gone], of: id)
    #expect(await peer.waitFor { $0.contains(.extended(id: 9, payload: DontHaveMessage.encode(piece: gone))) })
    try await peer.send(.interested)
    #expect(await peer.waitFor { $0.contains(.unchoke) })
    let asking = BlockRequest(piece: gone, offset: 0, length: pieceLength)
    try await peer.send(.request(asking))
    #expect(await peer.waitFor { $0.contains(.reject(asking)) })
    await seed.offerPieces([gone], of: id)
    #expect(await peer.waitFor { $0.contains(.have(gone)) })
    channel.close()
    await seed.shutdown()
  }

  /// While a seed chokes, only the pieces it allows are asked for, never more at once than it says it takes, and once it
  /// unchokes, what it suggests comes next.
  @Test func asksForAllowedPiecesWhileChokedAndFollowsSuggestions() async throws {
    defer { workspace.cleanup() }
    let pieceLength = 16 * 1024
    let (data, torrent, metainfo) = try singleFile(pieces: 24, pieceLength: pieceLength)
    let hash = metainfo.info.infoHashes.wire
    let (listener, port, connections) = try await Self.listen()
    defer { listener.cancel() }
    let leech = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await leech.shutdown() } }
    await leech.start()
    let id = try await leech.add(torrentFile: torrent)
    await leech.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: port))
    let peer = PlayedPeer(try await Self.accept(connections, infoHash: hash))
    defer { peer.channel.close() }
    try await peer.send(.extended(id: 0, payload: Data("d1:md11:lt_donthavei3ee4:reqqi2ee".utf8)))
    try await peer.send(.haveAll)
    try await peer.send(.allowedFast(5))
    try await peer.send(.allowedFast(9))
    #expect(await peer.waitFor { Self.requests(in: $0).count >= 2 })
    try await Task.sleep(for: .seconds(2))
    let asked = Self.requests(in: peer.received)
    #expect(asked.count == 2)
    #expect(Set(asked.map(\.piece)) == [5, 9])
    try await peer.send(.unchoke)
    try await peer.send(.suggest(17))
    for request in asked { try await peer.send(.piece(index: request.piece, begin: request.offset, block: Self.block(request, data, pieceLength))) }
    #expect(await peer.waitFor { Self.requests(in: $0).count > asked.count })
    #expect(Self.requests(in: peer.received).dropFirst(asked.count).first?.piece == 17)
    peer.channel.close()
    await leech.shutdown()
  }

  // MARK: Pieces a peer no longer has (BEP 54)

  @Test func leavesPiecesThatAPeerNoLongerHas() async throws {
    defer { workspace.cleanup() }
    let pieceLength = 16 * 1024
    let (data, torrent, metainfo) = try singleFile(pieces: 12, pieceLength: pieceLength)
    let (listener, port, connections) = try await Self.listen()
    defer { listener.cancel() }
    let leech = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await leech.shutdown() } }
    await leech.start()
    let id = try await leech.add(torrentFile: torrent)
    await leech.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: port))
    let peer = PlayedPeer(try await Self.accept(connections, infoHash: metainfo.info.infoHashes.wire), answer: Self.seed(data, pieceLength, unchokes: false))
    defer { peer.channel.close() }
    try await peer.send(.extended(id: 0, payload: Data("d1:md11:lt_donthavei3eee".utf8)))
    try await peer.send(.haveAll)
    #expect(await peer.waitFor { Self.extensionHandshake(in: $0) != nil })
    let theirs = try #require(Self.extensionHandshake(in: peer.received)?.messageIDs[DontHaveMessage.name])
    try await peer.send(.extended(id: theirs, payload: DontHaveMessage.encode(piece: 4)))
    try await peer.send(.unchoke)
    let deadline = ContinuousClock.now + .seconds(30)
    var have = Bitfield(count: metainfo.info.pieceCount)
    while have.setCount < metainfo.info.pieceCount - 1, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
      have = await leech.details(for: id)?.pieces?.have ?? have
    }
    #expect(have.setCount == metainfo.info.pieceCount - 1 && !have[4])
    #expect(!Self.requests(in: peer.received).contains { $0.piece == 4 })
    peer.channel.close()
    await leech.shutdown()
  }

  // MARK: Bad data

  /// Two seeds, one of which sends every block wrong. Pieces with blocks of both fail, are asked of one of them at a time,
  /// and are compared once they pass: only the one that lied is banned.
  @Test func bansOnlyWhoSentWrongBlocks() async throws {
    defer { workspace.cleanup() }
    let pieceLength = 32 * 1024
    let (data, torrent, metainfo) = try singleFile(pieces: 24, pieceLength: pieceLength)
    let hash = metainfo.info.infoHashes.wire
    let (honestListener, honestPort, honestConnections) = try await Self.listen()
    let (liarListener, liarPort, liarConnections) = try await Self.listen()
    defer {
      honestListener.cancel()
      liarListener.cancel()
    }
    let leech = workspace.session("leech", directory: workspace.leechDirectory, encryption: .disabled)
    defer { Task { await leech.shutdown() } }
    await leech.start()
    let id = try await leech.add(torrentFile: torrent)
    // Two computers, as far as the leech can tell: one over IPv4, the other over IPv6.
    await leech.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: honestPort))
    await leech.addPeer(id, address: PeerAddress(host: "::1", port: liarPort))
    async let honestChannel = Self.accept(honestConnections, infoHash: hash)
    async let liarChannel = Self.accept(liarConnections, infoHash: hash)
    let honest = PlayedPeer(try await honestChannel, answer: Self.seed(data, pieceLength))
    defer { honest.channel.close() }
    let liar = PlayedPeer(try await liarChannel, answer: Self.seed(data, pieceLength, lies: true))
    defer { liar.channel.close() }
    try await honest.send(.haveAll)
    try await liar.send(.haveAll)
    try await LoopbackTransferTests.waitForCompletion(leech, id: id)
    // Also when it's just sending and doesn't read: then it's cut off after a few seconds. It says something now and then, which
    // only gets through to a connection that's still open.
    let deadline = ContinuousClock.now + .seconds(30)
    while !liar.isClosed, ContinuousClock.now < deadline {
      liar.probe()
      try await Task.sleep(for: .milliseconds(200))
    }
    #expect(liar.isClosed, "\(liar.channel.connection.state), \(liar.received.count) messages, the honest one closed: \(honest.isClosed)")
    let details = try #require(await leech.details(for: id))
    #expect(details.hashFailures > 0)
    #expect(details.events.contains { $0.message.contains("::1") && $0.message.hasPrefix("Banned") })
    #expect(!details.events.contains { $0.message.contains("127.0.0.1") && $0.message.hasPrefix("Banned") })
    let url = try #require(await leech.fileURL(for: id, file: 0))
    #expect(try Data(contentsOf: url) == data)
    honest.channel.close()
    liar.channel.close()
    await leech.shutdown()
  }

  // MARK: Files that several torrents have (BEP 38)

  /// A file that another transfer has complete is copied and checked instead of downloaded, without any peer.
  @Test func takesFilesFromOtherTransfers() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.format = .v2
    options.pieceLength = 16 * 1024
    let albumTorrent = try TorrentCreator().create(from: content, options: options)
    let trip = workspace.root.appending(path: "other/Trip")
    try FileManager.default.createDirectory(at: trip.appending(path: "photos"), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: content.appending(path: "photos/a.raw"), to: trip.appending(path: "photos/a.raw"))
    try Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }).write(to: trip.appending(path: "new.bin"))
    let tripTorrent = try TorrentCreator().create(from: trip, options: options)
    let session = workspace.session("both", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    let album = try await session.add(torrentFile: albumTorrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: album)
    var adding = AddTorrentOptions()
    adding.saveDirectory = workspace.leechDirectory
    let id = try await session.add(torrentFile: tripTorrent, options: adding)
    let deadline = ContinuousClock.now + .seconds(30)
    var details = await session.details(for: id)
    while details?.files.first(where: { $0.path.last == "a.raw" })?.progress != 1, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
      details = await session.details(for: id)
    }
    let files = try #require(details?.files)
    let shared = try #require(files.first { $0.path.last == "a.raw" })
    #expect(shared.progress == 1)
    #expect(files.first { $0.path.last == "new.bin" }?.progress == 0)
    #expect(details?.snapshot.downloadedTotal == 0)
    #expect(details?.events.contains { $0.message.hasPrefix("Took") } == true)
    let url = try #require(await session.fileURL(for: id, file: shared.index))
    #expect(try Data(contentsOf: url) == Data(contentsOf: content.appending(path: "photos/a.raw")))
    // The album still has its own.
    #expect(await session.details(for: album)?.snapshot.progress == 1)
    await session.shutdown()
  }

  // MARK: Links to part of a torrent (BEP 53)

  @Test func writesLinksToPartOfATorrent() async throws {
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.format = .hybrid
    options.pieceLength = 16 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    let info = try Metainfo(data: torrent).info
    let session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    defer { Task { await session.shutdown() } }
    await session.start()
    let id = try await session.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    let files = info.files.filter { !$0.isPadding }
    let skipped = files[1].index
    #expect(try MagnetLink(try #require(await session.magnetURI(for: id))).selectedFiles == nil)
    await session.setFilePriorities(id, [skipped: .skip])
    let link = try MagnetLink(try #require(await session.magnetURI(for: id)))
    #expect(link.selectedFiles == Set(files.map(\.index)).subtracting([skipped]))
    // A link to the whole torrent changes nothing; one that names the file left out wants it again.
    await #expect(throws: SessionError.self) { try await session.add(magnet: MagnetLink.magnetURI(for: info, trackers: [])) }
    #expect(await session.details(for: id)?.files.first { $0.index == skipped }?.priority == .skip)
    var again = link
    again.selectedFiles = [skipped]
    await #expect(throws: SessionError.self) { try await session.add(magnet: again.uri) }
    #expect(await session.details(for: id)?.files.first { $0.index == skipped }?.priority == .normal)
    #expect(try MagnetLink(try #require(await session.magnetURI(for: id))).selectedFiles == nil)
    await session.shutdown()
    // Files count as the torrent lists them, padding included; a link that names none of them selects nothing.
    let resume = ResumeState(name: info.name, savePath: workspace.root.path)
    let (_, _, priorities) = TorrentController.prepare(info: info, resume: resume, selected: [files[0].index])
    for file in files { #expect((priorities[file.index] == .skip) == (file.index != files[0].index)) }
    let (_, _, all) = TorrentController.prepare(info: info, resume: resume, selected: [info.files.count + 5])
    #expect(files.allSatisfy { all[$0.index] != .skip })
  }

  // MARK: Helpers

  /// A single file of random bytes, a little short of `pieces` whole pieces, and its torrent.
  private func singleFile(pieces: Int, pieceLength: Int) throws -> (Data, Data, Metainfo) {
    let folder = workspace.root.appending(path: "content")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var generator = SystemRandomNumberGenerator()
    let data = Data((0..<(pieces * pieceLength - 1000)).map { _ in UInt8.random(in: 0...255, using: &generator) })
    let url = folder.appending(path: "movie.bin")
    try data.write(to: url)
    var options = TorrentCreator.Options()
    options.format = .v1
    options.pieceLength = pieceLength
    let torrent = try TorrentCreator().create(from: url, options: options)
    return (data, torrent, try Metainfo(data: torrent))
  }

  static func block(_ request: BlockRequest, _ data: Data, _ pieceLength: Int) -> Data {
    let start = request.piece * pieceLength + request.offset
    return Data(data[start..<min(start + request.length, data.count)])
  }

  /// What a seed with `data` answers: it unchokes whoever is interested, if it does, and sends what it's asked for, every
  /// block with one byte wrong if it lies.
  static func seed(_ data: Data, _ pieceLength: Int, unchokes: Bool = true, lies: Bool = false) -> @Sendable (PeerMessage) -> [PeerMessage] {
    { message in
      switch message {
      case .interested: return unchokes ? [.unchoke] : []
      case .request(let request):
        let start = request.piece * pieceLength + request.offset
        guard request.length > 0, start >= 0, start + request.length <= data.count else { return [.reject(request)] }
        var block = Data(data[start..<(start + request.length)])
        if lies { block[0] ^= 0xFF }
        return [.piece(index: request.piece, begin: request.offset, block: block)]
      default: return []
      }
    }
  }

  static func requests(in messages: [PeerMessage]) -> [BlockRequest] {
    var found: [BlockRequest] = []
    for case .request(let request) in messages { found.append(request) }
    return found
  }

  static func allowed(in messages: [PeerMessage]) -> Set<Int> {
    var found = Set<Int>()
    for case .allowedFast(let piece) in messages { found.insert(piece) }
    return found
  }

  static func extensionHandshake(in messages: [PeerMessage]) -> ExtensionHandshake? {
    for case .extended(0, let payload) in messages { return try? ExtensionHandshake(payload: payload) }
    return nil
  }

  /// A port of its own that the session connects to. Cancel the listener at the end.
  static func listen() async throws -> (NWListener, UInt16, AsyncStream<TCPChannel>) {
    let listener = try NWListener(using: .tcp)
    let (accepted, connections) = AsyncStream<TCPChannel>.makeStream()
    let (ready, state) = AsyncStream<Void>.makeStream()
    listener.newConnectionHandler = { connections.yield(TCPChannel(accepted: $0)) }
    listener.stateUpdateHandler = { if $0 == .ready { state.yield() } }
    listener.start(queue: .global())
    for await _ in ready { break }
    return (listener, try #require(listener.port?.rawValue), accepted)
  }

  /// The first connection that comes, after the handshakes.
  static func accept(_ connections: AsyncStream<TCPChannel>, infoHash: Data) async throws -> TCPChannel {
    for await channel in connections {
      try await channel.open()
      let theirs = try Handshake.decode(try await channel.receive(exactly: 68))
      #expect(theirs.infoHash == infoHash)
      try await channel.send(Handshake.ours(infoHash: infoHash, peerID: Data.random(count: 20), supportsV2: false).encoded())
      return channel
    }
    throw CancellationError()
  }
}

/// A peer that the test plays on one connection: what came on it, and what it answers by itself.
final class PlayedPeer: Sendable {
  let channel: TCPChannel
  private let inbox = Locked<[PeerMessage]>([])
  private let ended = Locked(false)

  /// - Parameter answer: What it sends back to each message, such as blocks to requests.
  init(_ channel: TCPChannel, answer: (@Sendable (PeerMessage) -> [PeerMessage])? = nil) {
    self.channel = channel
    let inbox = self.inbox, ended = self.ended
    Task {
      while let message = try? await Self.read(channel) {
        inbox.withLock { $0.append(message) }
        for reply in answer?(message) ?? [] {
          guard (try? await channel.send(reply.encoded())) != nil else { break }
        }
      }
      ended.withLock { $0 = true }
    }
  }

  var received: [PeerMessage] { inbox.withLock { $0 } }
  /// Whether the other side ended the connection.
  var isClosed: Bool { ended.withLock { $0 } }

  /// Says that it's still there. Where the other side has closed, that fails, which ends the connection here too.
  func probe() {
    let ended = self.ended
    channel.enqueue(PeerMessage.keepAlive.encoded()) { error in if error != nil { ended.withLock { $0 = true } } }
  }

  func send(_ message: PeerMessage) async throws { try await channel.send(message.encoded()) }

  /// Waits until what came says yes, at most `seconds`.
  func waitFor(within seconds: Double = 20, _ condition: ([PeerMessage]) -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
      if condition(received) { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return condition(received)
  }

  static func read(_ channel: TCPChannel) async throws -> PeerMessage {
    let length = Int(try await channel.receive(exactly: 4).uint32BE(at: 0))
    guard length > 0 else { return .keepAlive }
    guard length <= PeerMessage.maximumLength else { throw ChannelError.protocolViolation("oversized message") }
    return try PeerMessage.decode(try await channel.receive(exactly: length))
  }
}
