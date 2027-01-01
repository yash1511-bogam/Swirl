import Foundation

/// A datagram that a connection wants to send, once the manager has let go of its lock.
struct UTPDatagram: Sendable {
  var data: Data
  var peer: PeerAddress
  var isPrivate: Bool?
  /// The connection's serial number, to close it if the policy doesn't let its datagrams go.
  var serial: UInt64
  /// A packet-size probe, which goes with the don't-fragment bit, so that a size that doesn't fit is lost instead of cut up.
  var isProbe = false
}

/// What's left to do after a connection was worked on: datagrams to send and waiting callers to resume, outside the lock.
struct UTPOutput {
  var datagrams: [UTPDatagram] = []
  var actions: [@Sendable () -> Void] = []
}

/// How much a read wants.
enum UTPRead: Sendable {
  case exactly(Int)
  case upTo(Int)
}

/// What a connection can tell about itself, for the list of peers and for tests.
struct UTPStatistics: Sendable, Hashable {
  var roundTrip: UTPTime?
  var queuingDelay: UTPTime?
  /// The congestion window and what the peer can take, in bytes.
  var window: Int
  var peerWindow: Int
  /// The largest packet that's sent now, as the MTU search found it.
  var packetSize: Int
  var inFlight: Int
  var packetsSent: Int
  var retransmissions: Int
  var timeouts: Int
}

/// One uTP connection (BEP 29): the state of both directions, without any clock, lock or socket of its own.
///
/// The manager calls it under its lock with the time, and sends and resumes what it leaves in a `UTPOutput` afterwards,
/// so every connection runs on the same timer and tests can run it on a simulated line with a clock of their own.
///
/// - Opening: the opener sends `syn` with its receive ID, the other side answers with `state`, whose sequence number is
///   the one its first data will have (as deployed clients do), and the opener's next packets acknowledge that answer.
///   An incoming connection sends nothing but that answer until then, so a forged sender can't make it send much.
/// - Closing: `fin` takes the next sequence number and goes once everything before it was sent. The other side's stream
///   ends once everything before its `fin` arrived. `reset` ends it at once.
/// - Losses: three later packets acknowledged selectively, or three duplicate acknowledgements, make a packet lost, and it's
///   sent again at once. A timeout sends again what wasn't acknowledged, starting from one packet, and waits twice as
///   long the next time. After `giveUp` timeouts in a row the connection has failed.
final class UTPConnection {
  enum Phase: Sendable, Equatable {
    /// Outgoing, before `open`.
    case idle
    /// Outgoing, its `syn` sent.
    case connecting
    /// Incoming, answered, and waiting for the opener to show that it got the answer.
    case accepted
    case open
    case closed
  }

  /// Timeouts in a row after which the connection has failed.
  static let giveUp = 6
  /// Transmissions of a `syn`.
  static let synTransmissions = 4
  /// Nothing received for this long ends the connection.
  static let idleLimit: UTPTime = 180_000_000
  /// After this long without sending, a `state` keeps routers' mappings open.
  static let keepAlive: UTPTime = 29_000_000
  /// The longest an acknowledgement waits for a second packet to acknowledge at once.
  static let delayedAck: UTPTime = 10_000
  /// How long a connection that the app closed may take to send what's left and to say goodbye.
  static let lingerTime: UTPTime = 30_000_000
  /// What each packet that waits out of order costs beyond its payload, so that tiny packets can't fill memory cheaply.
  static let reorderOverhead = 64

  private struct Sent {
    var sequence: UInt16
    var kind: UTPPacket.Kind
    var payload: Data
    /// A probe's padding, until it's lost and sent again small.
    var padding: [Int]
    var lastSent: UTPTime
    var transmissions = 1
    /// Its size on the wire the last time it went.
    var size: Int
    /// Later packets that were acknowledged since it went last.
    var skipped = 0
    var isAcked = false
    /// Lost and not sent again yet: not counted as on its way.
    var isLost = false
    var isProbe: Bool { !padding.isEmpty }
  }

  private struct Reader {
    var read: UTPRead
    var continuation: CheckedContinuation<Data, any Error>
  }

  let serial: UInt64
  let peer: PeerAddress
  let isOutgoing: Bool
  let isPrivate: Bool?
  let receiveID: UInt16
  let sendID: UInt16
  let created: UTPTime
  private let limits: UTPLimits
  private let memory: UTPMemory?
  private(set) var phase: Phase
  private(set) var failure: ChannelError?
  private(set) var isAppClosed = false

