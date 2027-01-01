import Foundation

/// How much the server takes from other devices, and for how long it waits. Everything that comes from afar has a limit.
public struct RemoteLimits: Sendable, Hashable {
  /// The largest message after a device was recognized, such as a torrent file that's sent along.
  public var message = 4 << 20
  /// The largest message before that, from anyone in the network.
  public var greeting = 16 << 10
  /// The largest message the server sends. A larger answer becomes an error instead.
  public var outgoing = 16 << 20
  public var connections = 32
  public var connectionsPerDevice = 4
  /// Connections whose device isn't known yet, in all and from one address.
  public var strangers = 8
  public var strangersPerAddress = 2
  /// Calls that a device may have running at the same time.
  public var callsInFlight = 16
  /// Calls in a minute, and how many may come at once after a quiet time.
  public var callsPerMinute = 600
  public var callBurst = 60
  /// Until the first message, and between the steps of pairing.
  public var greetingTime: Duration = .seconds(10)
  public var pairingStepTime: Duration = .seconds(60)
  /// A connection without any message for this long is over. Devices send a ping every 30 seconds.
  public var idleTime: Duration = .seconds(90)
  /// Bytes that a device hasn't taken yet: above the first, updates wait and are sent together later; above the second, the
  /// connection is closed.
  public var congested = 1 << 20
  public var pending = 8 << 20
  /// Answers that are kept, so that a call that's sent again after a lost connection isn't done twice.
  public var onceKeys = 1_024
  public var onceTime: Duration = .seconds(600)
  /// Wrong codes before a pairing code no longer works.
  public var codeAttempts = 3

  public init() {}
}

/// Waits that grow after every failed try from one address (1, 2, 4 … seconds, at most 15 minutes), so that guessing gets slower
/// and slower. An hour without failures forgets them.
struct AttemptLimiter: Sendable {
  private struct Entry: Sendable {
    var failures: Int
    var until: Date
    var last: Date
  }

  private var entries: [String: Entry] = [:]
  private let longest: TimeInterval = 900
  private let forgetAfter: TimeInterval = 3_600
  private let capacity = 4_096

  /// The seconds that are left to wait, or nil when a try is allowed now.
  func waiting(_ key: String, now: Date) -> TimeInterval? {
    guard let entry = entries[key], entry.until > now else { return nil }
    return entry.until.timeIntervalSince(now)
  }

  mutating func failed(_ key: String, now: Date) {
    var entry = entries[key] ?? Entry(failures: 0, until: now, last: now)
    if now.timeIntervalSince(entry.last) > forgetAfter { entry.failures = 0 }
    entry.failures += 1
    entry.last = now
    entry.until = now.addingTimeInterval(min(Double(1 << min(entry.failures - 1, 12)), longest))
    entries[key] = entry
    if entries.count > capacity { prune(now) }
  }

  mutating func succeeded(_ key: String) { entries[key] = nil }

  private mutating func prune(_ now: Date) {
    entries = entries.filter { now.timeIntervalSince($0.value.last) < forgetAfter }
    // Someone with very many addresses still can't make the list grow without end.
    if entries.count > capacity {
      let newest = entries.sorted { $0.value.last > $1.value.last }.prefix(capacity / 2)
      entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }
  }
}

/// A token bucket for one device's calls.
struct CallBudget: Sendable {
  private var tokens: Double
  private var last: Date
  private let capacity: Double
  private let rate: Double

  init(_ limits: RemoteLimits, now: Date) {
    capacity = Double(max(limits.callBurst, 1))
    rate = Double(max(limits.callsPerMinute, 1)) / 60
    tokens = capacity
    last = now
  }

  mutating func take(now: Date) -> Bool {
    tokens = min(capacity, tokens + max(0, now.timeIntervalSince(last)) * rate)
    last = now
    guard tokens >= 1 else { return false }
    tokens -= 1
    return true
  }
}

extension Duration {
  var timeInterval: TimeInterval { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
