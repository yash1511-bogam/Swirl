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
/// messages pile up is disconnected. How much room a peer gets depends on how fast it really takes what it's sent: a slow
/// one gets a short queue and a fast one a long one, so memory goes where it keeps something moving. Blocks are counted in
/// their transfer's memory, as the copies that are sent, until they've been written.
final class PeerOutbox: Sendable {
  /// What a peer gets before it has shown how fast it takes things. Enough to keep a fast connection busy.
  static let comfortable = 1 << 20
  /// The least and the most that may wait for a peer once its speed is known.
  static let shortest = 128 << 10
  static let longest = 8 << 20
  /// What waits is about this many seconds of what the peer takes.
  static let seconds = 2.0
  /// Beyond this not even small messages are queued: the peer doesn't read.
  static let limit = longest + (1 << 20)
  /// A block's message is this much longer than the block.
  static let blockOverhead = 13

  private struct Outgoing: Sendable {
    var data: Data
    /// The memory it's counted in, which goes back once it's written.
    var hold: MemoryHold?
  }

  private struct State {
    var queued = 0
    var isClosed = false
    var waiting: [CheckedContinuation<Bool, Never>] = []
    /// What the peer took, and since when it's been measured.
    var taken = SpeedMeter()
    var since: TimeInterval?
    /// Blocks that wait for room in memory, which closing ends.
    var memoryWaits: [UInt64: Task<MemoryHold?, Never>] = [:]
    var next: UInt64 = 0
  }
  private let state = Mutex(State())
  private let continuation: AsyncStream<Outgoing>.Continuation
  private let transport: PeerTransport
  private let task = Mutex<Task<Void, Never>?>(nil)

  init(transport: PeerTransport) {
    let (stream, continuation) = AsyncStream<Outgoing>.makeStream(bufferingPolicy: .unbounded)
    self.continuation = continuation
    self.transport = transport
    let writing = Task.detached(priority: .utility) { [weak self] in
      for await item in stream {
        do { try await transport.write(item.data) } catch { break }
        item.hold?.release()
        self?.sent(item.data.count)
      }
      self?.close()
    }
    task.withLock { $0 = writing }
  }

  func send(_ message: PeerMessage) { sendRaw(message.encoded()) }

  /// Queues a message whose memory was taken with `room(for:in:)`. It's given back once the message is written.
  func send(_ message: PeerMessage, counted hold: MemoryHold?) { queue(message.encoded(), hold) }

  /// Queues bytes that are not a length-prefixed message (the handshake).
  func sendRaw(_ data: Data) { queue(data, nil) }

  private func queue(_ data: Data, _ hold: MemoryHold?) {
    let isTooMuch = state.withLock {
      $0.queued += data.count
      return $0.queued > Self.limit
    }
    // Closing the connection ends what's reading from it, and that disconnects the peer.
    if isTooMuch { return transport.close() }
    continuation.yield(Outgoing(data: data, hold: hold))
  }

  /// How much may wait for this peer now.
  var depth: Int { state.withLock { Self.depth(&$0, now: SpeedMeter.now) } }

  /// About two seconds of what the peer took lately, once that's been measured for as long.
  private static func depth(_ s: inout State, now: TimeInterval) -> Int {
    depth(rate: s.taken.rate(at: now), measuredFor: s.since.map { now - $0 } ?? 0)
  }

  /// What may wait for a peer that took `rate` bytes a second, measured for so many seconds.
  static func depth(rate: Double, measuredFor seconds: TimeInterval) -> Int {
    guard seconds >= Self.seconds, rate.isFinite else { return comfortable }
    return Int(min(max(rate * Self.seconds, Double(shortest)), Double(longest)))
  }

  /// Waits until there's room for more. False once the connection is closed.
  func waitForRoom() async -> Bool {
    await withCheckedContinuation { continuation in
      let answer: Bool? = state.withLock {
        if $0.isClosed { return false }
        let depth = Self.depth(&$0, now: SpeedMeter.now)
        if $0.queued < depth { return true }
        $0.waiting.append(continuation)
        return nil
      }
      if let answer { continuation.resume(returning: answer) }
    }
  }

  /// Waits until there's room for `bytes` more, both for this peer and in the transfer's memory, and counts them there.
  /// Nil once the connection is closed or the transfer has stopped.
  func room(for bytes: Int, in memory: TransferMemory) async -> MemoryHold? {
    guard await waitForRoom() else { return nil }
    if let hold = memory.takeNow(bytes, as: .peers) { return hold }
    // It waits its turn, unless the connection closes first.
    let waiting = Task { await memory.take(bytes, as: .peers) }
    let id = state.withLock { s -> UInt64? in
      guard !s.isClosed else { return nil }
      defer { s.next += 1 }
      s.memoryWaits[s.next] = waiting
      return s.next
    }
    guard let id else {
      waiting.cancel()
      return nil
    }
    let hold = await withTaskCancellationHandler { await waiting.value } onCancel: { waiting.cancel() }
    let isClosed = state.withLock { s -> Bool in
      s.memoryWaits[id] = nil
      return s.isClosed
    }
    if isClosed {
      hold?.release()
      return nil
    }
    return hold
  }

  var queued: Int { state.withLock { $0.queued } }

  private func sent(_ count: Int) {
    let ready = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
      let now = SpeedMeter.now
      state.queued -= count
      if state.since == nil { state.since = now }
      state.taken.record(count, at: now)
      let depth = Self.depth(&state, now: now)
      guard state.queued < depth else { return [] }
      defer { state.waiting = [] }
      return state.waiting
    }
    for one in ready { one.resume(returning: true) }
  }

  func close() {
    continuation.finish()
    task.withLock { $0?.cancel() }
    let (waiting, memoryWaits) = state.withLock { state in
      state.isClosed = true
      defer {
        state.waiting = []
        state.memoryWaits = [:]
      }
      return (state.waiting, Array(state.memoryWaits.values))
    }
    for one in waiting { one.resume(returning: false) }
    for one in memoryWaits { one.cancel() }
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
  /// Allowed-fast pieces, suggestions, what it heard of, and how soon it answers: see PeerWire.swift.
  var wire = PeerWire()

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

  /// How many requests to keep in flight: enough to cover the time it takes at the speed it sends now, and never more than
  /// it says it takes (`RequestPacing`).
  func requestQueueDepth() -> Int {
    var meter = downloadMeter
    return RequestPacing.depth(rate: meter.rate(), shortestDelay: wire.delay.shortest, stated: extensions?.requestQueueLength, snubbed: snubbed)
  }

  func send(_ message: PeerMessage) {
    lastSent = .now
    outbox.send(message)
  }

  /// Sends a block whose memory is counted, until it's written.
  func send(_ message: PeerMessage, counted hold: MemoryHold?) {
    lastSent = .now
    outbox.send(message, counted: hold)
  }

  func close() {
    readTask?.cancel()
    outbox.close()
    transport.close()
  }
}
