import BenchKit
import Darwin
import Foundation
import Synchronization
import TorrentCore

/// One simulated peer: what it has, how fast it is, and what it understands.
public struct PeerProfile: Codable, Sendable, Hashable {
  public enum Role: String, Codable, Sendable {
    /// Has pieces and sends them.
    case seed
    /// Wants every piece and asks for them.
    case leecher
  }

  public var role: Role
  /// Bytes per second it sends (a seed) or takes (a leecher). Nil for as fast as it can.
  public var rate: Int?
  /// Milliseconds from a request to the block it asks for, like a line that's far away.
  public var latencyMs: Int
  /// The share of the pieces a seed has: 1 for all of them.
  public var have: Double
  /// Whether it answers encrypted handshakes (Message Stream Encryption). Without, it only speaks plaintext.
  public var encryption: Bool

  public init(role: Role, rate: Int? = nil, latencyMs: Int = 0, have: Double = 1, encryption: Bool = false) {
    self.role = role
    self.rate = rate
    self.latencyMs = latencyMs
    self.have = have
    self.encryption = encryption
  }
}

/// What the simulated peers of one run are.
public struct SwarmPlan: Codable, Sendable {
  public var fixture: FixtureSpec
  /// The torrent's file, made from `fixture`.
  public var torrent: String
  public var peers: [PeerProfile]
  public var line: LineProfile?
  /// Whether a tracker tells clients where the peers are, for those that can't be given peers directly.
  public var tracker: Bool
  /// Whether leechers check each piece they get.
  public var verify: Bool
  /// Leechers keep this many requests on their way.
  public var pipeline: Int
  /// For everything a peer chooses, so that two runs choose the same.
  public var seed: UInt64

  public init(fixture: FixtureSpec, torrent: String, peers: [PeerProfile], line: LineProfile? = nil, tracker: Bool = false, verify: Bool = false,
    pipeline: Int = 64, seed: UInt64 = 1)
  {
    self.fixture = fixture
    self.torrent = torrent
    self.peers = peers
    self.line = line
    self.tracker = tracker
    self.verify = verify
    self.pipeline = pipeline
    self.seed = seed
  }
}

/// What all simulated peers together did.
public struct SwarmTotals: Codable, Sendable, Hashable {
  /// Bytes of blocks.
  public var sent: Int64 = 0
  public var received: Int64 = 0
  public var connections = 0
  public var connectionsMost = 0
  public var connectionsTotal = 0
  public var encryptedConnections = 0
  /// When the first block was sent, or arrived, on `Monotonic`'s clock.
  public var firstSent: UInt64?
  public var firstReceived: UInt64?
  public var piecesCompleted = 0
  public var piecesWrong = 0
  public var handshakesFailed = 0
  public var requestsRefused = 0

  public init() {}

  public var values: [String: Double] {
    var values: [String: Double] = [
      "sent": Double(sent), "received": Double(received), "connections": Double(connections), "connectionsMost": Double(connectionsMost),
      "connectionsTotal": Double(connectionsTotal), "encryptedConnections": Double(encryptedConnections),
      "piecesCompleted": Double(piecesCompleted), "piecesWrong": Double(piecesWrong), "handshakesFailed": Double(handshakesFailed),
      "requestsRefused": Double(requestsRefused),
    ]
    if let firstSent { values["firstSent"] = Double(firstSent) }
    if let firstReceived { values["firstReceived"] = Double(firstReceived) }
    return values
  }

  public init(values: [String: Double]) {
    sent = Int64(values["sent"] ?? 0)
    received = Int64(values["received"] ?? 0)
    connections = Int(values["connections"] ?? 0)
    connectionsMost = Int(values["connectionsMost"] ?? 0)
    connectionsTotal = Int(values["connectionsTotal"] ?? 0)
    encryptedConnections = Int(values["encryptedConnections"] ?? 0)
    piecesCompleted = Int(values["piecesCompleted"] ?? 0)
    piecesWrong = Int(values["piecesWrong"] ?? 0)
    handshakesFailed = Int(values["handshakesFailed"] ?? 0)
    requestsRefused = Int(values["requestsRefused"] ?? 0)
    firstSent = values["firstSent"].map { UInt64($0) }
    firstReceived = values["firstReceived"].map { UInt64($0) }
  }
}

