import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// One side of a bulk transfer that doesn't end: it keeps the channel's send buffer fed, as a seed with much to give does.
final class EndlessSender {
  let channel: UTPChannel
  private let chunk = lineBytes(16_384, salt: 11)
  private let isWriting = Locked(false)

  init(_ channel: UTPChannel) { self.channel = channel }

  func step() {
    guard !isWriting.withLock({ $0 }) else { return }
    isWriting.withLock { $0 = true }
    let flag = isWriting
    channel.enqueue(chunk) { _ in flag.withLock { $0 = false } }
  }
}

/// The other side: counts what arrives, and keeps nothing.
final class LineCounter {
  let channel: UTPChannel
  private(set) var received = 0

  init(_ channel: UTPChannel) { self.channel = channel }

  func step() { received += channel.available(upTo: 1 << 20).count }
}

/// What uTP leaves for others on a line that it fills. The queue it builds at a bottleneck stays within LEDBAT's
/// target, so that whatever else the home sends waits about 100 ms more at the most, and connections that share the
/// bottleneck share it fairly. On the simulated line of UTPLineTests, with a clock of its own, so that it runs the same on
/// every machine and in a moment.
@Suite("uTP beside others", .timeLimit(.minutes(2)))
struct UTPSharingTests {
  let a = PeerAddress(host: "10.0.0.1", port: 6881)
  let b = PeerAddress(host: "10.0.0.2", port: 6881)

  /// The largest datagram uTP sends over IPv4: what an Ethernet frame leaves after IPv4's and UDP's headers.
  static let largestDatagram = UTPPathSize.Limits.of(.ipv4).ceiling

  /// The longest wait at a bottleneck that still keeps to the target: the target, and the time two whole packets take at the
  /// line's rate for each connection that sends there. Packets go whole, so one that leaves just as the queue reaches the
  /// target can find one more ahead of it than the window meant, and the delay that the window follows is always that of a
  /// packet that left a moment before. Connections that share the queue each do both.
  static func longestWait(rate: Int, connections: Int = 1) -> UTPTime {
    UTPCongestion.target + 2 * UTPTime(max(connections, 1)) * UTPTime(largestDatagram) * 1_000_000 / UTPTime(max(rate, 1))
  }

  struct Bottleneck: Sendable, CustomTestStringConvertible {
    /// Bytes a second that the line takes from the side that uploads.
    var rate: Int
    /// One way, in microseconds.
    var delay: UTPTime
    /// How long the quick start may take before every packet has to keep to the target.
    var settle: UTPTime

    var testDescription: String { "\(rate / 1_000) KB/s, \(delay / 1_000) ms" }
  }

  /// A home's upload, full with uTP for half a minute. Every packet that enters the queue after the quick start, which is
  /// what a call or a game of the same home would wait behind, waits no longer than the target. And the line stays busy:
  /// a queue far below the target would mean that uTP leaves the line empty instead.
  @Test(arguments: [
    Bottleneck(rate: 500_000, delay: 20_000, settle: 5_000_000),
    Bottleneck(rate: 2_000_000, delay: 40_000, settle: 8_000_000),
  ])
  func othersWaitNoLongerThanTheTargetBehindAFullUpload(_ bottleneck: Bottleneck) throws {
    let line = SimulatedLine(seed: 31 + UInt64(bottleneck.rate / 100_000))
    line.standard = LineConditions(delay: bottleneck.delay...bottleneck.delay)
    line.conditions[a] = LineConditions(delay: bottleneck.delay...bottleneck.delay, rate: bottleneck.rate)
    let ma = line.manager(at: a), mb = line.manager(at: b)
    let accepted = Locked<[UTPChannel]>([])
    mb.accept { channel in accepted.withLock { $0.append(channel) } }
    let channel = try ma.channel(to: b, isPrivate: false)
    channel.connect(timeout: .seconds(30))
    let sender = EndlessSender(channel)
    var counter: LineCounter?
    let started = line.clock.now
    func step() {
      if counter == nil, let incoming = accepted.withLock({ $0.first }) { counter = LineCounter(incoming) }
      sender.step()
      counter?.step()
    }
    line.run([ma, mb], for: bottleneck.settle) {
      step()
      return false
    }
    let before = counter?.received ?? 0
    let window: UTPTime = 20_000_000
    line.run([ma, mb], for: window) {
      step()
      return false
    }
    let received = try #require(counter).received - before
    let settled = line.waits.filter { $0.start > started + bottleneck.settle }.map { $0.wait }.sorted()
    try #require(settled.count > 1_000)
    let longest = try #require(settled.last)
    let median = settled[settled.count / 2]
    #expect(longest <= Self.longestWait(rate: bottleneck.rate), "The longest wait was \(longest / 1_000) ms, the median \(median / 1_000) ms")
    #expect(median >= UTPCongestion.target / 2, "The median wait was \(median / 1_000) ms: uTP leaves the line empty")
    // Nine tenths of what the line takes arrives: the headers of uTP, IPv4 and UDP are the rest.
    #expect(Double(received) >= 0.9 * Double(bottleneck.rate) * Double(window) / 1_000_000)
    #expect(ma.counts.malformed == 0 && mb.counts.malformed == 0)
  }

