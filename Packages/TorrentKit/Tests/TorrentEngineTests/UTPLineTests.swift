import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// What a simulated line does to the datagrams of one side.
struct LineConditions: Sendable {
  var delay: ClosedRange<UTPTime> = 10_000...10_000
  var loss = 0.0
  var duplicates = 0.0
  /// Larger datagrams are dropped, as on a way that doesn't take them.
  var largest = Int.max
  /// Bytes a second through a queue that never drops, or nil for none.
  var rate: Int?
}

/// One side of a line: a link like the shared socket, whose sorter hands packets to connections by their ID and sender,
/// and new ones to whoever accepts them.
final class SimulatedEnd: UTPLink, @unchecked Sendable {
  private struct Key: Hashable {
    var id: UInt16
    var peer: PeerAddress
  }

  private struct Routes {
    var handlers: [Key: @Sendable (Data) -> Void] = [:]
    var acceptor: (@Sendable (Data, PeerAddress) -> Void)?
  }

  let address: PeerAddress
  private let carry: (Data, PeerAddress) -> Void
  private let routes = Mutex(Routes())

  init(address: PeerAddress, carry: @escaping (Data, PeerAddress) -> Void) {
    self.address = address
    self.carry = carry
  }

  var family: AddressFamily { address.family }
  var route: NetworkDecision.Route { .direct }
  func carries(_ route: NetworkDecision.Route) -> Bool { route == .direct }

