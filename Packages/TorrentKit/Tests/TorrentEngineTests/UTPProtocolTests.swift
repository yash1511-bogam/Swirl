import Foundation
import Testing
@testable import TorrentEngine

/// uTP's packet format, its numbers that start over, and what decides how fast and how large it sends: round trips,
/// LEDBAT, pacing and the search for the packet size. Nothing here needs a clock or a network.
@Suite("uTP protocol")
struct UTPProtocolTests {
  // MARK: Packets

  @Test func packetsArriveAsTheyWereSent() throws {
    let mask = UTPPacket.makeSelectiveAck(after: 100, received: [102, 109, 140])
    let packets = [
      UTPPacket(kind: .syn, connectionID: 0x1234, timestamp: 1, timestampDifference: 0, window: 1 << 20, sequence: 7, acknowledgement: 0),
      UTPPacket(
        kind: .data, connectionID: 0xFFFF, timestamp: .max, timestampDifference: 12_345, window: 0, sequence: 65_535, acknowledgement: 100,
        selectiveAck: mask, payload: Data("hello".utf8)),
      UTPPacket(kind: .state, connectionID: 0, timestamp: 9, timestampDifference: 8, window: 7, sequence: 6, acknowledgement: 5),
      UTPPacket(kind: .fin, connectionID: 1, timestamp: 2, timestampDifference: 3, window: 4, sequence: 5, acknowledgement: 6),
      UTPPacket(kind: .reset, connectionID: 2, timestamp: 3, timestampDifference: 4, window: 5, sequence: 6, acknowledgement: 7),
    ]
    for packet in packets {
      let data = packet.encoded()
      #expect(data.count == packet.size)
      #expect(UTPPacket.parse(data) == packet)
      // The sorter of the shared socket takes it for uTP, with its connection ID.
      #expect(DatagramSorter.kind(of: data) == .utp(type: packet.kind.rawValue, connectionID: packet.connectionID))
    }
    // A slice counts from where it starts.
    let data = packets[1].encoded()
    #expect(UTPPacket.parse((Data([7, 7, 7]) + data).dropFirst(3)) == packets[1])
  }

  @Test func selectiveAcknowledgementsStartAfterTheMissingPacket() throws {
    // Bit 0 is 102: 101 is the one that's missing. 100 and 50 lie behind and say nothing.
    let mask = try #require(UTPPacket.makeSelectiveAck(after: 100, received: [102, 109, 140, 100, 50]))
    #expect(mask.count == 8)
    #expect(mask[mask.startIndex] == 0b1000_0001)
    let packet = UTPPacket(
      kind: .state, connectionID: 1, timestamp: 0, timestampDifference: 0, window: 0, sequence: 0, acknowledgement: 100, selectiveAck: mask)
    #expect((0..<64).filter { packet.isSelectivelyAcknowledged($0) } == [0, 7, 38])
    #expect(!packet.isSelectivelyAcknowledged(-1) && !packet.isSelectivelyAcknowledged(64))
    let wrapped = try #require(UTPPacket.makeSelectiveAck(after: 65_534, received: [0, 1]))
    let across = UTPPacket(
      kind: .state, connectionID: 1, timestamp: 0, timestampDifference: 0, window: 0, sequence: 0, acknowledgement: 65_534, selectiveAck: wrapped)
    #expect((0..<32).filter { across.isSelectivelyAcknowledged($0) } == [0, 1])
    #expect(UTPPacket.makeSelectiveAck(after: 10, received: [10, 11, 9]) == nil)
    // Never longer than this side sends, however far ahead the packets are.
    #expect(UTPPacket.makeSelectiveAck(after: 0, received: [2, 5_000])?.count == 4)
  }

  @Test func paddingFillsAProbeWithNothingToRead() throws {
    for target in [1_200, 1_232, 1_268, 1_300, 1_336, 1_404, 1_436, 1_452, 1_460, 1_472, 8_000] {
      let blocks = UTPPacket.paddingBlocks(filling: target - UTPPacket.headerSize)
      let probe = UTPPacket(
        kind: .data, connectionID: 9, timestamp: 0, timestampDifference: 0, window: 0, sequence: 1, acknowledgement: 0, padding: blocks)
      let data = probe.encoded()
      #expect(data.count <= target && data.count >= target - 6, "\(target)")
      let parsed = try #require(UTPPacket.parse(data))
      #expect(parsed.kind == .data && parsed.payload.isEmpty)
      // Whoever reads the first block as a selective acknowledgement learns nothing from it.
      #expect(parsed.selectiveAck?.allSatisfy { $0 == 0 } == true)
    }
  }

