import BenchKit
import Synchronization

/// Limits how fast bytes go, for the threads of the simulated peers. Whoever takes more than there is waits for the rest,
/// so several threads that share one bucket together get no more than its rate.
final class RateBucket: Sendable {
  private let rate: Double
  private let burst: Double
  private let state: Mutex<(tokens: Double, last: UInt64)>

  /// - Parameter burst: How many bytes may go at once after a pause.
  init(bytesPerSecond: Int, burst: Int? = nil) {
    rate = Double(max(bytesPerSecond, 1))
    self.burst = Double(burst ?? max(bytesPerSecond / 10, 64 * 1024))
    state = Mutex((Double(burst ?? max(bytesPerSecond / 10, 64 * 1024)), Monotonic.now))
  }

  func take(_ bytes: Int) {
    let wait = state.withLock { s -> Double in
      let now = Monotonic.now
      s.tokens = min(burst, s.tokens + Monotonic.seconds(from: s.last, to: now) * rate)
      s.last = now
      s.tokens -= Double(bytes)
      return s.tokens >= 0 ? 0 : -s.tokens / rate
    }
    Monotonic.sleep(seconds: wait)
  }
}

/// The line between this Mac's simulated peers and the client: how much all of them together can send, and how long
/// everything takes to arrive.
public struct LineProfile: Codable, Sendable, Hashable {
  public var name: String
  /// Bytes per second for all peers together.
  public var rate: Int
  /// Added to each peer's own delay.
  public var latencyMs: Int

  public init(name: String, rate: Int, latencyMs: Int) {
    self.name = name
    self.rate = rate
    self.latencyMs = latencyMs
  }

  /// "1gbit", "500mbit", "100mbit", or nil for no limit at all.
  public static func named(_ name: String) -> LineProfile? {
    switch name.lowercased() {
    case "10gbit": LineProfile(name: "10gbit", rate: 1_250_000_000, latencyMs: 1)
    case "1gbit": LineProfile(name: "1gbit", rate: 125_000_000, latencyMs: 5)
    case "500mbit": LineProfile(name: "500mbit", rate: 62_500_000, latencyMs: 10)
    case "100mbit": LineProfile(name: "100mbit", rate: 12_500_000, latencyMs: 20)
    default: nil
    }
  }
}
