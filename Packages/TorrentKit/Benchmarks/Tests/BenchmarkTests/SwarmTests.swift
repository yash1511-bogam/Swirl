import Foundation
import Testing
import TorrentCore

@testable import BenchKit
@testable import BenchSwarm

@Suite("The simulated peers' protocol")
struct WireTests {
  @Test(arguments: [
    Wire.Message.keepAlive, .choke, .unchoke, .interested, .notInterested, .have(41), .bitfield([0xF0, 0x01]),
    .request(piece: 3, offset: 16_384, length: 16_384), .cancel(piece: 9, offset: 0, length: 100), .piece(piece: 1, offset: 0, block: [1, 2, 3][...]),
  ])
  func messagesRoundTrip(_ message: Wire.Message) {
    let encoded = Wire.encode(message)
    let length = Int(UInt32(encoded[0]) << 24 | UInt32(encoded[1]) << 16 | UInt32(encoded[2]) << 8 | UInt32(encoded[3]))
    #expect(length == encoded.count - 4)
    #expect(Wire.parse(encoded.dropFirst(4)) == message)
  }

  @Test(arguments: [
    // A choke with a payload, a have without its number, a request one byte short, a piece without its offset.
    [0, 1], [4, 0, 0], [6, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0], [7, 0, 0, 0, 1],
  ] as [[UInt8]])
  func malformedMessagesEndTheConnection(_ body: [UInt8]) {
    #expect(Wire.parse(body[...]) == nil)
  }

  @Test func unknownMessagesAreIgnoredNotFatal() {
    #expect(Wire.parse([20, 0, 1, 2][...]) == .other(20))
    #expect(Wire.parse([9, 0x1A, 0xE1][...]) == .other(9))
  }

  @Test func handshakes() throws {
    let hash = Data(repeating: 7, count: 20), id = Data("-SB0100-000000000001".utf8)
    let parsed = try #require(Wire.parseHandshake(Wire.handshake(infoHash: hash, peerID: id)))
    #expect(parsed.infoHash == hash)
    #expect(parsed.peerID == id)
    #expect(Wire.parseHandshake([UInt8](repeating: 19, count: 68)) == nil)
    #expect(Wire.parseHandshake(Array(Wire.handshake(infoHash: hash, peerID: id).prefix(67))) == nil)
  }

  @Test func bitfields() {
    let has = [true, false, true, true, false, false, false, false, true, false]
    let bytes = Wire.bitfield(has)
    #expect(bytes == [0b1011_0000, 0b1000_0000])
    #expect(Wire.pieces(in: bytes, count: 10) == has)
    // Wrong length, and spare bits set.
    #expect(Wire.pieces(in: [0xFF], count: 10) == nil)
    #expect(Wire.pieces(in: [0xFF, 0xFF], count: 10) == nil)
  }
}

@Suite("The simulated peers' encryption")
struct SwarmCryptoTests {
  @Test func rc4KnownVector() {
    var rc4 = SwarmRC4(key: Array("Key".utf8))
    #expect(rc4.process(Array("Plaintext".utf8)) == [0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3])
  }

  @Test func rc4InPlaceMatchesACopy() {
    var a = SwarmRC4(key: [1, 2, 3]), b = SwarmRC4(key: [1, 2, 3])
    var bytes = [UInt8](repeating: 0x55, count: 5_000)
    let copy = a.process(bytes)
    bytes.withUnsafeMutableBytes { b.process($0) }
    #expect(copy == bytes)
  }

  @Test func modularPowersOfSmallNumbers() {
    // 5^6 mod 23 = 8, and Fermat for the prime 2^32 + 15.
    #expect(Montgomery64(modulus: [23]).power([5], [6]).last == 8)
    let prime = Montgomery64(modulus: [0x01, 0x00, 0x00, 0x00, 0x0F])
    #expect(prime.power([3], [0x01, 0x00, 0x00, 0x00, 0x0E]) == [0, 0, 0, 0, 0, 0, 0, 1])
    #expect(prime.power([3], [1]).last == 3)
  }

  @Test func diffieHellmanAgreesForTheStandardsPrime() {
    let a = SwarmMSE.random(20), b = SwarmMSE.random(20)
    let ya = SwarmMSE.modulus.power([2], a), yb = SwarmMSE.modulus.power([2], b)
    #expect(ya.count == 96)
    #expect(SwarmMSE.modulus.power(yb, a) == SwarmMSE.modulus.power(ya, b))
  }

  @Test func thePrimeIsTheStandardsOne() {
    #expect(SwarmMSE.prime.count == 96)
    #expect(SwarmMSE.prime.prefix(8) == [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    #expect(SwarmMSE.prime.suffix(4) == [0x00, 0x09, 0x05, 0x63])
  }
}

