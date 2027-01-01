import Foundation
import Synchronization

/// A synchronous token bucket shared by the session (global limit) and each torrent.
///
/// Unlike the async `TokenBucket`, callers never suspend inside it: request scheduling asks
/// how many bytes it may use right now and defers the rest to its next tick, so a low limit
/// never blocks the torrent's actor.
final class RateLimiter: Sendable {
  private struct State {
    var rate: Int?
    var tokens: Double = 0
    var last = ContinuousClock.now
  }
  private let state: Mutex<State>

  init(rate: Int? = nil) {
    state = Mutex(State(rate: rate.flatMap { $0 > 0 ? $0 : nil }, tokens: Double(rate ?? 0)))
  }

  var rate: Int? { state.withLock { $0.rate } }

  func setRate(_ rate: Int?) {
    state.withLock { s in
      Self.refill(&s)
      s.rate = rate.flatMap { $0 > 0 ? $0 : nil }
      if let r = s.rate { s.tokens = min(s.tokens, Double(r)) }
    }
  }

  private static func refill(_ s: inout State) {
    let now = ContinuousClock.now
    let elapsed = now - s.last
    s.last = now
    guard let rate = s.rate else { return }
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    // Allow up to one second of burst.
    s.tokens = min(Double(rate), s.tokens + seconds * Double(rate))
  }

  /// Bytes available right now without consuming them (`Int.max` when unlimited).
  var available: Int {
    state.withLock { s in
      Self.refill(&s)
      guard s.rate != nil else { return Int.max }
      return max(Int(s.tokens), 0)
    }
  }

  func consume(_ bytes: Int) {
    state.withLock { s in
      Self.refill(&s)
      if s.rate != nil { s.tokens -= Double(bytes) }
    }
  }

  /// Seconds until `bytes` would be available (0 when unlimited or already available).
  func delay(for bytes: Int) -> Double {
    state.withLock { s in
      Self.refill(&s)
      guard let rate = s.rate else { return 0 }
      let deficit = Double(bytes) - s.tokens
      return deficit <= 0 ? 0 : deficit / Double(rate)
    }
  }
}

/// A pair of limiters applied together (torrent and global).
struct LimiterChain: Sendable {
  var limiters: [RateLimiter]

  var available: Int { limiters.map(\.available).min() ?? Int.max }
  func consume(_ bytes: Int) { limiters.forEach { $0.consume(bytes) } }
  func delay(for bytes: Int) -> Double { limiters.map { $0.delay(for: bytes) }.max() ?? 0 }

  /// The most that one step takes, so that whoever shares a limiter gets turns of the same size, however much each asks for.
  static let largestStep = 64 << 10

  /// Waits until `bytes` may be sent, then consumes them. That goes in steps: a limiter holds at most a second's worth, which
  /// a larger amount would never fit into, and others that wait for the same limiter get their turns in between.
  func acquire(_ bytes: Int) async {
    var left = bytes
    while left > 0 {
      let count = Self.step(left, lowest: limiters.compactMap(\.rate).min())
      while true {
        let wait = delay(for: count)
        if wait <= 0 { break }
        try? await Task.sleep(for: .milliseconds(Int(min(wait, 1) * 1000) + 5))
        if Task.isCancelled { return }
      }
      consume(count)
      left -= count
    }
  }

  /// The next step of what's left: all of it without a limit, and otherwise no more than half of what the lowest one holds.
  static func step(_ left: Int, lowest: Int?) -> Int {
    guard let lowest else { return left }
    return min(left, max(min(lowest / 2, largestStep), 1))
  }
}

/// A shared, lock-protected value that closures can capture (unlike a bare `Mutex`).
final class Locked<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  func withLock<R>(_ body: (inout Value) -> R) -> R { mutex.withLock { body(&$0) } }
}