  // Sending
  private var nextSequence: UInt16
  /// The `syn`'s sequence number when outgoing, the answer's when incoming.
  private let firstSequence: UInt16
  private var sent: [Sent] = []
  private var inFlight = 0
  /// Payload bytes kept until they're acknowledged.
  private var keptPayload = 0
  private var unsent = UTPByteQueue()
  private var peerWindow: Int
  private var lastAck: UInt16 = 0
  private var duplicateAcks = 0
  private var timeouts = 0
  /// Times the peer was asked whether its shut window opened, which back off like timeouts but never end the connection.
  private var persisting = 0
  private var finSequence: UInt16?
  private var isFinAcked = false
  private var wantsClose = false
  private var windowProbeAt: UTPTime?
  private var forcesWindowProbe = false
  /// When the pacing lets the next packet go, while it's what holds packets back.
  private var pacedUntil: UTPTime?
  private var connectDeadline: UTPTime?
  private var lingerUntil: UTPTime?
  private(set) var congestion: UTPCongestion
  private(set) var roundTrip = UTPRoundTrip()
  private(set) var path: UTPPathSize
  private var pacer = UTPPacer()

  // Receiving
  private var acknowledged: UInt16 = 0
  private var reorder: [UInt16: Data] = [:]
  private var reorderBytes = 0
  private var inbox = UTPByteQueue()
  private var peerFin: UInt16?
  /// Everything the peer sent arrived, up to its `fin`.
  private var hasEnded = false
  private var replyDelay: UInt32 = 0
  private var unackedPackets = 0
  private var ackAt: UTPTime?
  private var ackNow = false
  private var selectiveAck: Data?
  private var isSelectiveAckStale = false

  private var lastReceived: UTPTime
  private var lastSent: UTPTime
  /// Bytes that came from the peer and went to it, which limit what goes there before it's confirmed.
  private var bytesReceived = 0
  private var bytesSent = 0

  // The app
  private var readers: [Reader] = []
  private var writers: [@Sendable ((any Error)?) -> Void] = []
  private var openers: [CheckedContinuation<Void, any Error>] = []
  private var counter = UTPMemoryCounter()

  private(set) var packetsSent = 0
  private(set) var retransmissions = 0
  private(set) var timeoutCount = 0

  /// An outgoing connection, which `start` opens.
  init(
    outgoing serial: UInt64, to peer: PeerAddress, receiveID: UInt16, firstSequence: UInt16, isPrivate: Bool?, limits: UTPLimits,
    memory: UTPMemory?, now: UTPTime
  ) {
    self.serial = serial
    self.peer = peer
    isOutgoing = true
    self.isPrivate = isPrivate
    self.receiveID = receiveID
    sendID = receiveID &+ 1
    self.firstSequence = firstSequence
    nextSequence = firstSequence
    self.limits = limits
    self.memory = memory
    created = now
    lastReceived = now
    lastSent = now
    phase = .idle
    path = UTPPathSize(limits: .of(peer.family))
    congestion = UTPCongestion(packetSize: UTPPathSize.Limits.of(peer.family).base)
    peerWindow = limits.receiveBuffer
  }

  /// An incoming connection for `syn`. `answer` sends its answer.
  init(
    incoming serial: UInt64, syn: UTPPacket, size: Int, from peer: PeerAddress, firstSequence: UInt16, limits: UTPLimits, memory: UTPMemory?,
    now: UTPTime
  ) {
    self.serial = serial
    self.peer = peer
    isOutgoing = false
    isPrivate = nil
    receiveID = syn.connectionID &+ 1
    sendID = syn.connectionID
    self.firstSequence = firstSequence
    nextSequence = firstSequence
    self.limits = limits
    self.memory = memory
    created = now
    lastReceived = now
    lastSent = now
    phase = .accepted
    path = UTPPathSize(limits: .of(peer.family))
    congestion = UTPCongestion(packetSize: UTPPathSize.Limits.of(peer.family).base)
    peerWindow = min(Int(syn.window), UTPCongestion.largestWindow)
    acknowledged = syn.sequence
    lastAck = firstSequence &- 1
    bytesReceived = size
    if syn.timestamp != 0 { replyDelay = UInt32(truncatingIfNeeded: now) &- syn.timestamp }
  }

  var isClosed: Bool { phase == .closed }
  /// Incoming and not confirmed yet.
  var isHalfOpen: Bool { phase == .accepted }
  var isConnecting: Bool { phase == .connecting }