/// Peers simulated on this Mac, each on a port of its own on the loopback interface, with a tracker if the plan wants one.
/// They only answer: whoever is measured connects to them.
public final class Swarm: Sendable {
  public let plan: SwarmPlan
  public let fixture: Fixture
  public let ports: [UInt16]
  public let trackerPort: UInt16?
  private let listeners: [Socket]
  private let trackerListener: Socket?
  private let line: RateBucket?
  private let totals = Mutex(SwarmTotals())
  /// The pieces of each peer, and a bucket for each that has a rate.
  private let pieces: [[Bool]]
  private let buckets: [RateBucket?]
  private let peerIDs: [Data]
  /// A connection that hears nothing for this long is closed.
  static let quiet = 300.0

  public init(plan: SwarmPlan) throws {
    let torrent = try Data(contentsOf: URL(filePath: plan.torrent))
    let fixture = try Fixture(spec: plan.fixture, torrent: torrent)
    self.plan = plan
    self.fixture = fixture
    var listeners: [Socket] = [], ports: [UInt16] = []
    for _ in plan.peers {
      let (socket, port) = try Socket.listen()
      listeners.append(socket)
      ports.append(port)
    }
    self.listeners = listeners
    self.ports = ports
    if plan.tracker {
      let (socket, port) = try Socket.listen()
      trackerListener = socket
      trackerPort = port
    } else {
      trackerListener = nil
      trackerPort = nil
    }
    line = plan.line.map { RateBucket(bytesPerSecond: $0.rate) }
    var generator = SeededGenerator(seed: plan.seed)
    pieces = plan.peers.map { profile in
      guard profile.role == .seed else { return [Bool](repeating: false, count: fixture.pieceCount) }
      if profile.have >= 1 { return [Bool](repeating: true, count: fixture.pieceCount) }
      return (0..<fixture.pieceCount).map { _ in Double.random(in: 0..<1, using: &generator) < profile.have }
    }
    buckets = plan.peers.map { profile in profile.rate.map { RateBucket(bytesPerSecond: $0, burst: 64 * 1024) } }
    peerIDs = plan.peers.indices.map { index in
      let digits = String(format: "%012ld", index + 1)
      return Data("-SB0100-".utf8) + Data(digits.utf8)
    }
  }

  public var snapshot: SwarmTotals { totals.withLock { $0 } }

  /// Starts accepting, one thread for each port.
  public func start() {
    for (index, listener) in listeners.enumerated() {
      spawn("Swirl.peer.\(index)") { [self] in
        while let socket = listener.accept() {
          spawn("Swirl.peer.\(index).connection") { [self] in serve(socket, peer: index) }
        }
      }
    }
    if let trackerListener {
      let tracker = LocalTracker(infoHashes: [fixture.info.infoHashes.v1, fixture.info.infoHashes.v2Truncated].compactMap { $0 }, ports: ports,
        seeds: plan.peers.filter { $0.role == .seed }.count, leechers: plan.peers.filter { $0.role == .leecher }.count)
      spawn("Swirl.tracker") { [self] in
        while let socket = trackerListener.accept() {
          spawn("Swirl.tracker.connection") { tracker.answer(socket) }
        }
      }
    }
  }

  public func stop() {
    for listener in listeners { listener.close() }
    trackerListener?.close()
  }

  private func spawn(_ name: String, _ body: @escaping @Sendable () -> Void) {
    let thread = Thread(block: body)
    thread.name = name
    // A peer's thread only waits and copies; a small stack keeps a few hundred of them cheap.
    thread.stackSize = 512 * 1024
    thread.start()
  }

  // MARK: Connections

