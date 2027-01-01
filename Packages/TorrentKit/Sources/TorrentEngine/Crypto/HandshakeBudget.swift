import Foundation
import Synchronization

/// How many Diffie-Hellman steps Message Stream Encryption may compute, for the whole session.
///
/// That step is the only costly part of starting an encrypted connection, and it has to be computed before the other side can
/// show that it knows a torrent here: strangers who start and never finish, again and again, would otherwise keep the device
/// busy. So every step takes a token from a bucket that fills at a steady pace and that both directions share, and a
/// stranger's also takes one from a small bucket of its address. A stranger who finds none is let go at once, before anything
/// is computed. Connections that this device opens are its own choice: they only count in the shared bucket, wait a moment
/// for a token there if they have to, and have the last few tokens to themselves, so that a crowd of strangers can't keep
/// Swirl from its own peers.
final class HandshakeBudget: Sendable {
  struct Limits: Sendable, Hashable {
    /// Steps a second for the whole session, and how many it may compute at once after a quiet while.
    var perSecond: Double = 30
    var burst: Double = 60
    /// The last of the shared tokens, which strangers can't take.
    var reserved: Double = 15
    /// For one stranger's address, or one IPv6 /64, which a single computer usually has all of: steps at once, and then one
    /// this often. This device and the local network only count in the shared bucket, as several devices of one's own, or a
    /// test network, share few addresses there.
    var perAddress: Double = 6
    var addressRefill: Duration = .seconds(10)
    /// The longest one of this device's own connections waits for a token.
    var longestWait: Duration = .seconds(5)
    /// How many addresses are remembered at most. Those whose bucket is full again go first, then the older half.
    var addresses = 4_096
  }

  let limits: Limits
  private let clock: @Sendable () -> ContinuousClock.Instant
  private let sleep: @Sendable (Duration) async -> Void
  private let state: Mutex<State>

  private struct Bucket {
    var tokens: Double
    var last: ContinuousClock.Instant

    /// Adds what came since `last`, `perSecond` a second, up to `capacity`.
    mutating func refill(at now: ContinuousClock.Instant, perSecond: Double, capacity: Double) {
      if now > last {
        tokens = min(capacity, tokens + HandshakeBudget.seconds(now - last) * perSecond)
        last = now
      }
    }
  }

  private struct State {
    var shared: Bucket
    var addresses: [AddressKey: Bucket] = [:]
    var admitted = 0
    var refused = 0
  }

  /// - Parameters:
  ///   - clock: The time; tests give one of their own.
  ///   - sleep: How a connection of this device's own waits for a token; tests move their clock instead.
  init(
    limits: Limits = Limits(), clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.limits = limits
    self.clock = clock
    self.sleep = sleep
    state = Mutex(State(shared: Bucket(tokens: limits.burst, last: clock())))
  }

  /// How many steps were allowed and refused so far.
  var counts: (admitted: Int, refused: Int) { state.withLock { ($0.admitted, $0.refused) } }

  /// How many strangers' addresses are remembered now.
  var rememberedAddresses: Int { state.withLock { $0.addresses.count } }

  /// Takes a token for a stranger's handshake from its address's bucket and the shared one, beyond the reserved tokens.
  /// False if either has none, and then nothing is taken.
  func admitIncoming(from host: String) -> Bool {
    let address = AddressKey(host)
    let isOwnNetwork = address.map { $0.isLoopback || $0.isLocalNetwork } ?? false
    let key = Self.group(address)
    let limits = self.limits
    let now = clock()
    return state.withLock { s in
      s.shared.refill(at: now, perSecond: limits.perSecond, capacity: limits.burst)
      guard s.shared.tokens >= limits.reserved + 1 else {
        s.refused += 1
        return false
      }
      if !isOwnNetwork {
        var bucket = s.addresses[key] ?? Bucket(tokens: limits.perAddress, last: now)
        bucket.refill(at: now, perSecond: 1 / max(Self.seconds(limits.addressRefill), 0.001), capacity: limits.perAddress)
        guard bucket.tokens >= 1 else {
          s.refused += 1
          return false
        }
        bucket.tokens -= 1
        Self.remember(bucket, for: key, in: &s, now: now, limits: limits)
      }
      s.shared.tokens -= 1
      s.admitted += 1
      return true
    }
  }

  /// Takes a token for a handshake that this device starts, waiting for one at most `longestWait`. False if none came.
  func admitOutgoing() async -> Bool {
    let limits = self.limits
    let giveUp = clock() + limits.longestWait
    while true {
      let now = clock()
      let wait = state.withLock { s -> Duration? in
        s.shared.refill(at: now, perSecond: limits.perSecond, capacity: limits.burst)
        guard s.shared.tokens < 1 else {
          s.shared.tokens -= 1
          s.admitted += 1
          return nil
        }
        return .seconds((1 - s.shared.tokens) / max(limits.perSecond, 0.001))
      }
      guard let wait else { return true }
      let left = giveUp - now
      guard left > .zero, !Task.isCancelled else {
        state.withLock { $0.refused += 1 }
        return false
      }
      await self.sleep(max(min(wait, left), .milliseconds(1)))
    }
  }

  /// One computer has an IPv4 address or an IPv6 /64. Hosts that aren't addresses share one bucket.
  private static func group(_ address: AddressKey?) -> AddressKey {
    switch address {
    case .v4(let value)?: .v4(value)
    case .v6(let value)?: .v6((value >> 64) << 64)
    case nil: .v4(0)
    }
  }

  private static func remember(_ bucket: Bucket, for key: AddressKey, in s: inout State, now: ContinuousClock.Instant, limits: Limits) {
    if s.addresses[key] == nil, s.addresses.count >= limits.addresses {
      // A bucket that has had time to fill again holds nothing worth keeping.
      let full = limits.addressRefill * limits.perAddress
      s.addresses = s.addresses.filter { now - $0.value.last < full }
      if s.addresses.count >= limits.addresses {
        let newer = s.addresses.sorted { $0.value.last > $1.value.last }.prefix(limits.addresses / 2)
        s.addresses = Dictionary(uniqueKeysWithValues: newer.map { ($0.key, $0.value) })
      }
    }
    s.addresses[key] = bucket
  }

  fileprivate static func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }
}