  func sendUTP(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome {
    carry(data, address)
    return .sent
  }

  func registerUTP(connectionID: UInt16, from peer: PeerAddress, _ handler: @escaping @Sendable (Data) -> Void) -> Bool {
    routes.withLock { routes in
      let key = Key(id: connectionID, peer: peer)
      guard routes.handlers[key] == nil else { return false }
      routes.handlers[key] = handler
      return true
    }
  }

  func unregisterUTP(connectionID: UInt16, from peer: PeerAddress) {
    routes.withLock { _ = $0.handlers.removeValue(forKey: Key(id: connectionID, peer: peer)) }
  }

  func acceptUTP(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { routes.withLock { $0.acceptor = handler } }

  var registered: Int { routes.withLock { $0.handlers.count } }

  func arrive(_ data: Data, from sender: PeerAddress) {
    guard case .utp(let type, let id) = DatagramSorter.kind(of: data) else { return }
    let (handler, acceptor) = routes.withLock { ($0.handlers[Key(id: id, peer: sender)], $0.acceptor) }
    if let handler {
      handler(data)
    } else if type == DatagramSorter.synchronize, let acceptor {
      acceptor(data, sender)
    }
  }
}

/// A line between managers on a clock of its own. It loses, delays, repeats and reorders datagrams as it's told, and keeps
/// them in a queue where a rate is set, so a test runs minutes of traffic in a moment, and the same way every time.
final class SimulatedLine: @unchecked Sendable {
  struct Event {
    var time: UTPTime
    var order: Int
    var data: Data
    var from: PeerAddress
    var to: PeerAddress
  }

  struct Record {
    var time: UTPTime
    var from: PeerAddress
    var to: PeerAddress
    var data: Data
  }

  let clock = UTPManualClock(1_000_000)
  var standard = LineConditions()
  var conditions: [PeerAddress: LineConditions] = [:]
  /// Everything that was sent, in order.
  private(set) var log: [Record] = []
  /// When datagrams started to wait in a queue, and for how long.
  private(set) var waits: [(start: UTPTime, wait: UTPTime)] = []
  private var random: UTPRandom
  private var events: [Event] = []
  private var order = 0
  private var ends: [PeerAddress: SimulatedEnd] = [:]
  private var busyUntil: [PeerAddress: UTPTime] = [:]

  init(seed: UInt64) { random = UTPRandom(seed: seed) }

  func end(_ address: PeerAddress) -> SimulatedEnd {
    if let end = ends[address] { return end }
    let end = SimulatedEnd(address: address) { [unowned self] data, to in self.carry(data, from: address, to: to) }
    ends[address] = end
    return end
  }

  func manager(at address: PeerAddress, configure: (inout UTPManager.Options) -> Void = { _ in }) -> UTPManager {
    var options = UTPManager.Options()
    options.clock = clock
    options.runsTimer = false
    options.seed = random.next()
    configure(&options)
    let manager = UTPManager(options: options)
    manager.use(end(address), for: address.family)
    return manager
  }

  /// Bytes that `from` sent to `to`.
  func bytes(from: PeerAddress, to: PeerAddress) -> Int {
    log.filter { $0.from == from && $0.to == to }.reduce(0) { $0 + $1.data.count }
  }

  private func carry(_ data: Data, from: PeerAddress, to: PeerAddress) {
    let now = clock.now
    log.append(Record(time: now, from: from, to: to, data: data))
    let line = conditions[from] ?? standard
    guard data.count <= line.largest, Double.random(in: 0..<1, using: &random) >= line.loss else { return }
    var leaves = now
    if let rate = line.rate {
      let start = max(now, busyUntil[from] ?? 0)
      waits.append((start: now, wait: start - now))
      leaves = start + UTPTime(data.count) * 1_000_000 / UTPTime(max(rate, 1))
      busyUntil[from] = leaves
    }
    let copies = Double.random(in: 0..<1, using: &random) < line.duplicates ? 2 : 1
    for _ in 0..<copies {
      let time = leaves + UTPTime.random(in: line.delay, using: &random)
      let event = Event(time: time, order: order, data: data, from: from, to: to)
      order += 1
      let index = events.firstIndex { ($0.time, $0.order) > (event.time, event.order) } ?? events.count
      events.insert(event, at: index)
    }
  }

  /// Runs the line and the managers' timers until `done` says so, or `duration` went by. True if `done` said so.
  @discardableResult
  func run(_ managers: [UTPManager], for duration: UTPTime, until done: () -> Bool) -> Bool {
    let limit = clock.now + duration
    var deadlines = managers.map { $0.tick() }
    var steps = 0
    while !done() {
      steps += 1
      guard steps < 3_000_000 else { return false }
      guard let next = ([events.first?.time] + deadlines).compactMap({ $0 }).min(), next <= limit else {
        clock.advance(to: limit)
        _ = managers.map { $0.tick() }
        return done()
      }
      // Always a little forward, so that something that's due can't hold the line still.
      clock.advance(to: max(next, clock.now + 50))
      while let first = events.first, first.time <= clock.now {
        events.removeFirst()
        ends[first.to]?.arrive(first.data, from: first.from)
      }
      deadlines = managers.map { $0.tick() }
    }
    return true
  }
}

/// The app on one side: writes what it's given in pieces as fast as the channel takes them, and reads what arrives.
final class LinePump {
  let channel: UTPChannel
  let outgoing: Data
  let expected: Int
  var reads = true
  private(set) var received = Data()
  private var offset = 0
  private let isWriting = Locked(false)

  init(_ channel: UTPChannel, sending outgoing: Data, expecting expected: Int) {
    self.channel = channel
    self.outgoing = outgoing
    self.expected = expected
  }

  /// True once everything was written and everything expected arrived.
  func step() -> Bool {
    if offset < outgoing.count, !isWriting.withLock({ $0 }) {
      let end = min(offset + 16_384, outgoing.count)
      let piece = outgoing.subdata(in: offset..<end)
      offset = end
      isWriting.withLock { $0 = true }
      let flag = isWriting
      channel.enqueue(piece) { _ in flag.withLock { $0 = false } }
    }
    if reads { received.append(channel.available(upTo: 1 << 20)) }
    return offset == outgoing.count && received.count >= expected
  }
}

/// Bytes that differ from one place to the next, so that anything out of place shows.
func lineBytes(_ count: Int, salt: UInt32 = 0) -> Data {
  Data((0..<count).map { UInt8(truncatingIfNeeded: ((UInt32(truncatingIfNeeded: $0) &+ salt) &* 2_654_435_761) >> 13) })
}

/// uTP between two managers over a simulated line: everything arrives intact through loss, delay, reordering,
/// duplicates and sequence numbers that start over; LEDBAT keeps a bottleneck's queue near its target; the packet size
/// follows the way; and strangers can't open connections, flood, or make it send more than it received.
@Suite("uTP over a line", .timeLimit(.minutes(2)))
struct UTPLineTests {
  let a = PeerAddress(host: "10.0.0.1", port: 6881)
  let b = PeerAddress(host: "10.0.0.2", port: 6881)

  struct Trouble: Sendable, CustomTestStringConvertible {
    var loss: Double
    var delay: ClosedRange<UTPTime>
    var duplicates: Double
    var firstSequence: UInt16?
    var testDescription: String {
      "loss \(loss), delay \(delay.lowerBound / 1_000)–\(delay.upperBound / 1_000) ms, duplicates \(duplicates), first \(firstSequence.map { "\($0)" } ?? "random")"
    }
  }

  /// A connection from `a` to `b`, with `fromA` and `fromB` sent both ways at once. Returns the pumps of both sides.
  private func exchange(
    on line: SimulatedLine, _ ma: UTPManager, _ mb: UTPManager, fromA: Data, fromB: Data, within duration: UTPTime
  ) throws -> (a: LinePump, b: LinePump?, done: Bool) {
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let channel = try ma.channel(to: b, isPrivate: false)
    channel.connect(timeout: .seconds(30))
    let pumpA = LinePump(channel, sending: fromA, expecting: fromB.count)
    var pumpB: LinePump?
    let done = line.run([ma, mb], for: duration) {
      if pumpB == nil, let incoming = accepted.withLock({ $0.first }) { pumpB = LinePump(incoming, sending: fromB, expecting: fromA.count) }
      let isDoneA = pumpA.step()
      let isDoneB = pumpB?.step() ?? false
      return isDoneA && isDoneB
    }
    return (pumpA, pumpB, done)
  }

  @Test(arguments: [
    Trouble(loss: 0, delay: 10_000...10_000, duplicates: 0, firstSequence: nil),
    Trouble(loss: 0.01, delay: 40_000...60_000, duplicates: 0.01, firstSequence: 65_500),
    Trouble(loss: 0.05, delay: 100_000...300_000, duplicates: 0.05, firstSequence: 65_530),
    Trouble(loss: 0.03, delay: 10_000...300_000, duplicates: 0.02, firstSequence: 0),
  ])
  func deliversEverythingIntact(_ trouble: Trouble) throws {
    let line = SimulatedLine(seed: 0x5EED + UInt64(trouble.loss * 1_000))
    line.standard = LineConditions(delay: trouble.delay, loss: trouble.loss, duplicates: trouble.duplicates)
    let ma = line.manager(at: a) { $0.firstSequence = trouble.firstSequence }
    let mb = line.manager(at: b) { $0.firstSequence = trouble.firstSequence }
    let fromA = lineBytes(300_000), fromB = lineBytes(200_000, salt: 99)
    let (pumpA, pumpB, done) = try exchange(on: line, ma, mb, fromA: fromA, fromB: fromB, within: 1_800_000_000)
    #expect(done)
    #expect(pumpA.received == fromB)
    #expect(pumpB?.received == fromA)
    #expect(ma.counts.malformed == 0 && mb.counts.malformed == 0)
    // Both say goodbye, and nothing is left.
    pumpA.channel.close()
    pumpB?.channel.close()
    #expect(line.run([ma, mb], for: 300_000_000) { ma.counts.connections == 0 && mb.counts.connections == 0 })
    #expect(line.end(a).registered == 0 && line.end(b).registered == 0)
  }

  @Test func theReaderSeesTheEndAfterEverything() throws {
    let line = SimulatedLine(seed: 41)
    line.standard = LineConditions(delay: 20_000...80_000, loss: 0.02)
    let ma = line.manager(at: a), mb = line.manager(at: b)
    let fromA = lineBytes(100_000)
    let (pumpA, pumpB, _) = try exchange(on: line, ma, mb, fromA: fromA, fromB: Data(), within: 600_000_000)
    let incoming = try #require(pumpB)
    #expect(incoming.received == fromA)
    // A closes after writing: B gets every byte, then the end, while its own side still works.
    pumpA.channel.close()
    #expect(line.run([ma, mb], for: 120_000_000) { incoming.channel.hasReachedEnd })
    #expect(incoming.channel.phase == .open)
    incoming.channel.close()
    #expect(line.run([ma, mb], for: 120_000_000) { ma.counts.connections == 0 && mb.counts.connections == 0 })
  }

  // MARK: Congestion

  @Test func keepsTheQueueNearItsTargetAtABottleneck() throws {
    let line = SimulatedLine(seed: 7)
    line.standard = LineConditions(delay: 20_000...20_000)
    line.conditions[a] = LineConditions(delay: 20_000...20_000, rate: 500_000)
    let ma = line.manager(at: a), mb = line.manager(at: b)
    let started = line.clock.now
    let fromA = lineBytes(3_000_000)
    let (_, pumpB, done) = try exchange(on: line, ma, mb, fromA: fromA, fromB: Data(), within: 60_000_000)
    #expect(done)
    #expect(pumpB?.received == fromA)
    // The line takes 6 seconds for it at least. LEDBAT keeps it busy, so it takes hardly longer.
    #expect(line.clock.now - started < 12_000_000)
    // Once the quick start is over, packets wait about as long as the target in the line's queue, not more and more.
    let settled = line.waits.filter { $0.start > started + 5_000_000 }.map { $0.wait }
    #expect(!settled.isEmpty)
    #expect((settled.max() ?? .max) <= UTPSharingTests.longestWait(rate: 500_000))
  }

  // MARK: Packet size

  @Test func findsThePacketSizeOfTheWayAndStartsOverOnAnotherRoute() throws {
    let line = SimulatedLine(seed: 3)
    line.standard = LineConditions(delay: 15_000...15_000, largest: 1_300)
    // A bottleneck makes it take long enough for the search to end twice.
    line.conditions[a] = LineConditions(delay: 15_000...15_000, largest: 1_300, rate: 500_000)
    let ma = line.manager(at: a), mb = line.manager(at: b)
    let started = line.clock.now
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let channel = try ma.channel(to: b, isPrivate: false)
    channel.connect(timeout: .seconds(30))
    let fromA = lineBytes(3_000_000)
    let pumpA = LinePump(channel, sending: fromA, expecting: 0)
    var pumpB: LinePump?
    var before: Int?
    var after: Int?
    let done = line.run([ma, mb], for: 600_000_000) {
      if pumpB == nil, let incoming = accepted.withLock({ $0.first }) { pumpB = LinePump(incoming, sending: Data(), expecting: fromA.count) }
      _ = pumpA.step()
      let isDone = pumpB?.step() ?? false
      // Halfway, the device moves to another network.
      if before == nil, line.clock.now >= started + 3_000_000 {
        before = channel.statistics?.packetSize
        ma.networkChanged()
        after = channel.statistics?.packetSize
      }
      return isDone
    }
    #expect(done)
    #expect(pumpB?.received == fromA)
    let found = try #require(before)
    #expect(found <= 1_300 && found > 1_300 - UTPPathSize.precision)
    #expect(after == UTPPathSize.Limits.of(.ipv4).base)
    // And found again on the new route.
    let again = try #require(channel.statistics?.packetSize)
    #expect(again <= 1_300 && again > 1_300 - UTPPathSize.precision)
  }

  @Test func usesWholeFramesWhereTheWayTakesThem() throws {
    let line = SimulatedLine(seed: 9)
    line.standard = LineConditions(delay: 10_000...10_000)
    let v6a = PeerAddress(host: "fd00::1", port: 6881), v6b = PeerAddress(host: "fd00::2", port: 6881)
    line.conditions[v6a] = LineConditions(delay: 10_000...10_000, rate: 500_000)
    let ma = line.manager(at: v6a), mb = line.manager(at: v6b)
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let channel = try ma.channel(to: v6b, isPrivate: false)
    channel.connect(timeout: .seconds(30))
    let fromA = lineBytes(2_000_000)
    let pumpA = LinePump(channel, sending: fromA, expecting: 0)
    var pumpB: LinePump?
    let done = line.run([ma, mb], for: 600_000_000) {
      if pumpB == nil, let incoming = accepted.withLock({ $0.first }) { pumpB = LinePump(incoming, sending: Data(), expecting: fromA.count) }
      _ = pumpA.step()
      return pumpB?.step() ?? false
    }
    #expect(done)
    #expect(pumpB?.received == fromA)
    #expect((channel.statistics?.packetSize ?? 0) > 1_452 - UTPPathSize.precision)
    // No datagram was larger than IPv6 and UDP leave of an Ethernet frame.
    #expect(line.log.allSatisfy { $0.data.count <= 1_452 })
  }

  // MARK: Strangers

  @Test func shrugsOffDamagedAndForgedPackets() throws {
    let line = SimulatedLine(seed: 5)
    let ma = line.manager(at: a), mb = line.manager(at: b)
    let first = lineBytes(64_000)
    let (pumpA, pumpB, done) = try exchange(on: line, ma, mb, fromA: first, fromB: Data(), within: 60_000_000)
    #expect(done)
    let incoming = try #require(pumpB)
    let real = try #require(line.log.last { $0.from == a && $0.to == b })
    let header = try #require(UTPPacket.parse(real.data))
    let endB = line.end(b)

    // A state with a payload: the sorter takes it for uTP, the parser refuses it.
    var damaged = Data(real.data.prefix(20))
    damaged[0] = 0x21
    damaged[1] = 0
    endB.arrive(damaged + Data([1, 2, 3]), from: a)
    #expect(mb.counts.malformed == 1)
    // An acknowledgement of packets that were never sent, and a reset from someone else: neither changes anything.
    var forged = header
    forged.kind = .state
    forged.payload = Data()
    forged.selectiveAck = Data(repeating: 0xFF, count: 32)
    forged.acknowledgement = header.acknowledgement &+ 5_000
    endB.arrive(forged.encoded(), from: a)
    var reset = header
    reset.kind = .reset
    reset.payload = Data()
    reset.selectiveAck = nil
    endB.arrive(reset.encoded(), from: PeerAddress(host: "10.0.0.9", port: 6881))
    #expect(incoming.channel.phase == .open)

    // It still works both ways.
    let more = lineBytes(64_000, salt: 5)
    let moreA = LinePump(pumpA.channel, sending: more, expecting: 0)
    moreA.reads = false
    let moreB = LinePump(incoming.channel, sending: more, expecting: more.count)
    let readsA = LinePump(pumpA.channel, sending: Data(), expecting: more.count)
    #expect(line.run([ma, mb], for: 60_000_000) { [moreA.step(), moreB.step(), readsA.step()].allSatisfy { $0 } })
    #expect(moreB.received == more && readsA.received == more)

    // A reset from the peer ends it at once.
    endB.arrive(reset.encoded(), from: a)
    #expect(incoming.channel.phase == nil)
    #expect(incoming.channel.available(upTo: 10).isEmpty)
  }

  /// A `syn` from `id` as a stranger would send it.
  private func syn(_ id: UInt16, sequence: UInt16 = 1) -> Data {
    UTPPacket(kind: .syn, connectionID: id, timestamp: 1, timestampDifference: 0, window: 65_536, sequence: sequence, acknowledgement: 0)
      .encoded()
  }

  @Test func limitsHalfOpenConnectionsAndNeverAmplifies() throws {
    let line = SimulatedLine(seed: 11)
    let mb = line.manager(at: b)
    let accepted = Locked(0)
    mb.accept { _ in accepted.withLock { $0 += 1 } }
    let endB = line.end(b)
    let limits = UTPLimits()
    // Ten from one host, on other ports.
    for port in 0..<10 { endB.arrive(syn(UInt16(100 + port)), from: PeerAddress(host: "198.51.100.1", port: UInt16(7_000 + port))) }
    #expect(mb.counts.halfOpen == limits.halfOpenPerHost)
    // Two hundred from as many hosts.
    var strangers: [PeerAddress] = []
    for host in 0..<200 {
      let stranger = PeerAddress(host: "203.0.\(host / 250).\(host % 250 + 1)", port: 51_413)
      strangers.append(stranger)
      endB.arrive(syn(UInt16(1_000 + host)), from: stranger)
    }
    #expect(mb.counts.halfOpen == limits.halfOpen)
    #expect(mb.counts.refused == 10 - limits.halfOpenPerHost + 200 - (limits.halfOpen - limits.halfOpenPerHost))
    // The same `syn` again and again is answered again, but each time with no more than it was.
    let repeated = PeerAddress(host: "198.51.100.1", port: 7_000)
    for _ in 0..<20 { endB.arrive(syn(100), from: repeated) }
    #expect(mb.counts.halfOpen == limits.halfOpen)
    for stranger in strangers + [repeated] {
      let received = stranger == repeated ? 21 * syn(1).count : syn(1).count
      #expect(line.bytes(from: b, to: stranger) <= limits.amplification * received)
    }
    // Nobody showed that they got an answer, so nobody reached the app, and after a while they're gone.
    #expect(accepted.withLock { $0 } == 0)
    #expect(line.run([mb], for: 30_000_000) { mb.counts.halfOpen == 0 && mb.counts.connections == 0 })
    #expect(endB.registered == 0)
  }

  @Test func answersOnlyAFewNewConnectionsASecond() throws {
    let line = SimulatedLine(seed: 12)
    let mb = line.manager(at: b) { $0.limits.halfOpen = 10_000 }
    mb.accept { _ in }
    let endB = line.end(b)
    for host in 0..<300 { endB.arrive(syn(UInt16(host)), from: PeerAddress(host: "203.0.\(host / 250).\(host % 250 + 1)", port: 9)) }
    // The burst, and no more within the same moment.
    #expect(mb.counts.halfOpen == UTPLimits().answerBurst)
    #expect(line.log.count == UTPLimits().answerBurst)
  }

  @Test func onlyWhoeverGotTheAnswerOpensAConnection() throws {
    let line = SimulatedLine(seed: 13)
    let mb = line.manager(at: b)
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let endB = line.end(b)
    let stranger = PeerAddress(host: "198.51.100.7", port: 51_413)
    endB.arrive(syn(500, sequence: 9), from: stranger)
    let answer = try #require(line.log.last.flatMap { UTPPacket.parse($0.data) })
    #expect(answer.kind == .state && answer.acknowledgement == 9 && answer.connectionID == 500)
    // Data that doesn't acknowledge the answer comes from someone who forged the address and guessed: no reply at all.
    let guess = UTPPacket(
      kind: .data, connectionID: 501, timestamp: 2, timestampDifference: 0, window: 65_536, sequence: 10,
      acknowledgement: answer.sequence &+ 7, payload: Data("guess".utf8))
    endB.arrive(guess.encoded(), from: stranger)
    #expect(accepted.withLock { $0.isEmpty })
    #expect(line.log.count == 1)
    let real = UTPPacket(
      kind: .data, connectionID: 501, timestamp: 3, timestampDifference: 0, window: 65_536, sequence: 10,
      acknowledgement: answer.sequence &- 1, payload: Data("hello".utf8))
    endB.arrive(real.encoded(), from: stranger)
    let channel = try #require(accepted.withLock { $0.first })
    #expect(channel.available(upTo: 100) == Data("hello".utf8))
    #expect(mb.counts.halfOpen == 0)
  }

  // MARK: Memory

  @Test func countsItsBuffersInTheMemoryBudgetAndWaitsForRoom() throws {
    let budget = MemoryBudget(limit: 64 << 20)
    let line = SimulatedLine(seed: 17)
    line.standard = LineConditions(delay: 20_000...20_000)
    let ma = line.manager(at: a) { $0.budget = budget }
    let mb = line.manager(at: b) { $0.budget = budget }
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let channel = try ma.channel(to: b, isPrivate: false)
    channel.connect(timeout: .seconds(30))
    let fromA = lineBytes(1_600_000)
    let pumpA = LinePump(channel, sending: fromA, expecting: 0)
    var pumpB: LinePump?
    // B doesn't read for a while: its buffer fills, its window shuts, and A waits.
    line.run([ma, mb], for: 20_000_000) {
      if pumpB == nil, let incoming = accepted.withLock({ $0.first }) {
        pumpB = LinePump(incoming, sending: Data(), expecting: fromA.count)
        pumpB?.reads = false
      }
      _ = pumpA.step()
      _ = pumpB?.step()
      return false
    }
    let incoming = try #require(pumpB)
    #expect((budget.usage.byUse[.utp] ?? 0) >= 1_400_000)
    #expect((channel.statistics?.peerWindow ?? .max) < 1_500)
    #expect(channel.phase == .open)
    // Once B reads, everything arrives.
    incoming.reads = true
    #expect(line.run([ma, mb], for: 120_000_000) { pumpA.step() && incoming.step() })
    #expect(incoming.received == fromA)
    channel.close()
    incoming.channel.close()
    #expect(line.run([ma, mb], for: 120_000_000) { ma.counts.connections == 0 && mb.counts.connections == 0 })
    #expect((budget.usage.byUse[.utp] ?? 0) == 0)
  }

  // MARK: The real timer

  @Test(.timeLimit(.minutes(1))) func carriesEncryptedPeerTrafficOnItsOwnTimer() async throws {
    let queue = DispatchQueue(label: "Swirl.test.utp")
    let ends = Locked<[PeerAddress: SimulatedEnd]>([:])
    func end(_ address: PeerAddress) -> SimulatedEnd {
      let end = SimulatedEnd(address: address) { data, to in
        queue.async { ends.withLock { $0[to] }?.arrive(data, from: address) }
      }
      ends.withLock { $0[address] = end }
      return end
    }
    let ma = UTPManager(), mb = UTPManager()
    defer {
      ma.close()
      mb.close()
    }
    ma.use(end(a), for: .ipv4)
    mb.use(end(b), for: .ipv4)
    let (incoming, arrived) = AsyncStream<UTPChannel>.makeStream()
    mb.accept { arrived.yield($0) }
    let skey = Data(repeating: 0xAB, count: 20)
    let fromA = lineBytes(300_000), fromB = lineBytes(200_000, salt: 3)

    @Sendable func serve() async throws -> Data {
      var iterator = incoming.makeAsyncIterator()
      guard let channel = await iterator.next() else { throw ChannelError.closed }
      #expect(channel.kind == .utp && channel.remoteAddress == a)
      let first = try await channel.receive(exactly: 20)
      let (transport, _) = try await MSE.respond(channel: channel, firstBytes: first, allowPlaintext: false, lookup: { _ in skey })
      let received = try await transport.read(exactly: fromA.count)
      try await transport.write(fromB)
      // The other side closes once it has everything: then this one hears the end.
      await #expect(throws: ChannelError.self) { try await channel.receive(exactly: 1) }
      return received
    }
    async let served = serve()
    let channel = try ma.channel(to: b, isPrivate: false)
    try await channel.open(timeout: .seconds(10))
    let transport = try await MSE.initiate(channel: channel, skey: skey, initialPayload: Data(), allowPlaintext: false)
    #expect(transport.isEncrypted)
    try await transport.write(fromA)
    let back = try await transport.read(exactly: fromB.count)
    channel.close()
    #expect(try await served == fromA)
    #expect(back == fromB)
    arrived.finish()
    ma.close()
    mb.close()
  }

  @Test func refusesAddressesItHasNoLinkFor() throws {
    let line = SimulatedLine(seed: 19)
    let ma = line.manager(at: a)
    #expect(throws: NetworkRefusal.self) { try ma.channel(to: PeerAddress(host: "fd00::2", port: 6881), isPrivate: nil) }
    #expect(throws: ChannelError.self) { try ma.channel(to: PeerAddress(host: "0.0.0.0", port: 6881), isPrivate: nil) }
    // A new link closes what went through the one before, since it can't move to another port.
    let channel = try ma.channel(to: b, isPrivate: nil)
    channel.connect(timeout: .seconds(5))
    ma.use(line.end(PeerAddress(host: "10.0.0.1", port: 7000)), for: .ipv4)
    #expect(channel.phase == nil)
    #expect(line.end(a).registered == 0)
    // Without an answer, opening gives up in time.
    let lonely = try ma.channel(to: PeerAddress(host: "10.0.0.3", port: 6881), isPrivate: nil)
    lonely.connect(timeout: .seconds(5))
    #expect(line.run([ma], for: 30_000_000) { lonely.phase == nil })
  }
}