  @Test func sequenceNumbersStartOverAnywhere() {
    #expect(UTPSequence.precedes(65_535, 0))
    #expect(!UTPSequence.precedes(0, 65_535))
    #expect(UTPSequence.precedes(65_000, 100))
    #expect(!UTPSequence.precedes(5, 5))
    #expect(UTPSequence.offset(from: 65_530, to: 4) == 10)
    #expect(UTPSequence.offset(from: 4, to: 65_530) == -10)
    #expect(UTPSequence.contains(1, from: 65_534, through: 3))
    #expect(UTPSequence.contains(65_534, from: 65_534, through: 3))
    #expect(UTPSequence.contains(3, from: 65_534, through: 3))
    #expect(!UTPSequence.contains(4, from: 65_534, through: 3))
    #expect(!UTPSequence.contains(65_533, from: 65_534, through: 3))
  }

  // MARK: Damaged and malicious packets

  @Test(arguments: [
    [], [0x41] + [UInt8](repeating: 0, count: 18),
    // Version 2, and types that don't exist.
    [0x42] + [UInt8](repeating: 0, count: 19), [0x51] + [UInt8](repeating: 0, count: 19), [0xF1] + [UInt8](repeating: 0, count: 19),
    // An extension without room for its header, one longer than what's there, selective acknowledgements of 3 and 0 bytes.
    [0x21, 1] + [UInt8](repeating: 0, count: 18), [0x21, 1] + [UInt8](repeating: 0, count: 18) + [0, 8, 0, 0, 0],
    [0x21, 1] + [UInt8](repeating: 0, count: 18) + [0, 3, 0, 0, 0], [0x21, 1] + [UInt8](repeating: 0, count: 18) + [0, 0],
    // A payload where none belongs.
    [0x21, 0] + [UInt8](repeating: 0, count: 18) + [1, 2, 3], [0x41, 0] + [UInt8](repeating: 0, count: 18) + [9],
    [0x31, 0] + [UInt8](repeating: 0, count: 18) + [9], [0x11, 0] + [UInt8](repeating: 0, count: 18) + [9],
  ] as [[UInt8]])
  func refusesDamagedPackets(_ bytes: [UInt8]) {
    #expect(UTPPacket.parse(Data(bytes)) == nil)
  }

  @Test func refusesEndlessChainsAndHugeDatagrams() {
    var header = Data([0x01, 2])
    header.append(Data(count: 18))
    var chained = header
    for index in 0..<41 { chained.append(contentsOf: [index == 40 ? 0 : 2, 0]) }
    #expect(UTPPacket.parse(chained) == nil)
    // Unknown extensions are skipped by their length.
    var skipped = header
    skipped.append(contentsOf: [0, 3, 9, 9, 9])
    skipped.append(Data("rest".utf8))
    #expect(UTPPacket.parse(skipped)?.payload == Data("rest".utf8))
    var huge = header
    huge[1] = 0
    huge.append(Data(count: UDPMultiplexer.largestDatagram))
    #expect(UTPPacket.parse(huge) == nil)
  }