@Suite("The simulated tracker")
struct TrackerTests {
  let tracker = LocalTracker(infoHashes: [Data(repeating: 0xAB, count: 20)], ports: [6881, 6882], seeds: 2, leechers: 0)

  func request(_ target: String) -> [UInt8] { Array("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8) }

  @Test func announcesGetEveryPeer() throws {
    let hash = String(repeating: "%AB", count: 20)
    let answer = try #require(tracker.response(to: request("/announce?info_hash=\(hash)&peer_id=x&port=1&compact=1")))
    let value = try Bencode.decode(Data(answer))
    #expect(value["peers"]?.data == Data([127, 0, 0, 1, 0x1A, 0xE1, 127, 0, 0, 1, 0x1A, 0xE2]))
    #expect(value["complete"]?.int == 2)
  }

  @Test(arguments: [
    "/announce?info_hash=%AB%AB", "/announce?info_hash=%ZZ", "/announce?port=1", "/announce?info_hash=" + String(repeating: "%00", count: 20),
  ])
  func badAnnouncesGetAFailure(_ target: String) throws {
    let answer = try #require(tracker.response(to: request(target)))
    #expect(try Bencode.decode(Data(answer))["failure reason"] != nil)
  }

  @Test(arguments: ["/scrape?info_hash=x", "/", "/announce", "POST /announce?info_hash=x"])
  func everythingElseIsNotFound(_ target: String) {
    #expect(tracker.response(to: request(target)) == nil)
  }

  @Test func percentDecoding() {
    #expect(LocalTracker.percentDecoded("%41b%2Fc") == Array("Ab/c".utf8))
    #expect(LocalTracker.percentDecoded("%4") == nil)
    #expect(LocalTracker.percentDecoded(String(repeating: "a", count: 300)[...]) == nil)
  }

  @Test func requestsEndWithAnEmptyLine() {
    #expect(LocalTracker.hasEnded(Array("GET / HTTP/1.1\r\n\r\n".utf8)))
    #expect(!LocalTracker.hasEnded(Array("GET / HTTP/1.1\r\n".utf8)))
  }
}

/// The simulated peers over the loopback interface, with a client written here in a few lines: what the engine meets in
/// every scenario.
@Suite("Simulated peers on this Mac", .serialized, .timeLimit(.minutes(2)))
struct SwarmLoopbackTests {
  static let spec = FixtureSpec.single("Loopback.bin", length: 300_000, pieceLength: 32 * 1024, seed: 21)

  static func swarm(_ peers: [PeerProfile]) async throws -> (Swarm, URL) {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SwirlBenchSwarm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let torrent = folder.appending(path: "fixture.torrent")
    try await FixtureBuilder.torrent(for: spec).write(to: torrent)
    let swarm = try Swarm(plan: SwarmPlan(fixture: spec, torrent: torrent.path, peers: peers, tracker: true))
    swarm.start()
    return (swarm, folder)
  }

  /// Reads one message the way a client does.
  static func message(_ stream: PeerStream) -> Wire.Message? {
    guard let header = stream.read(exactly: 4) else { return nil }
    let length = Int(UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3]))
    guard length > 0 else { return .keepAlive }
    return stream.read(exactly: length).flatMap { Wire.parse($0[...]) }
  }

  /// The simulated peers count on their own threads, a moment after the bytes went.
  static func eventually(_ condition: () -> Bool) async throws -> Bool {
    for _ in 0..<100 {
      if condition() { return true }
      try await Task.sleep(for: .milliseconds(50))
    }
    return condition()
  }