  var statistics: UTPStatistics {
    UTPStatistics(
      roundTrip: roundTrip.smoothed, queuingDelay: congestion.queuingDelay, window: congestion.window, peerWindow: peerWindow,
      packetSize: path.current, inFlight: inFlight, packetsSent: packetsSent, retransmissions: retransmissions, timeouts: timeoutCount)
  }

  // MARK: Opening

  /// Sends the `syn`, and gives up at `deadline` if no answer came.
  func start(deadline: UTPTime, now: UTPTime, out: inout UTPOutput) {
    guard phase == .idle else { return }
    phase = .connecting
    connectDeadline = deadline
    lastAck = firstSequence &- 1
    let packet = makePacket(.syn, sequence: firstSequence, now: now)
    let size = transmit(packet, now: now, out: &out)
    sent.append(Sent(sequence: firstSequence, kind: .syn, payload: Data(), padding: [], lastSent: now, size: size))
    inFlight += size
    nextSequence = firstSequence &+ 1
  }

  /// Answers the `syn` of an incoming connection, again when it came again, but never with more than it received.
  func answer(now: UTPTime, out: inout UTPOutput) {
    guard phase == .accepted, bytesSent + UTPPacket.headerSize <= limits.amplification * bytesReceived else { return }
    _ = transmit(makePacket(.state, sequence: firstSequence, now: now), now: now, out: &out)
  }

  /// The same `syn` came again: its answer was lost.
  func receivedSynAgain(size: Int, now: UTPTime, out: inout UTPOutput) {
    guard phase == .accepted else { return }
    bytesReceived += size
    lastReceived = now
    answer(now: now, out: &out)
  }

  /// Resumes `continuation` once the connection is open, or when it failed.
  func waitUntilOpen(_ continuation: CheckedContinuation<Void, any Error>, out: inout UTPOutput) {
    switch phase {
    case .open, .accepted: out.actions.append { continuation.resume() }
    case .closed:
      let error = failure ?? .closed
      out.actions.append { continuation.resume(throwing: error) }
    case .idle, .connecting: openers.append(continuation)
    }
  }

  // MARK: Receiving

  func receive(_ packet: UTPPacket, size: Int, now: UTPTime, out: inout UTPOutput) {
    guard phase != .closed, phase != .idle else { return }
    switch packet.kind {
    case .reset:
      // Only from the peer and for this connection's ID, which the sorter checked already.
      return close(ChannelError.refused(String(localized: "The peer ended the connection.")), out: &out)
    case .syn:
      if phase == .accepted, packet.sequence == acknowledged { receivedSynAgain(size: size, now: now, out: &out) }
      return
    case .data, .fin, .state:
      break
    }
    switch phase {
    case .connecting:
      // Only the answer to this `syn` opens it. Its sequence number is the one the first data will have.
      guard packet.kind == .state, packet.acknowledgement == firstSequence else { return }
      acknowledged = packet.sequence &- 1
      phase = .open
      connectDeadline = nil
      let waiting = openers
      openers = []
      for opener in waiting { out.actions.append { opener.resume() } }
    case .accepted:
      // Whoever opened it acknowledges the answer, whose sequence number it could only know by getting it.
      guard UTPSequence.contains(packet.acknowledgement, from: firstSequence &- 1, through: nextSequence &- 1) else { return }
      phase = .open
    case .open, .idle, .closed:
      break
    }
    lastReceived = now
    bytesReceived += size
    if packet.timestamp != 0 {
      replyDelay = UInt32(truncatingIfNeeded: now) &- packet.timestamp
      congestion.noteReverseDelay(replyDelay, at: now)
    }
    acknowledge(packet, now: now)
    guard phase == .open else { return settle(out: &out) }
    switch packet.kind {
    case .data: take(packet.sequence, packet.payload, now: now)
    case .fin: takeFin(packet.sequence)
    case .state, .reset, .syn: break
    }
    settle(out: &out)
    flush(now: now, out: &out)
  }