  /// Connections from one device that start together and share its upload end up with the same share of it, because LEDBAT
  /// shrinks a window above the target by a part of itself (UTPCongestion.swift). The shares are counted over 20 seconds
  /// after the quick start, at the other end.
  @Test(arguments: [2, 3, 5]) func connectionsThatStartTogetherShareABottleneckFairly(_ count: Int) throws {
    let line = SimulatedLine(seed: 37 + UInt64(count))
    let rate = 1_000_000
    line.standard = LineConditions(delay: 20_000...20_000)
    line.conditions[a] = LineConditions(delay: 20_000...20_000, rate: rate)
    // Each to a peer of its own, as uploads go. One peer alone keeps the fifth that opens at once waiting
    // (halfOpenPerHost in UTPManager), and that one would find the others' queue already there.
    let peers = (0..<count).map { PeerAddress(host: "10.0.0.\($0 + 2)", port: 6881) }
    let ma = line.manager(at: a), others = peers.map { line.manager(at: $0) }
    let accepted = Locked<[UTPChannel]>([])
    for other in others { other.accept { channel in accepted.withLock { $0.append(channel) } } }
    let channels = try peers.map { try ma.channel(to: $0, isPrivate: false) }
    for channel in channels { channel.connect(timeout: .seconds(30)) }
    let senders = channels.map(EndlessSender.init)
    var counters: [LineCounter] = []
    let started = line.clock.now
    func step() {
      for incoming in accepted.withLock({ $0 }).dropFirst(counters.count) { counters.append(LineCounter(incoming)) }
      for sender in senders { sender.step() }
      for counter in counters { counter.step() }
    }
    line.run([ma] + others, for: 10_000_000) {
      step()
      return false
    }
    try #require(counters.count == count)
    let before = counters.map(\.received)
    let window: UTPTime = 20_000_000
    line.run([ma] + others, for: window) {
      step()
      return false
    }
    let shares = zip(counters, before).map { Double($0.received - $1) }
    let total = shares.reduce(0, +)
    // Together they fill the line, as one does.
    #expect(total >= 0.9 * Double(rate) * Double(window) / 1_000_000)
    // Nobody gets much more or much less than an equal share.
    let fair = total / Double(count)
    for (index, share) in shares.enumerated() {
      #expect(share >= 0.8 * fair && share <= 1.2 * fair, "Connection \(index + 1) of \(count) got \(Int(share / fair * 100)) % of an equal share")
    }
    // Jain's index: 1 when all get the same, 1/count when one gets everything.
    let squares = shares.reduce(0) { $0 + $1 * $1 }
    #expect(total * total / (Double(count) * squares) >= 0.97)
    // The queue they build together keeps to the target as one connection's does, with each one's two packets.
    let settled = line.waits.filter { $0.start > started + 10_000_000 }.map { $0.wait }
    #expect((settled.max() ?? .max) <= Self.longestWait(rate: rate, connections: count))
  }
}