  @Test func neverTrustsRandomBytes() {
    var random = UTPRandom(seed: 29)
    for _ in 0..<5_000 {
      let count = Int.random(in: 0...200, using: &random)
      var bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) }
      // Half of them look like uTP of version 1, so that the checks after the first byte are reached.
      if !bytes.isEmpty, Bool.random(using: &random) { bytes[0] = bytes[0] & 0x70 | 1 }
      guard let packet = UTPPacket.parse(Data(bytes)) else { continue }
      #expect(packet.size <= bytes.count)
      #expect(packet.selectiveAck.map { $0.count >= 4 && $0.count % 4 == 0 } ?? true)
      #expect(packet.kind == .data || packet.payload.isEmpty)
      #expect(UTPPacket.parse(packet.encoded()) == packet)
    }
  }

  // MARK: Round trips

  @Test func timeoutsFollowTheRoundTrip() {
    var trip = UTPRoundTrip()
    #expect(trip.timeout == UTPRoundTrip.initialTimeout)
    for _ in 0..<20 { trip.sample(50_000) }
    // A short round trip still waits half a second.
    #expect(trip.timeout == UTPRoundTrip.minimumTimeout)
    for _ in 0..<50 { trip.sample(400_000) }
    #expect(trip.timeout >= 395_000 && trip.timeout < 1_000_000)
    #expect(trip.timeout(backoff: 1) == min(trip.timeout * 2, UTPRoundTrip.maximumTimeout))
    #expect(trip.timeout(backoff: 30) == UTPRoundTrip.maximumTimeout)
    #expect(trip.lowest == 50_000)
  }

  // MARK: LEDBAT

  @Test func ledbatGrowsBelowItsTargetAndShrinksAbove() {
    let size = 1_200
    var control = UTPCongestion(packetSize: size)
    var now: UTPTime = 1_000_000
    // A round trip of acknowledgements, one for each packet of a window that's kept full. The peer's clock is five
    // seconds ahead, which only matters to the base.
    func roundTrip(delay: UInt32) {
      for _ in 0..<max(control.window / size, 1) {
        now += 1_000
        control.noteForwardDelay(5_000_000 &+ delay, at: now)
        control.acknowledged(size, flight: control.window, packetSize: size)
      }
    }
    for _ in 0..<6 { roundTrip(delay: 20_000) }
    #expect(control.queuingDelay == 0)
    #expect(control.isInSlowStart)
    let grown = control.window
    #expect(grown >= 64 * size)
    // A queue of 250 ms builds up: the quick start ends, and the window shrinks fast.
    for _ in 0..<3 { roundTrip(delay: 270_000) }
    #expect(control.queuingDelay == 250_000)
    #expect(!control.isInSlowStart)
    #expect(control.window < grown / 2)
    // Half the target: it grows again, slowly.
    let shrunk = control.window
    for _ in 0..<5 { roundTrip(delay: 70_000) }
    #expect(control.window > shrunk)
    #expect(control.window < shrunk + 5 * size)
    // Never below two packets, however long the queue.
    for _ in 0..<50 { roundTrip(delay: 2_000_000) }
    #expect(control.window == UTPCongestion.minimumPackets * size)
  }

  @Test func anUnusedWindowDoesntGrow() {
    let size = 1_000
    var control = UTPCongestion(packetSize: size)
    for _ in 0..<100 { control.acknowledged(size, flight: size, packetSize: size) }
    #expect(control.window <= 3 * size)
  }

  @Test func lossHalvesOnceARoundTripAndATimeoutStartsOver() {
    let size = 1_000
    var control = UTPCongestion(packetSize: size)
    for _ in 0..<62 { control.acknowledged(size, flight: control.window, packetSize: size) }
    #expect(control.window == 64 * size)
    control.lost(packetSize: size, now: 10_000_000, rtt: 100_000)
    #expect(control.window == 32 * size)
    // Within the same round trip once is enough.
    control.lost(packetSize: size, now: 10_050_000, rtt: 100_000)
    #expect(control.window == 32 * size)
    control.lost(packetSize: size, now: 10_200_000, rtt: 100_000)
    #expect(control.window == 16 * size)
    #expect(!control.isInSlowStart)
    control.timedOut(packetSize: size, now: 11_000_000)
    #expect(control.window == size)
    #expect(control.isInSlowStart && control.slowStartThreshold == 8 * size)
  }

  @Test func theBaseDelayForgetsOldMinutes() {
    let minute = UTPDelayHistory.minute
    var history = UTPDelayHistory()
    history.add(5_000, at: 0)
    history.add(9_000, at: minute)
    history.add(8_000, at: minute + 1)
    #expect(history.base == 5_000)
    // Ten minutes on, the lowest of the first minute doesn't count anymore: a route that became longer stops fooling it.
    history.add(9_500, at: minute * 11)
    #expect(history.base == 8_000)
    history.add(9_700, at: minute * 12)
    #expect(history.base == 9_500)
    // Delays start over after 2^32 microseconds, and are compared by their distance.
    var wrapped = UTPDelayHistory()
    wrapped.add(.max - 10, at: 0)
    wrapped.add(5, at: minute)
    #expect(wrapped.base == UInt32.max - 10)
  }

  @Test func aClockThatRunsAheadIsNoQueue() {
    // For two minutes the peer's clock gains half a millisecond a second. The delays it reports for our packets grow by as
    // much, and ours of its packets fall by as much.
    func queue(seeingBothWays: Bool) -> UTPTime? {
      var control = UTPCongestion(packetSize: 1_200)
      for step in 0..<1_200 {
        let now = UTPTime(step) * 100_000
        let drift = UInt32(step * 50)
        control.noteForwardDelay(1_020_000 &+ drift, at: now)
        if seeingBothWays { control.noteReverseDelay(3_020_000 &- drift, at: now) }
      }
      return control.queuingDelay
    }
    #expect((queue(seeingBothWays: false) ?? 0) >= 50_000)
    #expect((queue(seeingBothWays: true) ?? .max) <= 5_000)
  }

  // MARK: Pacing

  @Test func pacingSpreadsAWindowOverTheRoundTrip() {
    var pacer = UTPPacer()
    #expect(pacer.allows(0))
    // 100 packets of 1000 bytes in 100 ms, a quarter faster: one every 0.8 ms, after what a late timer may catch up.
    var count = 0
    while pacer.allows(1_000_000) {
      pacer.sent(1_000, at: 1_000_000, window: 100_000, rtt: 100_000, isInSlowStart: false)
      count += 1
    }
    #expect(count == 6)
    #expect(pacer.next == 1_000_800)
    // Before a round trip is known, nothing is held back.
    pacer.sent(1_000, at: 2_000_000, window: 100_000, rtt: nil, isInSlowStart: true)
    #expect(pacer.allows(2_000_000))
  }

  // MARK: The size of packets

  /// Probes until the search ends, with a way that takes packets up to `limit` bytes.
  private func search(_ family: AddressFamily, limit: Int) -> UTPPathSize {
    var path = UTPPathSize(limits: .of(family))
    var now: UTPTime = 0
    var sequence: UInt16 = 0
    while let size = path.probeSize(at: now) {
      sequence &+= 1
      path.sent(UTPPathSize.Probe(size: size, sequence: sequence))
      if size <= limit { path.acknowledged(sequence, now: now) } else { path.lost(sequence, now: now) }
      now += 100_000
    }
    return path
  }

  @Test func findsTheLargestPacketThatGetsThrough() {
    #expect(search(.ipv4, limit: 1_500).current > 1_472 - UTPPathSize.precision)
    #expect(search(.ipv6, limit: 1_500).current > 1_452 - UTPPathSize.precision)
    let narrow = search(.ipv4, limit: 1_300)
    #expect(narrow.current <= 1_300 && narrow.current > 1_300 - UTPPathSize.precision)
    #expect(narrow.isSettled)
    // Where nothing larger than the start gets through, it stays there.
    #expect(search(.ipv4, limit: 1_000).current == 1_200)
  }

  @Test func fallsBackWhenLargePacketsStopGettingThrough() {
    var path = search(.ipv6, limit: 1_500)
    #expect(path.current > 1_400)
    path.blackHole(size: path.current, now: 1_000)
    #expect(path.current == 1_232)
    // Not again for a while.
    #expect(path.probeSize(at: 2_000) == nil)
    #expect(path.probeSize(at: 1_000 + UTPPathSize.searchAgain) != nil)
    // Another route searches at once.
    var moved = search(.ipv4, limit: 1_500)
    moved.routeChanged(now: 3_000)
    #expect(moved.current == 1_200)
    #expect(moved.probeSize(at: 3_000) != nil)
    // Where even the start doesn't get through, the floor does.
    var narrow = UTPPathSize(limits: .of(.ipv4))
    narrow.blackHole(size: 1_200, now: 0)
    #expect(narrow.current == 548)
  }
}
