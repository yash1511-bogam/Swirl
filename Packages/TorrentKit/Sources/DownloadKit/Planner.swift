import Foundation
import Synchronization

/// The stretch of the file one connection is loading. Another connection can take over the end of it, so the end can move
/// closer, but never below what was claimed already: claimed bytes belong to this connection alone.
final class Lane: Sendable {
  let id: Int
  private let bounds: Mutex<(start: Int64, position: Int64, end: Int64)>

  init(id: Int, range: Range<Int64>) {
    self.id = id
    bounds = Mutex((range.lowerBound, range.lowerBound, range.upperBound))
  }

  /// Where the current stretch began. What's between here and `position` is claimed, and on its way to the disk.
  var start: Int64 { bounds.withLock { $0.start } }
  var position: Int64 { bounds.withLock { $0.position } }
  var end: Int64 { bounds.withLock { $0.end } }
  var remaining: Int64 { bounds.withLock { max($0.end - $0.position, 0) } }

  /// Takes up to `count` bytes from the start of what's left: where they go, and how many still belong to this stretch.
  func claim(_ count: Int) -> (offset: Int64, count: Int) {
    bounds.withLock { bounds in
      let taken = Int(max(0, min(Int64(count), bounds.end - bounds.position)))
      defer { bounds.position += Int64(taken) }
      return (bounds.position, taken)
    }
  }

  /// Gives the stretch from `point` on to another connection. Nil if this one got there already, or nothing would be left.
  func split(at point: Int64) -> Range<Int64>? {
    bounds.withLock { bounds in
      guard point > bounds.position, point < bounds.end else { return nil }
      defer { bounds.end = point }
      return point..<bounds.end
    }
  }

  /// Ends the stretch where it is, and gives back what wasn't claimed.
  func cut() -> Range<Int64>? {
    bounds.withLock { bounds in
      guard bounds.end > bounds.position else { return nil }
      defer { bounds.end = bounds.position }
      return bounds.position..<bounds.end
    }
  }

  /// Starts a new stretch.
  func restart(_ range: Range<Int64>) { bounds.withLock { $0 = (range.lowerBound, range.lowerBound, range.upperBound) } }
}

/// Decides which bytes a connection loads next: the first that nobody loads, or else the second part of the stretch that
/// would take longest, split so that both connections finish at about the same time.
struct StretchPlanner {
  /// The smallest stretch that's worth a request of its own.
  var minimum: Int64 = 1 << 20
  /// Where stretches are cut, so that writes stay aligned.
  var alignment: Int64 = 64 << 10

  struct LaneView: Sendable {
    var id: Int
    /// Where its stretch began: everything from there to its end is taken.
    var start: Int64
    var position: Int64
    var end: Int64
    /// Bytes per second, 0 while that isn't known.
    var speed: Double
  }

  enum Plan: Equatable {
    case fresh(Range<Int64>)
    case split(lane: Int, at: Int64)
  }

  /// - Parameters:
  ///   - gaps: The bytes that aren't there yet.
  ///   - newSpeed: How fast the new connection is expected to be.
  ///   - window: Where stretches may lie: all of the file, or for a stream, a little ahead of what it took.
  ///   - longest: The longest fresh stretch, for streams, which need the next bytes soon.
  func next(gaps: [Range<Int64>], lanes: [LaneView], newSpeed: Double, window: Range<Int64>, longest: Int64? = nil) -> Plan? {
    let busy = ByteRanges(lanes.map { $0.start..<max($0.start, $0.end) })
    for gap in gaps {
      let lower = max(gap.lowerBound, window.lowerBound), upper = min(gap.upperBound, window.upperBound)
      guard lower < upper else { continue }
      for free in busy.gaps(in: lower..<upper) where !free.isEmpty {
        let end = longest.map { min(free.upperBound, free.lowerBound + max($0, minimum)) } ?? free.upperBound
        return .fresh(free.lowerBound..<end)
      }
    }
    let candidates = lanes.filter { $0.end - $0.position >= 2 * minimum && $0.position < window.upperBound }
    guard let slowest = candidates.max(by: { timeLeft($0) < timeLeft($1) }) else { return nil }
    let remaining = slowest.end - slowest.position
    let theirs = slowest.speed > 0 ? slowest.speed : max(newSpeed, 1)
    let mine = newSpeed > 0 ? newSpeed : theirs
    var point = slowest.position + Int64(Double(remaining) * theirs / (theirs + mine))
    point = (point + alignment - 1) / alignment * alignment
    point = min(max(point, slowest.position + alignment), slowest.end - minimum)
    guard point > slowest.position, point < slowest.end, point < window.upperBound else { return nil }
    return .split(lane: slowest.id, at: point)
  }

  private func timeLeft(_ lane: LaneView) -> Double { Double(lane.end - lane.position) / max(lane.speed, 1) }
}

/// Adds connections one at a time while each makes the download faster, and stops where one more doesn't help: then it
/// goes again. After a while it tries once more, since networks and servers change.
struct ConnectionController {
  enum Advice: Equatable { case add, remove, hold }

  /// How long to measure after a change.
  var settle: Duration = .seconds(3)
  /// How much faster one more connection has to make it.
  var gain = 1.12
  /// How long it stays where it settled before trying one more.
  var retry: Duration = .seconds(30)