  private func acknowledge(_ packet: UTPPacket, now: UTPTime) {
    let ack = packet.acknowledgement
    let oldest = sent.first?.sequence ?? nextSequence
    // The peer can only acknowledge what was sent. Anything else is old, or made up.
    guard UTPSequence.contains(ack, from: oldest &- 1, through: nextSequence &- 1) else { return }
    let isNewest = !UTPSequence.precedes(ack, lastAck)
    if isNewest {
      peerWindow = min(Int(packet.window), UTPCongestion.largestWindow)
      if peerWindow >= path.current {
        windowProbeAt = nil
        forcesWindowProbe = false
        // What asked whether the shut window opened was dropped there: it goes again at once.
        if persisting > 0, let index = sent.firstIndex(where: { !$0.isAcked && !$0.isLost }) {
          _ = markLost(index, now: now)
          persisting = 0
        }
      }
    }
    if packet.timestampDifference != 0 { congestion.noteForwardDelay(packet.timestampDifference, at: now) }
    let flight = inFlight
    var newly = 0
    var isCongested = false
    var acked = 0
    while acked < sent.count, !UTPSequence.precedes(ack, sent[acked].sequence) {
      newly += noteAcknowledged(acked, now: now)
      acked += 1
    }
    if acked > 0 { sent.removeFirst(acked) }
    if let mask = packet.selectiveAck {
      var isNew = [Bool](repeating: false, count: sent.count)
      for index in sent.indices {
        let bit = UTPSequence.offset(from: ack &+ 2, to: sent[index].sequence)
        guard bit >= 0 else { continue }
        guard bit < mask.count * 8 else { break }
        if !sent[index].isAcked, packet.isSelectivelyAcknowledged(bit) {
          newly += noteAcknowledged(index, now: now)
          isNew[index] = true
        }
      }
      // A packet that three later ones passed since it was sent last was lost.
      var later = 0
      for index in sent.indices.reversed() {
        if isNew[index] {
          later += 1
        } else if !sent[index].isAcked, !sent[index].isLost, later > 0 {
          sent[index].skipped += later
          if sent[index].skipped >= 3 { isCongested = markLost(index, now: now) || isCongested }
        }
      }
    }
    // Repeated acknowledgements while the peer's window is shut only say that it's still full.
    let isWindowOpen = peerWindow >= path.current
    if newly == 0, ack == lastAck, packet.kind == .state, packet.selectiveAck == nil, isWindowOpen,
      sent.contains(where: { !$0.isAcked && !$0.isLost })
    {
      duplicateAcks += 1
      if duplicateAcks == 3, let first = sent.firstIndex(where: { !$0.isAcked }), !sent[first].isLost {
        isCongested = markLost(first, now: now) || isCongested
      }
    } else if UTPSequence.precedes(lastAck, ack) {
      duplicateAcks = 0
    }
    if isNewest { lastAck = ack }
    if newly > 0 {
      timeouts = 0
      persisting = 0
      congestion.acknowledged(newly, flight: flight, packetSize: path.current)
    }
    if isCongested { congestion.lost(packetSize: path.current, now: now, rtt: roundTrip.smoothed ?? UTPRoundTrip.initialTimeout) }
  }

  /// The packet at `index` arrived. Returns its size if that's news.
  private func noteAcknowledged(_ index: Int, now: UTPTime) -> Int {
    let entry = sent[index]
    guard !entry.isAcked else { return 0 }
    // Only a packet that went once says how long the way takes (Karn).
    if entry.transmissions == 1, now >= entry.lastSent { roundTrip.sample(now - entry.lastSent) }
    if entry.isProbe { path.acknowledged(entry.sequence, now: now) }
    if entry.kind == .fin { isFinAcked = true }
    if !entry.isLost { inFlight -= entry.size }
    keptPayload -= entry.payload.count
    sent[index].isAcked = true
    sent[index].payload = Data()
    return entry.size
  }

  /// Marks the packet at `index` as lost. True if that says the way is congested, which a probe's loss doesn't.
  private func markLost(_ index: Int, now: UTPTime) -> Bool {
    guard !sent[index].isLost, !sent[index].isAcked else { return false }
    sent[index].isLost = true
    inFlight -= sent[index].size
    guard sent[index].isProbe else { return true }
    path.lost(sent[index].sequence, now: now)
    // It carries nothing, so it can go again without its padding.
    sent[index].padding = []
    return false
  }

