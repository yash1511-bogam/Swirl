import Foundation

/// Microseconds on a manager's clock, which only goes forward.
typealias UTPTime = UInt64

/// The round trip time and the retransmission timeout that follows from it (RFC 6298, as BEP 29 has it), with Karn's rule:
/// only packets that were sent once are measured.
struct UTPRoundTrip: Sendable {
  /// Before anything was measured.
  static let initialTimeout: UTPTime = 1_000_000
  /// BEP 29's lower bound, which keeps a short round trip with a little jitter from retransmitting too eagerly.
  static let minimumTimeout: UTPTime = 500_000
  /// However often it timed out in a row.
  static let maximumTimeout: UTPTime = 16_000_000

  private(set) var smoothed: UTPTime?
  private(set) var variation: UTPTime = 0
  private(set) var lowest: UTPTime?

  var timeout: UTPTime {
    guard let smoothed else { return Self.initialTimeout }
    return min(max(smoothed + 4 * variation, Self.minimumTimeout), Self.maximumTimeout)
  }

  /// The timeout after `backoff` timeouts in a row: twice as long each time.
  func timeout(backoff: Int) -> UTPTime { min(timeout << UTPTime(min(max(backoff, 0), 8)), Self.maximumTimeout) }

  mutating func sample(_ measured: UTPTime) {
    let rtt = max(measured, 1)
    if let smoothed {
      let delta = smoothed > rtt ? smoothed - rtt : rtt - smoothed
      variation = (3 * variation + delta) / 4
      self.smoothed = (7 * smoothed + rtt) / 8
    } else {
      smoothed = rtt
      variation = rtt / 2
    }
    lowest = min(lowest ?? rtt, rtt)
  }
}

/// The lowest one-way delay of each of the last minutes (RFC 6817, 3.4.2). The base delay is the lowest of them, so a route
/// that became longer or clocks that drift apart stop fooling it within `minutes`, instead of the lowest ever counting
/// forever. Delays include the unknown difference between the two clocks and start over after 2^32 microseconds, so they're
/// only compared by their distance.
struct UTPDelayHistory: Sendable {
  static let minutes = 10
  static let minute: UTPTime = 60_000_000

  private struct Minute: Sendable {
    var lowest: UInt32
    var start: UTPTime
  }

  /// The newest last.
  private var history: [Minute] = []

  /// Whether `a` is lower than `b`.
  static func isLower(_ a: UInt32, _ b: UInt32) -> Bool { Int32(bitPattern: a &- b) < 0 }

  var base: UInt32? { history.map(\.lowest).min(by: Self.isLower) }

  mutating func add(_ sample: UInt32, at now: UTPTime) {
    if let last = history.last, now < last.start + Self.minute {
      if Self.isLower(sample, last.lowest) { history[history.count - 1].lowest = sample }
    } else {
      history.append(Minute(lowest: sample, start: now))
    }
    // Minutes without any sample count as minutes too.
    let oldest = now > Self.minute * UTPTime(Self.minutes) ? now - Self.minute * UTPTime(Self.minutes) : 0
    history.removeAll { $0.start < oldest }
    if history.count > Self.minutes { history.removeFirst(history.count - Self.minutes) }
  }

  /// Raises every minute's lowest by `amount`, but none above `ceiling`.
  mutating func raise(by amount: UInt32, notAbove ceiling: UInt32) {
    for index in history.indices {
      let old = history[index].lowest
      let raised = old &+ amount
      if !Self.isLower(ceiling, raised) {
        history[index].lowest = raised
      } else if Self.isLower(old, ceiling) {
        history[index].lowest = ceiling
      }
    }
  }

  mutating func reset() { history = [] }
}

/// Congestion control that yields (LEDBAT, RFC 6817). It measures how long packets wait in queues on the way, from the
/// delays the peer reports for ours, and keeps that wait near `target`: a link that someone else needs makes it slower
/// before they notice. Windows are in bytes.
///
/// - The base delay is the lowest of the last ten minutes, and the delay now the lowest of the last few samples.
/// - A quick start doubles the window each round trip, until the queue reaches half the target, a packet is lost, or the
///   window reaches half of what it was before a timeout.
/// - Below the target it grows by at most `gain` packets a round trip. Above it, it shrinks by a share of itself, so that
///   connections that share a queue end up with the same share of it, which a fixed step wouldn't do.
/// - A loss halves it, at most once a round trip, and a timeout starts again from one packet.
/// - It doesn't grow while it isn't used, and never beyond what the peer says it can take (the connection checks that).
/// - The peer's clock may run a little faster than ours: then the delays it reports for our packets grow, while ours of its
///   packets fall by as much. That fall is added to the base, no faster than clocks drift, so drift isn't taken for a queue.
struct UTPCongestion: Sendable {
  /// The queuing delay to aim for.
  static let target: UTPTime = 100_000
  /// Packets the window grows by each round trip without any queue.
  static let gain = 1.0
  /// The share of the window it shrinks by each round trip at twice the target, and less closer to it.
  static let decrease = 0.5
  static let minimumPackets = 2
  static let initialPackets = 2
  /// Unused room in the window, in packets, beyond which it doesn't grow (ALLOWED_INCREASE).
  static let allowedIncrease = 1
  static let largestWindow = 1 << 21
  /// Samples in the filter for the delay now.
  static let filterLength = 4
  /// Clocks drift apart by less than this many microseconds a second, which is 1000 parts per million.
  static let driftPerSecond: UTPTime = 1_000
  /// The most of drift that's saved up for correcting at once.
  static let largestCorrection: UTPTime = 100_000