  private var baseline: Double?
  private var changed: ContinuousClock.Instant?
  private var settled = false
  private var settledAt: ContinuousClock.Instant?

  init(settle: Duration = .seconds(3), gain: Double = 1.12, retry: Duration = .seconds(30)) {
    self.settle = settle
    self.gain = gain
    self.retry = retry
  }

  /// - Parameters:
  ///   - speed: Bytes per second over the last `settle`.
  ///   - worthMore: Whether there's enough left, and the server and memory allow one more.
  mutating func advise(now: ContinuousClock.Instant, connections: Int, limit: Int, speed: Double, worthMore: Bool) -> Advice {
    if connections > max(limit, 1) {
      changed = now
      return .remove
    }
    if let changed, now - changed < settle { return .hold }
    guard connections > 0 else { return .hold }
    if !settled {
      if let baseline, speed < baseline * gain {
        // The last one didn't make it faster, so it goes again, and this is where it stays for now.
        settled = true
        settledAt = now
        changed = now
        return connections > 1 ? .remove : .hold
      }
      baseline = speed
      guard worthMore, connections < limit else {
        settled = true
        settledAt = now
        return .hold
      }
      changed = now
      return .add
    }
    if worthMore, connections < limit, let settledAt, now - settledAt >= retry {
      settled = false
      baseline = speed
      changed = now
      return .add
    }
    return .hold
  }

  /// A server objected, or the network changed: measure again from what's left.
  mutating func reset(now: ContinuousClock.Instant) {
    baseline = nil
    settled = false
    changed = now
  }
}

/// What's known about one place a download comes from.
struct SourceStats: Sendable {
  /// From a Metalink file: lower is better.
  var priority: Int?
  /// Bytes per second while it's loading, smoothed.
  var speed: Double = 0
  var received: Int64 = 0
  /// In a row, without bytes in between.
  var failures = 0
  var errors = 0
  var waitUntil: ContinuousClock.Instant?
  var isDropped = false
  var connections = 0
  /// The most connections it may have.
  var limit: Int

  init(priority: Int?, limit: Int) {
    self.priority = priority
    self.limit = max(limit, 1)
  }

  func isUsable(at now: ContinuousClock.Instant) -> Bool { !isDropped && connections < limit && (waitUntil.map { $0 <= now } ?? true) }
}

/// Which source a new connection goes to: the one that's fastest for one more connection, so that the best are used most.
/// One that wasn't tried yet gets a turn, in the order of its priority, and errors count against it.
enum SourceChoice {
  static func pick(_ sources: [SourceStats], now: ContinuousClock.Instant, allowed: Set<Int>? = nil) -> Int? {
    let usable = sources.indices.filter { (allowed?.contains($0) ?? true) && sources[$0].isUsable(at: now) }
    guard !usable.isEmpty else { return nil }
    let measured = sources.filter { $0.speed > 0 }.map(\.speed)
    // A source nobody measured yet is assumed to be as fast as the best one, so that it gets tried.
    let hope = measured.max() ?? 1e9
    let ranked = sources.compactMap(\.priority).sorted()
    func score(_ index: Int) -> Double {
      let source = sources[index]
      var value = source.speed > 0 ? source.speed : hope
      if source.speed == 0, let priority = source.priority, let rank = ranked.firstIndex(of: priority) { value *= power(0.9, rank) }
      value *= power(0.6, min(source.failures, 20))
      return value / Double(source.connections + 1)
    }
    return usable.max { left, right in
      let (a, b) = (score(left), score(right))
      if a != b { return a < b }
      // Ties go to the better priority, then to the one that came first.
      let (p, q) = (sources[left].priority ?? 1_000_000, sources[right].priority ?? 1_000_000)
      return p != q ? p > q : left > right
    }
  }

  /// How long to wait after `failures` failures in a row: growing, with a little chance in it so that many don't come back at once.
  static func backoff(_ failures: Int, first: Duration, longest: Duration) -> Duration {
    let seconds = min(first.inSeconds * power(2, max(failures - 1, 0)), longest.inSeconds)
    return .milliseconds(Int(seconds * Double.random(in: 0.8...1.2) * 1_000))
  }

  private static func power(_ base: Double, _ exponent: Int) -> Double {
    var result = 1.0
    for _ in 0..<min(max(exponent, 0), 64) { result *= base }
    return result
  }
}

/// What servers have shown about themselves, for every later download from them while the app runs, and how many
/// connections all downloads have together.
final class ServerNotes: Sendable {
  private struct State {
    var limits: [String: Int] = [:]
    var open = 0
  }
  private let state = Mutex(State())
  let total: Int

  init(total: Int) { self.total = max(total, 1) }

  func limit(for host: String, standard: Int) -> Int { state.withLock { $0.limits[host] } ?? standard }

  /// The server objected to several connections, so from now on it gets one.
  func objected(_ host: String) {
    state.withLock { state in
      if state.limits.count > 1_000 { state.limits.removeAll() }
      state.limits[host] = 1
    }
  }

  /// A connection for any download, if all of them together have fewer than allowed.
  func takeConnection() -> Bool {
    let total = total
    return state.withLock { state in
      guard state.open < total else { return false }
      state.open += 1
      return true
    }
  }

  func giveConnection() { state.withLock { $0.open = max($0.open - 1, 0) } }
}