  private func take(_ sequence: UInt16, _ payload: Data, now: UTPTime) {
    if let peerFin, !UTPSequence.precedes(sequence, peerFin) { return }
    let distance = UTPSequence.offset(from: acknowledged, to: sequence)
    // One that came again: the acknowledgement for it may have been lost.
    guard distance > 0 else {
      ackNow = true
      return
    }
    guard distance <= limits.reorderPackets + 1 else { return }
    if distance == 1 {
      guard hasRoom(for: isAppClosed ? 0 : payload.count) else {
        // The window says why: the peer waits until it opens.
        ackNow = true
        return
      }
      deliver(payload)
      acknowledged = sequence
      while let next = reorder.removeValue(forKey: acknowledged &+ 1) {
        reorderBytes -= next.count + Self.reorderOverhead
        deliver(next)
        acknowledged &+= 1
      }
      if let peerFin, acknowledged &+ 1 == peerFin {
        acknowledged = peerFin
        hasEnded = true
        ackNow = true
      }
      isSelectiveAckStale = true
      unackedPackets += 1
      if unackedPackets >= 2 || !reorder.isEmpty {
        ackNow = true
      } else if ackAt == nil {
        ackAt = now + Self.delayedAck
      }
    } else {
      guard reorder[sequence] == nil else {
        ackNow = true
        return
      }
      let cost = payload.count + Self.reorderOverhead
      guard reorder.count < limits.reorderPackets, hasRoom(for: cost) else { return }
      reorder[sequence] = payload
      reorderBytes += cost
      isSelectiveAckStale = true
      ackNow = true
    }
  }

  private func takeFin(_ sequence: UInt16) {
    ackNow = true
    guard peerFin == nil else { return }
    let distance = UTPSequence.offset(from: acknowledged, to: sequence)
    guard distance > 0, distance <= limits.reorderPackets + 1 else { return }
    peerFin = sequence
    // Nothing comes after it.
    for (key, value) in reorder where !UTPSequence.precedes(key, sequence) {
      reorder[key] = nil
      reorderBytes -= value.count + Self.reorderOverhead
    }
    if distance == 1 {
      acknowledged = sequence
      hasEnded = true
    }
    isSelectiveAckStale = true
  }

  /// Whether `bytes` more fit in the receive buffer and in memory.
  private func hasRoom(for bytes: Int) -> Bool {
    guard inbox.count + reorderBytes + bytes <= limits.receiveBuffer else { return false }
    return counter.cover(needed + bytes, in: memory)
  }

  private func deliver(_ payload: Data) {
    guard !isAppClosed else { return }
    inbox.append(payload)
  }

  /// Bytes that this connection keeps in memory.
  private var needed: Int { unsent.count + keptPayload + inbox.count + reorderBytes }

  /// What's left of the receive buffer, which the peer may send.
  private var window: Int { isAppClosed ? limits.receiveBuffer : max(limits.receiveBuffer - inbox.count - reorderBytes, 0) }

  // MARK: The app

  /// What arrived, up to `maximum` bytes, without waiting, for callers that poll instead of waiting.
  func takeAvailable(upTo maximum: Int, now: UTPTime, out: inout UTPOutput) -> Data {
    guard readers.isEmpty, !isAppClosed, phase != .closed else { return Data() }
    let hadWindow = window
    let data = inbox.take(maximum)
    if hadWindow < path.current, window >= path.current { ackNow = true }
    settle(out: &out)
    flush(now: now, out: &out)
    return data
  }

  /// Everything the peer sent was read: its stream ended.
  var hasReachedEnd: Bool { hasEnded && inbox.isEmpty }

  func read(_ read: UTPRead, _ continuation: CheckedContinuation<Data, any Error>, now: UTPTime, out: inout UTPOutput) {
    if phase == .closed || isAppClosed {
      let error = failure ?? .closed
      return out.actions.append { continuation.resume(throwing: error) }
    }
    readers.append(Reader(read: read, continuation: continuation))
    settle(out: &out)
    flush(now: now, out: &out)
  }

  func write(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void, now: UTPTime, out: inout UTPOutput) {
    guard phase != .closed, !isAppClosed else {
      let error = failure ?? .closed
      return out.actions.append { completion(error) }
    }
    unsent.append(data)
    writers.append(completion)
    settle(out: &out)
    flush(now: now, out: &out)
  }

  /// The app is done with it: what's written still goes, then `fin`. Readers and writers that wait fail.
  func closeByApp(now: UTPTime, out: inout UTPOutput) {
    guard !isAppClosed else { return }
    isAppClosed = true
    let waiting = readers, writing = writers, opening = openers
    readers = []
    writers = []
    openers = []
    for reader in waiting { out.actions.append { reader.continuation.resume(throwing: ChannelError.closed) } }
    for writer in writing { out.actions.append { writer(ChannelError.closed) } }
    for opener in opening { out.actions.append { opener.resume(throwing: ChannelError.closed) } }
    inbox.removeAll()
    switch phase {
    case .idle, .accepted:
      // Nothing goes to someone who hasn't shown yet that they asked for it.
      close(nil, out: &out)
    case .connecting:
      _ = transmit(makePacket(.reset, sequence: nextSequence, now: now), now: now, out: &out)
      close(nil, out: &out)
    case .open:
      wantsClose = true
      lingerUntil = now + Self.lingerTime
      flush(now: now, out: &out)
    case .closed:
      break
    }
  }