  private func serve(_ socket: Socket, peer index: Int) {
    let profile = plan.peers[index]
    socket.setReadTimeout(seconds: Self.quiet)
    socket.setSendBuffer(4 << 20)
    let stream = PeerStream(socket: socket)
    defer { stream.close() }
    guard let theirs = handshake(stream, profile: profile) else {
      totals.withLock { $0.handshakesFailed += 1 }
      return
    }
    guard stream.write(Wire.handshake(infoHash: theirs.infoHash, peerID: peerIDs[index])) else { return }
    totals.withLock { totals in
      totals.connections += 1
      totals.connectionsTotal += 1
      totals.connectionsMost = max(totals.connectionsMost, totals.connections)
      if stream.isEncrypted { totals.encryptedConnections += 1 }
    }
    defer { totals.withLock { $0.connections -= 1 } }
    switch profile.role {
    case .seed: seed(stream, peer: index, profile: profile)
    case .leecher: leech(stream, peer: index, profile: profile)
    }
  }

  /// Their handshake, in plaintext or after an encrypted one.
  private func handshake(_ stream: PeerStream, profile: PeerProfile) -> Wire.Handshake? {
    guard let first = stream.read(exactly: 20) else { return nil }
    let bytes: [UInt8]
    if first[0] == 19, Array(first[1..<20]) == Wire.protocolName {
      guard let rest = stream.read(exactly: 48) else { return nil }
      bytes = first + rest
    } else {
      let hashes = [fixture.info.infoHashes.v1, fixture.info.infoHashes.v2Truncated].compactMap { $0 }
      guard profile.encryption, let answer = SwarmMSE.respond(stream, first: first, torrents: hashes, allowPlaintext: true) else { return nil }
      if answer.payload.isEmpty {
        guard let read = stream.read(exactly: Wire.handshakeLength) else { return nil }
        bytes = read
      } else {
        // The handshake rides along. More than that would be messages, which nobody sends this early.
        guard answer.payload.count == Wire.handshakeLength else { return nil }
        bytes = answer.payload
      }
    }
    guard let handshake = Wire.parseHandshake(bytes), fixture.matches(handshake.infoHash) else { return nil }
    return handshake
  }

  /// Reads the next message, or nil once the connection ended or sent something malformed.
  private func nextMessage(_ stream: PeerStream) -> Wire.Message? {
    guard let header = stream.read(exactly: 4) else { return nil }
    let length = Int(UInt32(header[0]) << 24 | UInt32(header[1]) << 16 | UInt32(header[2]) << 8 | UInt32(header[3]))
    guard length <= Wire.maximumLength else { return nil }
    guard length > 0 else { return .keepAlive }
    guard let body = stream.read(exactly: length) else { return nil }
    return Wire.parse(body[...])
  }

  // MARK: Seeds

  private struct Request: Equatable {
    var piece: Int
    var offset: Int
    var length: Int
    var arrived: UInt64
  }

  private final class SeedState: Sendable {
    let state = Mutex<(requests: [Request], interested: Bool, unchoked: Bool, closed: Bool)>(([], false, false, false))
    let wake = DispatchSemaphore(value: 0)
  }