  private var size: Double
  private(set) var slowStartThreshold = UTPCongestion.largestWindow
  private(set) var isInSlowStart = true
  private var forward = UTPDelayHistory()
  private var reverse = UTPDelayHistory()
  private var recent: [UInt32] = []
  private var lastCut: UTPTime?
  private var lastReverse: UTPTime?
  private var correction: UTPTime = 0

  init(packetSize: Int) { size = Double(Self.initialPackets * packetSize) }

  /// The window, in bytes.
  var window: Int { Int(size) }

  /// How long our packets wait in queues on the way now, once the peer has reported delays.
  var queuingDelay: UTPTime? {
    guard let base = forward.base, let current = recent.min(by: UTPDelayHistory.isLower) else { return nil }
    return UTPTime(max(Int32(bitPattern: current &- base), 0))
  }

  /// A delay that the peer reported for one of our packets.
  mutating func noteForwardDelay(_ sample: UInt32, at now: UTPTime) {
    guard sample != 0 else { return }
    forward.add(sample, at: now)
    recent.append(sample)
    if recent.count > Self.filterLength { recent.removeFirst(recent.count - Self.filterLength) }
  }

  /// How late a packet of the peer's arrived here, by the two clocks.
  mutating func noteReverseDelay(_ sample: UInt32, at now: UTPTime) {
    guard sample != 0 else { return }
    if let lastReverse, now > lastReverse {
      correction = min(correction + (now - lastReverse) * Self.driftPerSecond / 1_000_000, Self.largestCorrection)
    }
    lastReverse = now
    let before = reverse.base
    reverse.add(sample, at: now)
    guard let before, let after = reverse.base, UTPDelayHistory.isLower(after, before),
      let current = recent.min(by: UTPDelayHistory.isLower)
    else { return }
    let raise = min(UTPTime(before &- after), correction)
    guard raise > 0 else { return }
    correction -= raise
    forward.raise(by: UInt32(raise), notAbove: current)
  }

  /// `bytes` were acknowledged for the first time, of `flight` that were on their way before.
  mutating func acknowledged(_ bytes: Int, flight: Int, packetSize: Int) {
    guard bytes > 0, packetSize > 0 else { return }
    let queuing = queuingDelay ?? 0
    // A window that isn't used doesn't grow, or it would mean nothing once it's used.
    let isUnused = Double(flight + Self.allowedIncrease * packetSize) < size
    if isInSlowStart {
      if queuing > Self.target / 2 {
        isInSlowStart = false
      } else if !isUnused {
        size += Double(bytes)
        if size >= Double(slowStartThreshold) { isInSlowStart = false }
      }
    }
    if !isInSlowStart {
      let offTarget = max((Double(Self.target) - Double(queuing)) / Double(Self.target), -1)
      if offTarget >= 0 {
        if !isUnused { size += Self.gain * offTarget * Double(bytes) * Double(packetSize) / size }
      } else {
        size += Self.decrease * offTarget * Double(bytes)
      }
    }
    clamp(packetSize)
  }

  /// A packet was lost: half the window, at most once a round trip.
  mutating func lost(packetSize: Int, now: UTPTime, rtt: UTPTime) {
    if let lastCut, now >= lastCut, now - lastCut < rtt { return }
    lastCut = now
    size /= 2
    clamp(packetSize)
    slowStartThreshold = window
    isInSlowStart = false
  }

  /// Nothing came back in time: one packet, then quickly up to half of what it was.
  mutating func timedOut(packetSize: Int, now: UTPTime) {
    slowStartThreshold = max(window / 2, Self.minimumPackets * packetSize)
    size = Double(packetSize)
    isInSlowStart = true
    lastCut = now
  }

  /// Another route: what was measured before says nothing anymore. It starts again from a quick start, so that its own
  /// queue drains and the new base delay is measured without it.
  mutating func routeChanged(packetSize: Int) {
    forward.reset()
    reverse.reset()
    recent = []
    correction = 0
    lastReverse = nil
    size = Double(Self.initialPackets * packetSize)
    slowStartThreshold = Self.largestWindow
    isInSlowStart = true
    lastCut = nil
  }

  private mutating func clamp(_ packetSize: Int) {
    size = min(max(size, Double(Self.minimumPackets * packetSize)), Double(Self.largestWindow))
  }
}

/// Spreads a window's packets over the round trip instead of sending them all at once.
struct UTPPacer: Sendable {
  /// What a timer that fired late may send at once to catch up.
  static let catchUp: UTPTime = 4_000

  /// When the next packet may go.
  private(set) var next: UTPTime = 0

  func allows(_ now: UTPTime) -> Bool { next <= now }