  /// Hands what arrived to waiting readers, in order, and lets writers go on while there's room.
  private func settle(out: inout UTPOutput) {
    let hadWindow = window
    while let reader = readers.first {
      let wanted: Int
      switch reader.read {
      case .exactly(let count): wanted = max(count, 1)
      case .upTo: wanted = 1
      }
      if inbox.count >= wanted {
        let count: Int
        switch reader.read {
        case .exactly(let exact): count = exact
        case .upTo(let maximum): count = min(maximum, inbox.count)
        }
        let data = inbox.take(count)
        readers.removeFirst()
        out.actions.append { reader.continuation.resume(returning: data) }
      } else if hasEnded || phase == .closed {
        let error = phase == .closed ? failure ?? .closed : .closed
        readers.removeFirst()
        out.actions.append { reader.continuation.resume(throwing: error) }
      } else {
        break
      }
    }
    // A window that opened by a packet or more after it was nearly shut is worth telling at once.
    if hadWindow < path.current, window >= path.current { ackNow = true }
    let isCounted = counter.cover(needed, in: memory)
    while !writers.isEmpty, isCounted, unsent.count + keptPayload <= limits.sendBuffer {
      let writer = writers.removeFirst()
      out.actions.append { writer(nil) }
    }
  }

  // MARK: Sending

  /// Sends what may go now: lost packets again, new data as far as the windows and the pacing let it, `fin` once
  /// everything was sent, and an acknowledgement of its own when nothing else carried it.
  func flush(now: UTPTime, out: inout UTPOutput) {
    guard phase == .open else { return }
    let before = out.datagrams.count
    let limit = min(congestion.window, peerWindow)
    // Lost packets first, but one always, so that a window smaller than a packet doesn't stop everything.
    for index in sent.indices where sent[index].isLost && !sent[index].isAcked {
      guard pacer.allows(now), inFlight == 0 || inFlight + sent[index].size <= max(congestion.window, path.current) else { break }
      resend(index, now: now, out: &out)
    }
    while !unsent.isEmpty, sent.count < limits.packetsInFlight, pacer.allows(now) {
      if roundTrip.smoothed != nil, let size = path.probeSize(at: now) {
        if inFlight + size <= limit {
          sendProbe(size: size, now: now, out: &out)
          continue
        }
        // Data would always take the room first: it waits for the next acknowledgement, which makes room for the probe.
        if inFlight > 0 { break }
      }
      let room = min(limit - inFlight, path.current) - UTPPacket.headerSize
      var count = min(unsent.count, path.current - UTPPacket.headerSize)
      if forcesWindowProbe, inFlight == 0 {
        // The peer said it can't take more. One packet asks again.
        forcesWindowProbe = false
      } else if room < count {
        // A small piece only when nothing else is on its way, so that the window isn't spent on tiny packets.
        guard room > 0, inFlight == 0 || room >= count / 2 else {
          if inFlight == 0, peerWindow - inFlight < count + UTPPacket.headerSize, windowProbeAt == nil {
            windowProbeAt = now + roundTrip.timeout(backoff: timeouts + persisting)
          }
          break
        }
        count = room
      }
      sendData(unsent.take(count), now: now, out: &out)
    }
    if wantsClose, unsent.isEmpty, finSequence == nil, sent.count < limits.packetsInFlight {
      let sequence = nextSequence
      let size = transmit(makePacket(.fin, sequence: sequence, now: now), now: now, out: &out)
      sent.append(Sent(sequence: sequence, kind: .fin, payload: Data(), padding: [], lastSent: now, size: size))
      inFlight += size
      finSequence = sequence
      nextSequence &+= 1
    }
    let isAckDue = ackNow || ackAt.map { $0 <= now } ?? false
    if isAckDue, out.datagrams.count == before || !reorder.isEmpty {
      _ = transmit(makePacket(.state, sequence: nextSequence, now: now, selectively: true), now: now, out: &out)
    }
    // Only the pacing holds back what's left: the timer comes back for it.
    let hasWork = !unsent.isEmpty || sent.contains { $0.isLost && !$0.isAcked }
    pacedUntil = hasWork && !pacer.allows(now) ? pacer.next : nil
    finishIfDone(now: now, out: &out)
  }