  private func seed(_ stream: PeerStream, peer index: Int, profile: PeerProfile) {
    let have = pieces[index]
    guard stream.write(Wire.encode(.bitfield(Wire.bitfield(have)))) else { return }
    let shared = SeedState()
    let bucket = buckets[index], line = self.line, fixture = self.fixture
    let latency = UInt64(max(profile.latencyMs + (plan.line?.latencyMs ?? 0), 0)) * 1_000_000
    let finished = DispatchSemaphore(value: 0)
    spawn("Swirl.peer.\(index).sending") { [self] in
      defer { finished.signal() }
      var buffer = [UInt8](repeating: 0, count: 13 + 128 * 1024)
      while true {
        _ = shared.wake.wait(timeout: .now() + 0.5)
        let (closed, unchoke) = shared.state.withLock { s -> (Bool, Bool) in
          let unchoke = s.interested && !s.unchoked
          if unchoke { s.unchoked = true }
          return (s.closed, unchoke)
        }
        if closed { return }
        if unchoke, !stream.write(Wire.encode(.unchoke)) { return }
        while let request = shared.state.withLock({ s -> Request? in s.closed || s.requests.isEmpty ? nil : s.requests[0] }) {
          // Waits out the line's delay, and leaves the request where it is, so that a cancel still finds it.
          let due = request.arrived + latency
          let now = Monotonic.now
          if due > now {
            Monotonic.sleep(seconds: min(Monotonic.seconds(due - now), 0.05))
            continue
          }
          let isCurrent = shared.state.withLock { s -> Bool in
            guard s.requests.first == request else { return false }
            s.requests.removeFirst()
            return true
          }
          guard isCurrent else { continue }
          bucket?.take(request.length)
          line?.take(request.length)
          let sent = buffer.withUnsafeMutableBytes { raw -> Bool in
            let message = UnsafeMutableRawBufferPointer(rebasing: raw[0..<(13 + request.length)])
            Wire.pieceHeader(piece: request.piece, offset: request.offset, length: request.length, into: message)
            fixture.fill(UnsafeMutableRawBufferPointer(rebasing: message[13...]), piece: request.piece, offset: request.offset)
            return stream.write(inPlace: message)
          }
          guard sent else { return }
          let now2 = Monotonic.now
          totals.withLock { totals in
            totals.sent += Int64(request.length)
            if totals.firstSent == nil { totals.firstSent = now2 }
          }
        }
      }
    }
    while let message = nextMessage(stream) {
      switch message {
      case .interested:
        shared.state.withLock { $0.interested = true }
        shared.wake.signal()
      case .notInterested:
        shared.state.withLock { $0.interested = false }
      case .request(let piece, let offset, let length):
        let valid =
          piece >= 0 && piece < fixture.pieceCount && have[piece] && length > 0 && length <= 128 * 1024 && offset >= 0
          && offset + length <= fixture.info.pieceSize(piece)
        let accepted = valid && shared.state.withLock { s -> Bool in
          guard s.unchoked, s.requests.count < 4_096 else { return false }
          s.requests.append(Request(piece: piece, offset: offset, length: length, arrived: Monotonic.now))
          return true
        }
        if accepted { shared.wake.signal() } else { totals.withLock { $0.requestsRefused += 1 } }
      case .cancel(let piece, let offset, let length):
        shared.state.withLock { s in s.requests.removeAll { $0.piece == piece && $0.offset == offset && $0.length == length } }
      case .keepAlive, .choke, .unchoke, .have, .bitfield, .piece, .other:
        break
      }
    }
    shared.state.withLock { $0.closed = true }
    shared.wake.signal()
    stream.close()
    _ = finished.wait(timeout: .now() + 5)
  }

  // MARK: Leechers

  private struct Leeching {
    var remote: [Bool]?
    var unchoked = false
    /// Blocks asked for and not received, by piece and block.
    var asked: Set<Int64> = []
    /// For each piece in progress, which blocks arrived, and its bytes if pieces are checked.
    var progress: [Int: (blocks: [Bool], data: Data?)] = [:]
    var done: [Bool]
    var haves: [Int] = []
    var order: [Int]
    var next = 0
    var closed = false
  }

  private final class LeechState: Sendable {
    let state: Mutex<Leeching>
    let wake = DispatchSemaphore(value: 0)
    init(_ value: Leeching) { state = Mutex(value) }
  }

  private static func key(_ piece: Int, _ block: Int) -> Int64 { Int64(piece) << 20 | Int64(block) }

