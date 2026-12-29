import Foundation
import Synchronization

/// Limits the total number of peer connections across the session.
final class ConnectionBudget: Sendable {
  private let state: Mutex<(used: Int, limit: Int)>

  init(limit: Int) { state = Mutex((0, limit)) }

  func setLimit(_ limit: Int) { state.withLock { $0.limit = max(limit, 1) } }

  func reserve() -> Bool {
    state.withLock { s in
      guard s.used < s.limit else { return false }
      s.used += 1
      return true
    }
  }

  func release() { state.withLock { $0.used = max($0.used - 1, 0) } }
  var used: Int { state.withLock { $0.used } }
}

/// Limits connections that haven't said yet what they want. Otherwise a single computer could take up all of them by
/// connecting again and again without a word.
final class Doorway: Sendable {
  private let waiting = Mutex<[String: Int]>([:])
  static let total = 60, fromOneHost = 6

  func enter(_ host: String) -> Bool {
    waiting.withLock {
      guard $0.values.reduce(0, +) < Self.total, $0[host, default: 0] < Self.fromOneHost else { return false }
      $0[host, default: 0] += 1
      return true
    }
  }

  func leave(_ host: String) {
    waiting.withLock { $0[host] = $0[host].flatMap { $0 > 1 ? $0 - 1 : nil } }
  }
}

/// Serializes writes to one peer so messages always leave in the order they were queued.
///
/// Someone may ask for a lot and never read any of it. Blocks therefore wait for room, and whoever lets even the small
/// messages pile up is disconnected.
final class PeerOutbox: Sendable {
  /// Enough to keep a fast connection busy.
  static let comfortable = 1 << 20
  static let limit = 8 << 20

  private struct State {
    var queued = 0
    var isClosed = false
    var waiting: [CheckedContinuation<Bool, Never>] = []
  }
  private let state = Mutex(State())
  private let continuation: AsyncStream<Data>.Continuation
  private let transport: PeerTransport
  private let task = Mutex<Task<Void, Never>?>(nil)

  init(transport: PeerTransport) {
    let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
    self.continuation = continuation
    self.transport = transport
    let writing = Task.detached(priority: .utility) { [weak self] in
      for await data in stream {
        do { try await transport.write(data) } catch { break }
        self?.sent(data.count)
      }
      self?.close()
    }
    task.withLock { $0 = writing }
  }

  func send(_ message: PeerMessage) { sendRaw(message.encoded()) }

  /// Queues bytes that are not a length-prefixed message (the handshake).
  func sendRaw(_ data: Data) {
    let isTooMuch = state.withLock {
      $0.queued += data.count
      return $0.queued > Self.limit
    }
    // Closing the connection ends what's reading from it, and that disconnects the peer.
    if isTooMuch { return transport.close() }
    continuation.yield(data)
  }

  /// Waits until there's room for more. False once the connection is closed.
  func waitForRoom() async -> Bool {
    await withCheckedContinuation { continuation in
      let answer: Bool? = state.withLock {
        if $0.isClosed { return false }
        if $0.queued < Self.comfortable { return true }
        $0.waiting.append(continuation)
        return nil
      }
      if let answer { continuation.resume(returning: answer) }
    }
  }

  var queued: Int { state.withLock { $0.queued } }

  private func sent(_ count: Int) {
    let ready = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
      state.queued -= count
      guard state.queued < Self.comfortable else { return [] }
      defer { state.waiting = [] }
      return state.waiting
    }
    for one in ready { one.resume(returning: true) }
  }

  func close() {
    continuation.finish()
    task.withLock { $0?.cancel() }
    let waiting = state.withLock { state in
      state.isClosed = true
      defer { state.waiting = [] }
      return state.waiting
    }
    for one in waiting { one.resume(returning: false) }
  }
}

/// Per-connection protocol state. Owned and mutated only by its `TorrentController` actor.
final class PeerSession {
  let key: PeerKey
  let transport: PeerTransport
  let outbox: PeerOutbox
  let address: PeerAddress
  let isIncoming: Bool
  let source: PeerSource
  let peerID: Data
  let handshake: Handshake
  let connectedAt = Date()
  var client: String
  var extensions: ExtensionHandshake?
  var bitfield: Bitfield?
  var pendingBitfield: Data?
  var pendingHaveAll: Bool?
  var pendingHaves: [Int] = []

  var amChoking = true
  var amInterested = false
  var peerChoking = true
  var peerInterested = false
  var snubbed = false

  var outstanding: [BlockRequest: ContinuousClock.Instant] = [:]
  var uploadQueue: [BlockRequest] = []
  var isUploading = false
  var downloadMeter = SpeedMeter()
  var uploadMeter = SpeedMeter()
  var downloaded: Int64 = 0
  var uploaded: Int64 = 0
  var lastReceived = ContinuousClock.now
  var lastSent = ContinuousClock.now
  var lastPiece = ContinuousClock.now
  var hashFailures = 0
  var metadataRequests: [Int: ContinuousClock.Instant] = [:]
  /// Hashes this peer said it doesn't have, and how many it asked for since the last tick.
  var refusedHashes: Set<PieceLayerRequests.Part> = []
  var hashesAsked = 0
  var pexSent: Set<PeerAddress> = []
  var readTask: Task<Void, Never>?

  init(key: PeerKey, transport: PeerTransport, address: PeerAddress, isIncoming: Bool, source: PeerSource, handshake: Handshake)
  {
    self.key = key
    self.transport = transport
    self.address = address
    self.isIncoming = isIncoming
    self.source = source
    self.handshake = handshake
    peerID = handshake.peerID
    client = PeerIdentity.clientName(for: handshake.peerID)
    outbox = PeerOutbox(transport: transport)
  }

  var supportsFast: Bool { handshake.supportsFastExtension }
  var isSeed: Bool { bitfield?.isComplete ?? (pendingHaveAll == true) }

  /// The address other peers can reach this peer at (for PEX).
  var connectableAddress: PeerAddress? {
    if !isIncoming { return address }
    guard let port = extensions?.listenPort else { return nil }
    return PeerAddress(host: address.host, port: port)
  }

  /// How many requests to keep in flight: enough to cover ~3 seconds at the current rate.
  func requestQueueDepth() -> Int {
    var meter = downloadMeter
    let rate = meter.rate()
    let byRate = Int(rate * 3 / Double(PiecePicker.blockSize)) + 4
    let limit = extensions?.requestQueueLength ?? 250
    return min(max(byRate, snubbed ? 1 : 8), limit, 500)
  }

  func send(_ message: PeerMessage) {
    lastSent = .now
    outbox.send(message)
  }

  func close() {
    readTask?.cancel()
    outbox.close()
    transport.close()
  }
}