  private func sendData(_ payload: Data, now: UTPTime, out: inout UTPOutput) {
    let sequence = nextSequence
    let size = transmit(makePacket(.data, sequence: sequence, now: now, payload: payload), now: now, out: &out)
    sent.append(Sent(sequence: sequence, kind: .data, payload: payload, padding: [], lastSent: now, size: size))
    inFlight += size
    keptPayload += payload.count
    nextSequence &+= 1
    pacer.sent(size, at: now, window: congestion.window, rtt: roundTrip.smoothed, isInSlowStart: congestion.isInSlowStart)
  }

  /// An empty data packet, padded to `size`.
  private func sendProbe(size: Int, now: UTPTime, out: inout UTPOutput) {
    let sequence = nextSequence
    let padding = UTPPacket.paddingBlocks(filling: size - UTPPacket.headerSize)
    let wire = transmit(makePacket(.data, sequence: sequence, now: now, padding: padding), now: now, out: &out)
    sent.append(Sent(sequence: sequence, kind: .data, payload: Data(), padding: padding, lastSent: now, size: wire))
    inFlight += wire
    nextSequence &+= 1
    path.sent(UTPPathSize.Probe(size: wire, sequence: sequence))
    pacer.sent(wire, at: now, window: congestion.window, rtt: roundTrip.smoothed, isInSlowStart: congestion.isInSlowStart)
  }

  private func resend(_ index: Int, now: UTPTime, out: inout UTPOutput) {
    let entry = sent[index]
    // A large packet that never gets through says that the way doesn't take packets that large anymore.
    if entry.transmissions >= UTPPathSize.blackHoleTransmissions, entry.size > path.limits.base { path.blackHole(size: entry.size, now: now) }
    let packet = makePacket(entry.kind, sequence: entry.sequence, now: now, payload: entry.payload, padding: entry.padding)
    let size = transmit(packet, now: now, out: &out)
    sent[index].transmissions += 1
    sent[index].lastSent = now
    sent[index].isLost = false
    sent[index].skipped = 0
    sent[index].size = size
    inFlight += size
    retransmissions += 1
    pacer.sent(size, at: now, window: congestion.window, rtt: roundTrip.smoothed, isInSlowStart: congestion.isInSlowStart)
  }

  private func makePacket(
    _ kind: UTPPacket.Kind, sequence: UInt16, now: UTPTime, payload: Data = Data(), padding: [Int] = [], selectively: Bool = false
  ) -> UTPPacket {
    if selectively, isSelectiveAckStale {
      selectiveAck = reorder.isEmpty ? nil : UTPPacket.makeSelectiveAck(after: acknowledged, received: reorder.keys)
      isSelectiveAckStale = false
    }
    return UTPPacket(
      kind: kind, connectionID: kind == .syn ? receiveID : sendID, timestamp: UInt32(truncatingIfNeeded: now),
      timestampDifference: replyDelay, window: UInt32(window), sequence: sequence, acknowledgement: kind == .syn ? 0 : acknowledged,
      selectiveAck: selectively ? selectiveAck : nil, padding: padding, payload: payload)
  }

  /// Leaves the packet for sending. Every packet carries the latest acknowledgement, so none is due afterwards.
  private func transmit(_ packet: UTPPacket, now: UTPTime, out: inout UTPOutput) -> Int {
    let data = packet.encoded()
    out.datagrams.append(UTPDatagram(data: data, peer: peer, isPrivate: isPrivate, serial: serial, isProbe: !packet.padding.isEmpty))
    lastSent = now
    bytesSent += data.count
    packetsSent += 1
    if packet.kind == .state || packet.kind != .syn && reorder.isEmpty {
      ackNow = false
      ackAt = nil
      unackedPackets = 0
    }
    return data.count
  }

  // MARK: Timers

  /// The next time `tick` has something to do: `soon` for sending, retransmitting and acknowledging, and `later` for what
  /// can wait a second or two, so that the timers of many connections fall together.
  func deadlines() -> (soon: UTPTime?, later: UTPTime?) {
    var soon: UTPTime?
    var later: UTPTime?
    func early(_ time: UTPTime?) { if let time { soon = min(soon ?? time, time) } }
    func late(_ time: UTPTime?) { if let time { later = min(later ?? time, time) } }
    switch phase {
    case .closed, .idle: return (nil, nil)
    case .accepted: late(created + limits.halfOpenTime)
    case .connecting: late(connectDeadline)
    case .open:
      late(lastReceived + Self.idleLimit)
      late(lastSent + Self.keepAlive)
      late(lingerUntil)
      early(windowProbeAt)
      early(ackAt)
      early(pacedUntil)
      if ackNow { early(0) }
    }
    if let oldest = sent.first(where: { !$0.isAcked && !$0.isLost }) { early(oldest.lastSent + roundTrip.timeout(backoff: timeouts + persisting)) }
    return (soon, later)
  }