  private func leech(_ stream: PeerStream, peer index: Int, profile: PeerProfile) {
    let fixture = self.fixture, pipeline = max(plan.pipeline, 1), verify = plan.verify
    guard stream.write(Wire.encode(.interested)) else { return }
    var generator = SeededGenerator(seed: plan.seed &+ UInt64(index) &* 7919)
    let order = Array(0..<fixture.pieceCount).shuffled(using: &generator)
    let shared = LeechState(Leeching(done: [Bool](repeating: false, count: fixture.pieceCount), order: order))
    let blockSize = 16 * 1024
    let finished = DispatchSemaphore(value: 0)
    spawn("Swirl.peer.\(index).asking") {
      defer { finished.signal() }
      while true {
        _ = shared.wake.wait(timeout: .now() + 0.2)
        let (closed, messages) = shared.state.withLock { s -> (Bool, [Wire.Message]) in
          var messages = s.haves.map { Wire.Message.have($0) }
          s.haves = []
          guard s.unchoked, let remote = s.remote else { return (s.closed, messages) }
          // The pieces in progress first, then new ones in this leecher's own order.
          while s.asked.count < pipeline {
            var pending: (piece: Int, block: Int)?
            for (piece, entry) in s.progress {
              if let block = entry.blocks.indices.first(where: { !entry.blocks[$0] && !s.asked.contains(Swarm.key(piece, $0)) }) {
                pending = (piece, block)
                break
              }
            }
            if pending == nil {
              while s.next < s.order.count, s.done[s.order[s.next]] || !remote[s.order[s.next]] || s.progress[s.order[s.next]] != nil {
                s.next += 1
              }
              guard s.next < s.order.count else { break }
              let piece = s.order[s.next]
              let blocks = (fixture.info.pieceSize(piece) + blockSize - 1) / blockSize
              s.progress[piece] = ([Bool](repeating: false, count: blocks), verify ? Data(count: fixture.info.pieceSize(piece)) : nil)
              pending = (piece, 0)
            }
            guard let request = pending else { break }
            s.asked.insert(Swarm.key(request.piece, request.block))
            let offset = request.block * blockSize
            messages.append(.request(piece: request.piece, offset: offset, length: min(blockSize, fixture.info.pieceSize(request.piece) - offset)))
          }
          return (s.closed, messages)
        }
        if closed { return }
        for message in messages {
          guard stream.write(Wire.encode(message)) else { return }
        }
      }
    }
    while let message = nextMessage(stream) {
      switch message {
      case .bitfield(let bits):
        guard let remote = Wire.pieces(in: bits, count: fixture.pieceCount) else { break }
        shared.state.withLock { $0.remote = remote }
        shared.wake.signal()
      case .have(let piece):
        guard piece >= 0, piece < fixture.pieceCount else { break }
        shared.state.withLock { s in
          if s.remote == nil { s.remote = [Bool](repeating: false, count: fixture.pieceCount) }
          s.remote?[piece] = true
        }
        shared.wake.signal()
      case .unchoke:
        shared.state.withLock { $0.unchoked = true }
        shared.wake.signal()
      case .choke:
        // Without the Fast extension, a choke drops every request that wasn't answered.
        shared.state.withLock { s in
          s.unchoked = false
          s.asked.removeAll()
        }
      case .piece(let piece, let offset, let bytes):
        buckets[index]?.take(bytes.count)
        line?.take(bytes.count)
        let now = Monotonic.now
        let completed = shared.state.withLock { s -> (piece: Int, data: Data?)? in
          let blockIndex = offset / blockSize
          guard offset % blockSize == 0, s.asked.remove(Swarm.key(piece, blockIndex)) != nil, var entry = s.progress[piece],
            entry.blocks.indices.contains(blockIndex)
          else { return nil }
          entry.blocks[blockIndex] = true
          if entry.data != nil, offset + bytes.count <= entry.data!.count { entry.data!.replaceSubrange(offset..<(offset + bytes.count), with: bytes) }
          guard entry.blocks.allSatisfy({ $0 }) else {
            s.progress[piece] = entry
            return nil
          }
          s.progress[piece] = nil
          s.done[piece] = true
          s.haves.append(piece)
          return (piece, entry.data)
        }
        totals.withLock { totals in
          totals.received += Int64(bytes.count)
          if totals.firstReceived == nil { totals.firstReceived = now }
        }
        if let completed {
          let isRight = completed.data.map { fixture.verify(piece: completed.piece, data: $0) } ?? true
          totals.withLock { totals in
            if isRight { totals.piecesCompleted += 1 } else { totals.piecesWrong += 1 }
          }
        }
        shared.wake.signal()
      case .keepAlive, .interested, .notInterested, .request, .cancel, .other:
        break
      }
    }
    shared.state.withLock { $0.closed = true }
    shared.wake.signal()
    stream.close()
    _ = finished.wait(timeout: .now() + 5)
  }
}