  @Test func aSeedSendsTheRightBytes() async throws {
    let (swarm, folder) = try await Self.swarm([PeerProfile(role: .seed)])
    defer {
      swarm.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let socket = try Socket.connect(port: swarm.ports[0])
    socket.setReadTimeout(seconds: 10)
    let stream = PeerStream(socket: socket)
    defer { stream.close() }
    #expect(stream.write(Wire.handshake(infoHash: swarm.fixture.infoHash, peerID: Data("-XX0000-abcdefghijkl".utf8))))
    let theirs = try #require(stream.read(exactly: 68).flatMap(Wire.parseHandshake))
    #expect(theirs.infoHash == swarm.fixture.infoHash)
    guard case .bitfield(let bits) = Self.message(stream) else {
      Issue.record("No bitfield")
      return
    }
    #expect(Wire.pieces(in: bits, count: swarm.fixture.pieceCount)?.allSatisfy { $0 } == true)
    #expect(stream.write(Wire.encode(.interested)))
    #expect(Self.message(stream) == .unchoke)
    #expect(stream.write(Wire.encode(.request(piece: 2, offset: 16_384, length: 16_384))))
    guard case .piece(let piece, let offset, let block) = Self.message(stream) else {
      Issue.record("No piece")
      return
    }
    #expect(piece == 2)
    #expect(offset == 16_384)
    var expected = Data(count: 16_384)
    expected.withUnsafeMutableBytes { swarm.fixture.fill($0, piece: 2, offset: 16_384) }
    #expect(Data(block) == expected)
    #expect(try await Self.eventually { swarm.snapshot.sent == 16_384 })
  }

  @Test func aSeedRefusesWhatItDoesntHaveOrIsntThere() async throws {
    let (swarm, folder) = try await Self.swarm([PeerProfile(role: .seed)])
    defer {
      swarm.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let socket = try Socket.connect(port: swarm.ports[0])
    socket.setReadTimeout(seconds: 10)
    let stream = PeerStream(socket: socket)
    defer { stream.close() }
    _ = stream.write(Wire.handshake(infoHash: swarm.fixture.infoHash, peerID: Data("-XX0000-abcdefghijkl".utf8)))
    _ = stream.read(exactly: 68)
    _ = Self.message(stream)
    _ = stream.write(Wire.encode(.interested))
    _ = Self.message(stream)
    // Past the end of the torrent, past the end of a piece, and far too long.
    for request in [Wire.Message.request(piece: 999, offset: 0, length: 16_384), .request(piece: 0, offset: 32 * 1024, length: 1), .request(piece: 0, offset: 0, length: 1 << 20)] {
      _ = stream.write(Wire.encode(request))
    }
    #expect(try await Self.eventually { swarm.snapshot.requestsRefused == 3 })
    #expect(swarm.snapshot.sent == 0)
  }

  @Test func aHandshakeForAnotherTorrentIsTurnedAway() async throws {
    let (swarm, folder) = try await Self.swarm([PeerProfile(role: .seed)])
    defer {
      swarm.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let socket = try Socket.connect(port: swarm.ports[0])
    socket.setReadTimeout(seconds: 10)
    let stream = PeerStream(socket: socket)
    defer { stream.close() }
    _ = stream.write(Wire.handshake(infoHash: Data(repeating: 1, count: 20), peerID: Data("-XX0000-abcdefghijkl".utf8)))
    #expect(stream.read(exactly: 68) == nil)
    #expect(swarm.snapshot.handshakesFailed == 1)
  }

  @Test func aLeecherAsksAndCounts() async throws {
    let (swarm, folder) = try await Self.swarm([PeerProfile(role: .leecher)])
    defer {
      swarm.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    // This side is the seed now: it answers every request the leecher makes, with the fixture's bytes.
    let socket = try Socket.connect(port: swarm.ports[0])
    socket.setReadTimeout(seconds: 10)
    let stream = PeerStream(socket: socket)
    defer { stream.close() }
    _ = stream.write(Wire.handshake(infoHash: swarm.fixture.infoHash, peerID: Data("-XX0000-abcdefghijkl".utf8)))
    _ = try #require(stream.read(exactly: 68))
    #expect(Self.message(stream) == .interested)
    _ = stream.write(Wire.encode(.bitfield(Wire.bitfield([Bool](repeating: true, count: swarm.fixture.pieceCount)))))
    _ = stream.write(Wire.encode(.unchoke))
    var answered = 0
    while answered < swarm.fixture.info.totalSize, let message = Self.message(stream) {
      guard case .request(let piece, let offset, let length) = message else { continue }
      var block = Data(count: length)
      block.withUnsafeMutableBytes { swarm.fixture.fill($0, piece: piece, offset: offset) }
      _ = stream.write(Wire.encode(.piece(piece: piece, offset: offset, block: [UInt8](block)[...])))
      answered += length
    }
    #expect(try await Self.eventually { swarm.snapshot.piecesCompleted == swarm.fixture.pieceCount })
    #expect(swarm.snapshot.received == swarm.fixture.info.totalSize)
  }

  @Test func theTrackerKnowsEveryPeer() async throws {
    let (swarm, folder) = try await Self.swarm([PeerProfile(role: .seed), PeerProfile(role: .seed)])
    defer {
      swarm.stop()
      try? FileManager.default.removeItem(at: folder)
    }
    let port = try #require(swarm.trackerPort)
    let hash = swarm.fixture.infoHash.map { String(format: "%%%02X", $0) }.joined()
    // Straight to this Mac, whatever proxy the system has, and not for long.
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.timeoutIntervalForRequest = 10
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let (data, _) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/announce?info_hash=\(hash)&port=1")!)
    let peers = PeerTestAddresses.compact(try #require(try Bencode.decode(data)["peers"]?.data))
    #expect(peers == swarm.ports)
  }
}

enum PeerTestAddresses {
  /// The ports of compact IPv4 peers.
  static func compact(_ data: Data) -> [UInt16] {
    stride(from: 0, to: data.count - 5, by: 6).map { UInt16(data[data.startIndex + $0 + 4]) << 8 | UInt16(data[data.startIndex + $0 + 5]) }
  }
}