  func tick(now: UTPTime, out: inout UTPOutput) {
    switch phase {
    case .closed, .idle:
      return
    case .accepted:
      // Nobody who got the answer came back: drop it without a word.
      if now >= created + limits.halfOpenTime { close(ChannelError.timedOut, out: &out) }
      return
    case .connecting:
      if let connectDeadline, now >= connectDeadline { return close(ChannelError.timedOut, out: &out) }
    case .open:
      if now >= lastReceived + Self.idleLimit { return close(ChannelError.timedOut, out: &out) }
      if let lingerUntil, now >= lingerUntil {
        // It took too long to say goodbye.
        _ = transmit(makePacket(.reset, sequence: nextSequence, now: now), now: now, out: &out)
        return close(nil, out: &out)
      }
      if let windowProbeAt, now >= windowProbeAt {
        self.windowProbeAt = nil
        forcesWindowProbe = true
      }
      if now >= lastSent + Self.keepAlive { ackNow = true }
    }
    if let index = sent.firstIndex(where: { !$0.isAcked && !$0.isLost }), now >= sent[index].lastSent + roundTrip.timeout(backoff: timeouts + persisting) {
      timedOut(index, now: now, out: &out)
      guard phase != .closed else { return }
    }
    flush(now: now, out: &out)
  }

  private func timedOut(_ index: Int, now: UTPTime, out: inout UTPOutput) {
    timeoutCount += 1
    if sent[index].kind == .syn {
      guard sent[index].transmissions < Self.synTransmissions else { return close(ChannelError.timedOut, out: &out) }
      timeouts += 1
      inFlight -= sent[index].size
      return resend(index, now: now, out: &out)
    }
    if sent[index].isProbe {
      // Its loss says nothing about congestion. It goes again without its padding.
      _ = markLost(index, now: now)
      return
    }
    // The peer answered since, but said it can't take more: this asked whether it can now, and it's asked again later.
    if peerWindow < sent[index].size, lastReceived >= sent[index].lastSent {
      persisting += 1
      _ = markLost(index, now: now)
      return
    }
    timeouts += 1
    guard timeouts < Self.giveUp else { return close(ChannelError.timedOut, out: &out) }
    congestion.timedOut(packetSize: path.current, now: now)
    // Everything still on its way counts as lost. What the peer said it has stays as it is.
    for other in sent.indices where !sent[other].isAcked && !sent[other].isLost { _ = markLost(other, now: now) }
    pacer.reset()
  }

  /// Ends it gracefully once `fin` was acknowledged and the peer's stream ended too, or after `lingerTime`.
  private func finishIfDone(now: UTPTime, out: inout UTPOutput) {
    guard phase == .open, wantsClose, finSequence != nil, isFinAcked, hasEnded else { return }
    close(nil, out: &out)
  }

  /// Ends the connection. Whoever waits hears `error`, or that it's closed.
  func close(_ error: ChannelError?, out: inout UTPOutput) {
    guard phase != .closed else { return }
    phase = .closed
    failure = error
    let failed = error ?? .closed
    let waiting = readers, writing = writers, opening = openers
    readers = []
    writers = []
    openers = []
    for reader in waiting { out.actions.append { reader.continuation.resume(throwing: failed) } }
    for writer in writing { out.actions.append { writer(failed) } }
    for opener in opening { out.actions.append { opener.resume(throwing: failed) } }
    sent = []
    reorder = [:]
    reorderBytes = 0
    inbox.removeAll()
    unsent.removeAll()
    keptPayload = 0
    inFlight = 0
    counter.releaseAll()
  }

  /// Ends the connection at once, telling the peer if it has shown that it's there.
  func reset(now: UTPTime, out: inout UTPOutput) {
    if phase == .open || phase == .connecting { _ = transmit(makePacket(.reset, sequence: nextSequence, now: now), now: now, out: &out) }
    close(ChannelError.closed, out: &out)
  }

  /// Another route: what was measured says nothing anymore.
  func routeChanged(now: UTPTime) {
    path.routeChanged(now: now)
    congestion.routeChanged(packetSize: path.current)
    pacer.reset()
  }
}