  /// A packet of `bytes` went at `now`. Before the first round trip is known nothing is held back.
  mutating func sent(_ bytes: Int, at now: UTPTime, window: Int, rtt: UTPTime?, isInSlowStart: Bool) {
    guard let rtt, rtt > 0, window > 0 else {
      next = now
      return
    }
    // A little faster than a window a round trip, so that pacing alone never holds the connection back, and twice as fast
    // while the window still doubles.
    let speed = isInSlowStart ? 2.0 : 1.25
    let interval = UTPTime(Double(bytes) * Double(rtt) / (Double(window) * speed))
    next = max(next, now > Self.catchUp ? now - Self.catchUp : 0) + interval
  }

  mutating func reset() { next = 0 }
}

/// The largest packet that gets through on the way to one peer, found by trying (as RFC 8899 does for datagrams).
///
/// A connection starts at `base`, which nearly every way allows. Once it's sending, it tries larger sizes one probe at a
/// time, halving the distance between what got through and what didn't. A probe is an empty data packet that's padded
/// to its size, so that losing it loses nothing of the stream: it's sent again small, and its loss isn't taken for
/// congestion. A size counts as too large after `attempts` probes of it were lost. Ten minutes after a search ended, it
/// tries again, in case the route allows more. When large packets are lost again and again, or the route changed, it
/// falls back at once.
struct UTPPathSize: Sendable {
  /// Sizes of whole uTP packets: the UDP payload, without the 28 bytes of IPv4 and UDP or the 48 of IPv6 and UDP.
  struct Limits: Sendable, Hashable {
    /// What always gets through: in the smallest datagram every IPv4 host takes (576), or on IPv6's smallest link (1280).
    var floor: Int
    /// Where a connection starts.
    var base: Int
    /// The largest tried: what fits in a whole Ethernet frame (1500).
    var ceiling: Int

    static func of(_ family: AddressFamily) -> Limits {
      family == .ipv6 ? Limits(floor: 1232, base: 1232, ceiling: 1452) : Limits(floor: 548, base: 1200, ceiling: 1472)
    }
  }

  struct Probe: Sendable, Hashable {
    var size: Int
    var sequence: UInt16
  }

  /// Probes of one size that are lost before it counts as too large (MAX_PROBES).
  static let attempts = 3
  /// The search ends when the sizes left are closer together than this.
  static let precision = 16
  /// When a search that ended starts again (PMTU_RAISE_TIMER).
  static let searchAgain: UTPTime = 600_000_000
  /// Transmissions of one packet larger than `base`, all lost, after which the way counts as one that drops large packets.
  static let blackHoleTransmissions = 3

  let limits: Limits
  /// What every packet that's sent now may have at most.
  private(set) var current: Int
  /// The probe on its way.
  private(set) var probe: Probe?
  /// The largest that got through and the largest that may still get through, in this search.
  private var low: Int
  private var high: Int
  private var losses = 0
  /// When probing may go on.
  private var searchAt: UTPTime = 0

  init(limits: Limits) {
    self.limits = limits
    current = limits.base
    low = limits.base
    high = limits.ceiling
  }

  /// Whether the search has ended for now.
  var isSettled: Bool { high - low < Self.precision }

  /// The size to probe now, if a probe should go out.
  mutating func probeSize(at now: UTPTime) -> Int? {
    guard probe == nil, now >= searchAt else { return nil }
    if isSettled {
      // Ten minutes are over: maybe the route allows more now.
      guard current < limits.ceiling else { return nil }
      low = current
      high = limits.ceiling
      if isSettled { return nil }
    }
    return max((low + high + 1) / 2 / 4 * 4, low + 4)
  }

  mutating func sent(_ probe: Probe) { self.probe = probe }

  /// The probe arrived: packets may be that large.
  mutating func acknowledged(_ sequence: UInt16, now: UTPTime) {
    guard let probe, probe.sequence == sequence else { return }
    self.probe = nil
    losses = 0
    low = max(low, probe.size)
    high = max(high, low)
    current = max(current, low)
    if isSettled { searchAt = now + Self.searchAgain }
  }

  /// The probe was lost.
  mutating func lost(_ sequence: UInt16, now: UTPTime) {
    guard let probe, probe.sequence == sequence else { return }
    self.probe = nil
    losses += 1
    guard losses >= Self.attempts else { return }
    losses = 0
    high = max(probe.size - 1, low)
    if isSettled { searchAt = now + Self.searchAgain }
  }

  /// A packet of `size` was lost so often that the way may not take packets that large anymore: down to the base, or to
  /// the floor if even the base doesn't get through, and a new search only after a while.
  mutating func blackHole(size: Int, now: UTPTime) {
    guard size > limits.floor else { return }
    current = size > limits.base ? min(current, limits.base) : limits.floor
    low = current
    high = current
    probe = nil
    losses = 0
    searchAt = now + Self.searchAgain
  }

  /// Another route: back to the base, and search again at once.
  mutating func routeChanged(now: UTPTime) {
    current = limits.base
    low = limits.base
    high = limits.ceiling
    probe = nil
    losses = 0
    searchAt = now
  }
}
