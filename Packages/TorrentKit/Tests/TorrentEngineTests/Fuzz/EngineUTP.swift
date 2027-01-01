import Foundation
import Synchronization
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: uTP packets

  /// One datagram as uTP reads it (BEP 29), and the same bytes as numbers for what this side makes: a selective
  /// acknowledgement and a probe's padding. A packet that's read writes back as one that reads the same, the shared socket
  /// takes it for uTP, and only data carries a payload, which is what came after the extensions.
  static func utpPacket(_ input: Data) throws {
    if let packet = UTPPacket.parse(input) {
      guard packet.kind == .data || packet.payload.isEmpty else { throw Violation("a \(packet.kind) packet was taken with a payload") }
      guard input.suffix(packet.payload.count) == packet.payload else { throw Violation("a packet's payload isn't what came after its extensions") }
      if let mask = packet.selectiveAck, mask.count < 4 || mask.count % 4 != 0 {
        throw Violation("a selective acknowledgement of \(mask.count) bytes was taken")
      }
      let written = packet.encoded()
      guard written.count == packet.size, written.count <= input.count, UTPPacket.parse(written) == packet else {
        throw Violation("a \(packet.kind) packet doesn't read back the same once written")
      }
      guard DatagramSorter.kind(of: input) == .utp(type: packet.kind.rawValue, connectionID: packet.connectionID) else {
        throw Violation("a packet that uTP reads isn't taken for uTP by the shared socket")
      }
    }
    var bytes = Bytes(input)
    let ack = bytes.word()
    let received = (0..<bytes.number(below: 64)).map { _ in ack &+ bytes.word() % 600 }
    let marked = received.map { UTPSequence.offset(from: ack &+ 2, to: $0) }.filter { $0 >= 0 && $0 < UTPPacket.largestSelectiveAck * 8 }
    if let mask = UTPPacket.makeSelectiveAck(after: ack, received: received) {
      guard mask.count >= 4, mask.count % 4 == 0, mask.count <= UTPPacket.largestSelectiveAck else {
        throw Violation("a selective acknowledgement of \(mask.count) bytes was made")
      }
      let packet = UTPPacket(
        kind: .state, connectionID: 1, timestamp: 0, timestampDifference: 0, window: 0, sequence: 0, acknowledgement: ack, selectiveAck: mask)
      for bit in 0..<(mask.count * 8) where packet.isSelectivelyAcknowledged(bit) != marked.contains(bit) {
        throw Violation("a selective acknowledgement after \(ack) is wrong about packet \(ack &+ 2 &+ UInt16(bit))")
      }
      guard UTPPacket.parse(packet.encoded()) == packet else { throw Violation("a selective acknowledgement that was made doesn't read back") }
    } else if !marked.isEmpty {
      throw Violation("no selective acknowledgement was made for packets right after \(ack)")
    }
    let fill = bytes.number(below: 8_200)
    let blocks = UTPPacket.paddingBlocks(filling: fill)
    let total = blocks.reduce(0) { $0 + 2 + $1 }
    guard fill >= 6 || blocks.isEmpty, blocks.allSatisfy({ (4...252).contains($0) && $0 % 4 == 0 }), blocks.isEmpty || (fill - 6...fill).contains(total) else {
      throw Violation("padding for \(fill) bytes came as \(blocks)")
    }
    let probe = UTPPacket(
      kind: .data, connectionID: 9, timestamp: 0, timestampDifference: 0, window: 0, sequence: ack, acknowledgement: 0, padding: blocks)
    if probe.size <= UDPMultiplexer.largestDatagram, blocks.count <= UTPPacket.largestChain {
      guard let parsed = UTPPacket.parse(probe.encoded()), parsed.kind == .data, parsed.payload.isEmpty, probe.encoded().count == probe.size else {
        throw Violation("a probe padded with \(blocks.count) blocks doesn't read as an empty data packet")
      }
    }
  }

  static var utpPacketSeeds: [Data] {
    let mask = UTPPacket.makeSelectiveAck(after: 100, received: [102, 109, 140])
    let packets = [
      UTPPacket(kind: .syn, connectionID: 0x1234, timestamp: 1, timestampDifference: 0, window: 1 << 20, sequence: 7, acknowledgement: 0),
      UTPPacket(
        kind: .data, connectionID: 0xFFFF, timestamp: .max, timestampDifference: 12_345, window: 0, sequence: 65_535, acknowledgement: 100,
        selectiveAck: mask, payload: Data("hello".utf8)),
      UTPPacket(kind: .state, connectionID: 0, timestamp: 9, timestampDifference: 8, window: 7, sequence: 6, acknowledgement: 5, selectiveAck: mask),
      UTPPacket(kind: .fin, connectionID: 1, timestamp: 2, timestampDifference: 3, window: 4, sequence: 5, acknowledgement: 6),
      UTPPacket(kind: .reset, connectionID: 2, timestamp: 3, timestampDifference: 4, window: 5, sequence: 6, acknowledgement: 7),
      UTPPacket(
        kind: .data, connectionID: 3, timestamp: 0, timestampDifference: 0, window: 0, sequence: 1, acknowledgement: 0,
        padding: UTPPacket.paddingBlocks(filling: 1_400)),
    ]
    // An extension of a kind nobody knows, which is skipped by its length.
    var unknown = packets[3].encoded()
    unknown[1] = 9
    unknown.insert(contentsOf: [0, 3, 1, 2, 3], at: 20)
    return packets.map { $0.encoded() } + [unknown, Data([0x41, 0x01, 0, 0]) + Data(count: 16) + Data([0, 3])]
  }

  // MARK: A uTP connection

  /// One uTP connection on a clock of its own, outgoing or incoming as the first byte says, and with limits, packet sizes and
  /// numbers from the bytes after it. The rest plays the peer and the app: packets of every kind with any acknowledgement,
  /// window and time, the peer's data in any order and again, writes, reads, timers and closing.
  ///
  /// Whatever the peer does, the app reads exactly the peer's stream, in order; the connection acknowledges only what the
  /// peer sent, its own stream goes out in order and the same each time it's sent again, `fin` only after everything the app
  /// wrote; an incoming connection sends no more than three times what it got before the opener showed up; and every write
  /// is answered once.
  static func utpConnection(_ input: Data) throws {
    var bytes = Bytes(input)
    let witness = UTPWitness(&bytes)
    var steps = 0
    while !bytes.isEmpty, steps < 600, !witness.connection.isClosed {
      steps += 1
      try witness.step(&bytes)
    }
    try witness.finish()
  }

  /// What the input knows about a uTP connection while it plays both the peer and the app: what each of them sent and
  /// wrote, and what came back.
  private final class UTPWitness {
    let connection: UTPConnection
    let limits: UTPLimits
    let isOutgoing: Bool
    let ownFirst: UInt16
    /// The peer's packets have lengths from this table, by sequence number, so that a packet is the same every time it goes.
    let lengths: [Int]
    var now: UTPTime
    /// The sequence number before the peer's first data, and whether the connection knows it yet.
    var peerBase: UInt16
    var isBaseKnown: Bool
    var peerData = Set<UInt16>()
    var peerFins = Set<UInt16>()
    /// How far the app has read the peer's stream: a packet, and how much of it.
    var readSequence: UInt16
    var readOffset = 0
    /// The app's stream, how much of it went out, and what each of the connection's sequence numbers carried.
    var written = Data()
    var sentOffset = 0
    var ownLast: UInt16
    var own: [UInt16: (kind: UTPPacket.Kind, payload: Data)] = [:]
    var isFinSent = false
    var isAppClosed = false
    /// What an incoming connection received and sent before the opener showed that it got the answer.
    var receivedUnconfirmed = 0
    var sentUnconfirmed = 0
    var writes = 0
    let answered = UTPCount()

    init(_ bytes: inout Bytes) {
      let setup = bytes.byte()
      var limits = UTPLimits()
      limits.receiveBuffer = 1 << (10 + bytes.number(below: 11))
      limits.sendBuffer = 1 << (10 + bytes.number(below: 11))
      limits.reorderPackets = 1 + bytes.number(below: 64)
      limits.packetsInFlight = 1 + bytes.number(below: 128)
      let lengths = (0..<8).map { _ in 1 + bytes.number(below: 1_400) }
      let now = 1_000_000 + UTPTime(bytes.uint32())
      let first = bytes.word(), id = bytes.word(), base = bytes.word()
      let isOutgoing = setup & 1 == 1
      let peer = setup & 2 == 0 ? PeerAddress(host: "127.0.0.1", port: 6881) : PeerAddress(host: "::1", port: 6881)
      var out = UTPOutput()
      let connection: UTPConnection
      var received = 0
      if isOutgoing {
        connection = UTPConnection(outgoing: 1, to: peer, receiveID: id, firstSequence: first, isPrivate: nil, limits: limits, memory: nil, now: now)
        connection.start(deadline: now + 10_000_000, now: now, out: &out)
      } else {
        let syn = UTPPacket(
          kind: .syn, connectionID: id, timestamp: UInt32(truncatingIfNeeded: now), timestampDifference: 0, window: 1 << 20, sequence: base,
          acknowledgement: 0)
        connection = UTPConnection(incoming: 1, syn: syn, size: syn.size, from: peer, firstSequence: first, limits: limits, memory: nil, now: now)
        received = syn.size
        connection.answer(now: now, out: &out)
      }
      self.connection = connection
      self.limits = limits
      self.isOutgoing = isOutgoing
      self.lengths = lengths
      self.now = now
      ownFirst = first
      ownLast = first &- 1
      peerBase = base
      readSequence = base &+ 1
      isBaseKnown = !isOutgoing
      receivedUnconfirmed = received
      // Checked with the first step: nothing here can throw.
      pending = out
    }

    /// What the opening sent, checked with the first step.
    private var pending: UTPOutput?

    func payload(_ sequence: UInt16) -> Data {
      let count = lengths[Int(sequence) % lengths.count]
      return Data((0..<count).map { UInt8(truncatingIfNeeded: Int(sequence) &* 131 &+ $0 &* 7 &+ $0 >> 8) })
    }

    func step(_ bytes: inout Bytes) throws {
      if let pending {
        self.pending = nil
        try settle(pending, wasUnconfirmed: !isOutgoing)
      }
      let wasUnconfirmed = connection.phase == .accepted
      let wasConnecting = connection.phase == .connecting
      var out = UTPOutput()
      var opener: UTPPacket?
      switch bytes.byte() % 12 {
      case 0:
        let sequence = peerSequence(&bytes)
        var packet = peerPacket(.data, sequence: sequence, &bytes)
        packet.payload = payload(sequence)
        peerData.insert(sequence)
        opener = receive(packet, &out)
      case 1: opener = receive(peerPacket(.state, sequence: peerBase &+ 1, &bytes), &out)
      case 2:
        let sequence = peerSequence(&bytes)
        peerFins.insert(sequence)
        opener = receive(peerPacket(.fin, sequence: sequence, &bytes), &out)
      case 3:
        let sequence = bytes.bool() ? peerBase : bytes.word()
        let packet = peerPacket(.syn, sequence: sequence, &bytes)
        if wasUnconfirmed { receivedUnconfirmed += packet.size }
        opener = receive(packet, &out)
      case 4: if bytes.bool() { opener = receive(peerPacket(.reset, sequence: peerBase, &bytes), &out) }
      case 5:
        // Any packet at all, with the peer's own payload if it's data, so that its stream stays one stream.
        guard var packet = UTPPacket.parse(bytes.chunk()) else { break }
        switch packet.kind {
        case .data:
          packet.payload = payload(packet.sequence)
          peerData.insert(packet.sequence)
        case .fin: peerFins.insert(packet.sequence)
        case .syn: if wasUnconfirmed { receivedUnconfirmed += packet.size }
        case .state, .reset: break
        }
        opener = receive(packet, &out)
      case 6:
        let data = Data((0..<bytes.number(below: 6_000)).map { UInt8(truncatingIfNeeded: (written.count + $0) &* 7 ^ (written.count + $0) >> 8) })
        writes += 1
        if !connection.isClosed, !connection.isAppClosed { written += data }
        let count = self.answered
        connection.write(data, completion: { _ in count.add() }, now: now, out: &out)
      case 7: try read(connection.takeAvailable(upTo: 1 + bytes.number(below: 70_000), now: now, out: &out))
      case 8:
        isAppClosed = true
        connection.closeByApp(now: now, out: &out)
      case 9:
        let (soon, later) = connection.deadlines()
        switch bytes.byte() % 3 {
        case 0: now = max(now, soon ?? now)
        case 1: now = max(now, later ?? soon ?? now)
        default: now += UTPTime(bytes.word()) * UTPTime(1 + bytes.byte() % 64) * 10
        }
        connection.tick(now: now, out: &out)
      case 10: connection.routeChanged(now: now)
      default: if bytes.bool() { connection.reset(now: now, out: &out) }
      }
      if wasConnecting, connection.phase == .open, let opener {
        // Whatever opened it says where the peer's stream starts.
        peerBase = opener.sequence &- 1
        readSequence = opener.sequence
        isBaseKnown = true
      }
      try settle(out, wasUnconfirmed: wasUnconfirmed && connection.phase != .open)
      guard connection.statistics.inFlight >= 0 else { throw Violation("\(connection.statistics.inFlight) bytes on their way") }
      if !isAppClosed, !connection.isClosed, connection.hasReachedEnd, readOffset != 0 || !peerFins.contains(readSequence) {
        throw Violation("the peer's stream ended at packet \(readSequence), where it sent no fin")
      }
    }

    /// The next of the peer's sequence numbers, mostly near the ones before.
    private func peerSequence(_ bytes: inout Bytes) -> UInt16 {
      let near = bytes.byte()
      return near < 240 ? peerBase &+ 1 &+ UInt16(near % 48) : bytes.word()
    }

    /// A packet from the peer, with an acknowledgement, a window, times and a selective acknowledgement as the input says.
    private func peerPacket(_ kind: UTPPacket.Kind, sequence: UInt16, _ bytes: inout Bytes) -> UTPPacket {
      let fields = bytes.byte()
      let ack: UInt16 =
        switch fields & 3 {
        case 0, 1: ownLast
        case 2: ownLast &- UInt16(bytes.byte() % 8)
        default: bytes.word()
        }
      let window: UInt32 =
        switch fields >> 2 & 3 {
        case 0: 1 << 20
        case 1: UInt32(bytes.word())
        case 2: 0
        default: UInt32(bytes.word()) << 8
        }
      let timestamp = fields >> 4 & 1 == 0 ? UInt32(truncatingIfNeeded: now) &- UInt32(bytes.byte()) &* 1_000 : 0
      let difference = fields >> 5 & 1 == 1 ? UInt32(bytes.word()) &* 10 : 0
      var mask: Data?
      if fields >> 6 & 1 == 1 {
        let count = 4 * (1 + Int(bytes.byte() % 2))
        let taken = bytes.bytes(count)
        mask = taken + Data(count: count - taken.count)
      }
      return UTPPacket(
        kind: kind, connectionID: connection.receiveID, timestamp: timestamp, timestampDifference: difference, window: window, sequence: sequence,
        acknowledgement: ack, selectiveAck: mask)
    }

    /// Hands a packet to the connection. Returns it, for the opening.
    private func receive(_ packet: UTPPacket, _ out: inout UTPOutput) -> UTPPacket {
      connection.receive(packet, size: packet.size, now: now, out: &out)
      return packet
    }

    /// What the app read has to be the peer's stream from where it got to.
    private func read(_ data: Data) throws {
      var rest = data[...]
      while !rest.isEmpty {
        if readOffset == 0, !peerData.contains(readSequence) { throw Violation("the app read packet \(readSequence), which the peer never sent") }
        let expected = payload(readSequence)
        let part = rest.prefix(expected.count - readOffset)
        guard part == expected[readOffset..<(readOffset + part.count)] else {
          throw Violation("the app read bytes that aren't the peer's at packet \(readSequence)")
        }
        readOffset += part.count
        rest = rest.dropFirst(part.count)
        if readOffset == expected.count {
          readSequence &+= 1
          readOffset = 0
        }
      }
    }

    /// Checks what the connection sent, and answers the writers whose turn it is.
    private func settle(_ out: UTPOutput, wasUnconfirmed: Bool) throws {
      for datagram in out.datagrams {
        guard datagram.data.count <= UDPMultiplexer.largestDatagram, let packet = UTPPacket.parse(datagram.data) else {
          throw Violation("the connection sent a datagram of \(datagram.data.count) bytes that isn't a uTP packet")
        }
        if wasUnconfirmed { sentUnconfirmed += datagram.data.count }
        guard packet.connectionID == (packet.kind == .syn ? connection.receiveID : connection.sendID) else {
          throw Violation("a \(packet.kind) packet went with connection ID \(packet.connectionID)")
        }
        guard packet.window <= UInt32(limits.receiveBuffer) else { throw Violation("a window of \(packet.window) bytes was offered") }
        try checkSequence(packet)
        guard packet.kind != .syn, packet.kind != .reset, isBaseKnown else { continue }
        // Everything up to its acknowledgement came from the peer, and so did everything it acknowledges selectively.
        let count = UTPSequence.offset(from: peerBase, to: packet.acknowledgement)
        guard count >= 0, (0..<count).allSatisfy({ peerData.contains(peerBase &+ 1 &+ UInt16($0)) || peerFins.contains(peerBase &+ 1 &+ UInt16($0)) })
        else {
          throw Violation("packet \(packet.acknowledgement) was acknowledged, but the peer's stream starts after \(peerBase) and it didn't send all before")
        }
        for bit in 0..<((packet.selectiveAck?.count ?? 0) * 8) where packet.isSelectivelyAcknowledged(bit) {
          let sequence = packet.acknowledgement &+ 2 &+ UInt16(bit)
          guard peerData.contains(sequence) else { throw Violation("packet \(sequence) was acknowledged selectively, but the peer never sent it") }
        }
      }
      guard sentUnconfirmed <= limits.amplification * receivedUnconfirmed else {
        throw Violation("an incoming connection sent \(sentUnconfirmed) bytes for \(receivedUnconfirmed) before the opener showed up")
      }
      for action in out.actions { action() }
      guard answered.value <= writes else { throw Violation("\(writes) writes were answered \(answered.value) times") }
    }

    /// The connection's own sequence numbers: each one new in turn, and the same packet each time it goes again.
    private func checkSequence(_ packet: UTPPacket) throws {
      switch packet.kind {
      case .state, .reset:
        guard packet.sequence == ownLast &+ 1 else { throw Violation("a \(packet.kind) packet went as \(packet.sequence) after \(ownLast)") }
      case .syn, .data, .fin:
        if let known = own[packet.sequence] {
          guard known.kind == packet.kind, known.payload == packet.payload else { throw Violation("packet \(packet.sequence) changed when it went again") }
          return
        }
        guard packet.sequence == ownLast &+ 1, !isFinSent else { throw Violation("a new \(packet.kind) packet went as \(packet.sequence) after \(ownLast)") }
        switch packet.kind {
        case .syn: guard isOutgoing, packet.sequence == ownFirst else { throw Violation("a syn went as \(packet.sequence)") }
        case .data:
          let end = sentOffset + packet.payload.count
          guard end <= written.count, written[sentOffset..<end] == packet.payload else {
            throw Violation("data went at \(sentOffset) that the app didn't write there")
          }
          sentOffset = end
        default:
          guard isAppClosed, sentOffset == written.count else {
            throw Violation("fin went before the app closed, or with \(written.count - sentOffset) bytes unsent")
          }
          isFinSent = true
        }
        own[packet.sequence] = (packet.kind, packet.payload)
        ownLast = packet.sequence
      }
    }

    func finish() throws {
      if let pending {
        self.pending = nil
        try settle(pending, wasUnconfirmed: !isOutgoing)
      }
      var out = UTPOutput()
      connection.close(nil, out: &out)
      try settle(out, wasUnconfirmed: false)
      guard answered.value == writes else { throw Violation("\(writes) writes were answered \(answered.value) times once it closed") }
    }
  }

  static var utpConnectionSeeds: [Data] {
    // Limits, the table of lengths, the clock and the numbers, then steps: a byte for each and what it takes.
    func script(_ setup: UInt8, buffer: UInt8 = 10, reorder: UInt8 = 63, _ steps: [[UInt8]]) -> Data {
      var data = Data([setup, 0, buffer, 0, 10, 0, reorder, 0, 127])
      for length in [100, 1_200, 1, 300, 1_399, 64, 512, 7] { data.appendBE(UInt16(length)) }
      data.appendBE(UInt32(5_000))
      data.appendBE(UInt16(1_000))
      data.appendBE(UInt16(0x4242))
      data.appendBE(UInt16(65_530))
      return data + Data(steps.flatMap { $0 })
    }
    // The peer's data at its packet `k`, acknowledging everything with a window of a megabyte, and the rest of what it does.
    func data(_ k: UInt8) -> [UInt8] { [0, k - 1, 0, 0] }
    func fin(_ k: UInt8) -> [UInt8] { [2, k - 1, 0, 0] }
    let acknowledge: [UInt8] = [1, 0, 0], shut: [UInt8] = [1, 0x08, 0], late: [UInt8] = [1, 0x02, 3, 0]
    // Packet 6, and the four after packet 2 acknowledged selectively.
    let selective: [UInt8] = [0, 5, 0x40, 0, 0, 0x0F, 0, 0, 0]
    let read: [UInt8] = [7, 0xFF, 0xFF], close: [UInt8] = [8], soon: [UInt8] = [9, 0], later: [UInt8] = [9, 1]
    func write(_ count: UInt16) -> [UInt8] { [6, UInt8(count >> 8), UInt8(count & 0xFF)] }
    let wait: [UInt8] = [9, 2, 0xFF, 0xFF, 63]
    return [
      script(0, [
        data(1), data(2), data(3), read, data(5), selective, data(4), read, write(4_096), acknowledge, soon, write(1_500), shut, soon, later,
        acknowledge, fin(7), data(6), read, close, acknowledge, soon,
      ]),
      script(1, [
        acknowledge, write(4_096), soon, late, late, late, acknowledge, data(1), data(2), read, wait, soon, soon, soon, fin(3), read, close,
        acknowledge, later,
      ]),
      script(2, [[3, 1, 0, 0], [5, 20, 0x21, 0, 0x12, 0x34] + [UInt8](repeating: 0, count: 16), data(1), [3, 1, 0, 0], data(2), read, [10], write(3_000), soon]),
      script(1, [later, later, later, later, later, soon, soon]),
      script(0, buffer: 0, reorder: 0, [data(1), data(3), data(2), data(2), read, data(4), data(5), read, [11, 1]]),
    ]
  }
}

/// How many times something was answered, from the closures that answer it.
private final class UTPCount: Sendable {
  private let count = Mutex(0)
  var value: Int { count.withLock { $0 } }
  func add() { count.withLock { $0 += 1 } }
}
