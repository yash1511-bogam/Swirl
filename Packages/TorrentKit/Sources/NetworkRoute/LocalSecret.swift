#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Synchronization

/// The random part in the addresses of the servers that only answer on this device: the stream server for torrents, cloud
/// playback, live playback and the relay. Any app on the device can find their ports, so what's behind them goes only to whoever
/// was given an address. A key that's new with each start makes one part for each file, so knowing one address opens nothing else.
public struct LocalSecret: Sendable {
  private let key = SymmetricKey(size: .bits256)

  public init() {}

  /// The part of the address for `name`, such as one file of a torrent: 128 bits as 32 hexadecimal digits.
  public func token(for name: String) -> String { Self.hex(HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key).prefix(16)) }

  /// Whether a request's `token` is the one for `name`. It takes the same time wherever the two differ.
  public func opens(_ token: some StringProtocol, _ name: String) -> Bool { Self.same(token, self.token(for: name)) }

  /// 128 random bits from the system's generator, as 32 hexadecimal digits.
  public static func random() -> String {
    var generator = SystemRandomNumberGenerator()
    return hex((0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) })
  }

  /// Compares in a time that doesn't depend on where they differ, so that the time a refusal takes says nothing about the secret.
  public static func same(_ a: some StringProtocol, _ b: some StringProtocol) -> Bool {
    let a = Array(a.utf8), b = Array(b.utf8)
    var difference = UInt8(truncatingIfNeeded: a.count ^ b.count)
    for index in 0..<max(a.count, b.count) {
      difference |= (index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0)
    }
    return difference == 0 && a.count == b.count
  }

  private static func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var text: [UInt8] = []
    for byte in bytes { text += [digits[Int(byte >> 4)], digits[Int(byte & 15)]] }
    return String(decoding: text, as: UTF8.self)
  }
}

/// Slows down whoever keeps guessing the secret part of a local server's address. There are a few wrong guesses to spare, and
/// one more comes back each second. Once they're used up, every request waits a second before it's looked at, the right ones
/// too, so that asking many at once doesn't tell sooner which one was right. A player that has its address keeps working.
public final class GuessLimit: Sendable {
  private struct State {
    var spare: Double
    var counted: ContinuousClock.Instant
  }

  private let state: Mutex<State>
  private let spare: Double

  public init(spare: Int = 32) {
    self.spare = Double(spare)
    state = Mutex(State(spare: Double(spare), counted: .now))
  }

  /// Whether requests have to wait now.
  public var isSlowed: Bool { state.withLock { refill(&$0) < 1 } }

  /// Call before looking at the secret of a request.
  public func pause() async {
    if isSlowed { try? await Task.sleep(for: .seconds(1)) }
  }

  /// Call when a request had a wrong secret.
  public func wrong() {
    state.withLock { state in
      // Never far below nothing, so that a burst doesn't slow the player for long after it's over.
      let left = refill(&state) - 1
      state.spare = max(left, -spare)
    }
  }

  private func refill(_ state: inout State) -> Double {
    let now = ContinuousClock.now, elapsed = now - state.counted
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    state.spare = min(spare, state.spare + seconds)
    state.counted = now
    return state.spare
  }
}
