import Foundation
import Synchronization

/// Where a manager's time comes from: the system's in the app, one that's moved forward by hand in tests, so that nothing
/// they check depends on how fast the computer is.
protocol UTPClock: Sendable {
  /// Microseconds since some start. It never goes back.
  var now: UTPTime { get }
}

struct UTPSystemClock: UTPClock {
  private let origin = ContinuousClock.now

  var now: UTPTime {
    let (seconds, attoseconds) = (ContinuousClock.now - origin).components
    return UTPTime(max(seconds, 0)) * 1_000_000 + UTPTime(max(attoseconds, 0) / 1_000_000_000_000)
  }
}

final class UTPManualClock: UTPClock {
  private let time: Mutex<UTPTime>

  init(_ start: UTPTime = 1_000_000) { time = Mutex(start) }

  var now: UTPTime { time.withLock { $0 } }

  func advance(to instant: UTPTime) { time.withLock { $0 = max($0, instant) } }
  func advance(by amount: UTPTime) { time.withLock { $0 += amount } }
}

/// Connection IDs and first sequence numbers: from the system's randomness, so that nobody can guess them to slip packets
/// into a connection, or from a seed in tests.
struct UTPRandom: RandomNumberGenerator, Sendable {
  private var seeded: UInt64?

  init(seed: UInt64? = nil) { seeded = seed }

  mutating func next() -> UInt64 {
    guard var state = seeded else {
      var system = SystemRandomNumberGenerator()
      return system.next()
    }
    // SplitMix64.
    state &+= 0x9E37_79B9_7F4A_7C15
    seeded = state
    var mixed = state
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
    return mixed ^ (mixed >> 31)
  }
}

/// What a manager allows, so that strangers can't take more than their share of it.
struct UTPLimits: Sendable, Hashable {
  /// Connections at once, in both directions.
  var connections = 1024
  /// Connections with one host, in both directions.
  var perHost = 8
  /// Incoming connections whose opener hasn't shown yet that it got the answer, from everyone and from one host.
  var halfOpen = 64
  var halfOpenPerHost = 4
  /// How long such a connection waits for it, in microseconds.
  var halfOpenTime: UTPTime = 15_000_000
  /// Outgoing connections waiting for their answer.
  var connecting = 128
  /// Answers to new connections, per second and at once.
  var answersPerSecond = 64
  var answerBurst = 128
  /// Packets that arrived out of order and wait for those before them, per connection.
  var reorderPackets = 512
  /// Bytes per connection that the app hasn't read yet or that wait for the packets before them. The window that's
  /// advertised is what's left of it.
  var receiveBuffer = 1 << 20
  /// Bytes per connection that wait to be sent or to be acknowledged. Beyond it, writers wait.
  var sendBuffer = 1 << 20
  /// Packets on their way at once, per connection. Far below half the space of sequence numbers.
  var packetsInFlight = 1024
  /// What an incoming connection may send for each byte it received, until it's confirmed. Never much more, so that a
  /// forged sender's address can't make this device flood someone.
  var amplification = 3

  init() {}
}

/// Bytes in order, taken from the front without copying what stays.
struct UTPByteQueue: Sendable {
  private var chunks: [Data] = []
  private var head = 0
  /// What's taken of `chunks[head]` already.
  private var offset = 0
  private(set) var count = 0

  var isEmpty: Bool { count == 0 }

  mutating func append(_ data: Data) {
    guard !data.isEmpty else { return }
    chunks.append(data)
    count += data.count
  }

  /// Takes up to `maximum` bytes from the front.
  mutating func take(_ maximum: Int) -> Data {
    let wanted = min(max(maximum, 0), count)
    guard wanted > 0 else { return Data() }
    if offset == 0, chunks[head].count == wanted {
      let whole = chunks[head]
      head += 1
      count -= wanted
      compact()
      return whole
    }
    var result = Data(capacity: wanted)
    while result.count < wanted {
      let chunk = chunks[head]
      let start = chunk.startIndex + offset
      let part = min(chunk.count - offset, wanted - result.count)
      result.append(chunk[start..<(start + part)])
      offset += part
      if offset == chunk.count {
        head += 1
        offset = 0
      }
    }
    count -= wanted
    compact()
    return result
  }

  mutating func removeAll() {
    chunks = []
    head = 0
    offset = 0
    count = 0
  }

  private mutating func compact() {
    if head == chunks.count {
      chunks.removeAll(keepingCapacity: true)
      head = 0
    } else if head >= 64, head * 2 >= chunks.count {
      chunks.removeFirst(head)
      head = 0
    }
  }
}

/// A manager's account in the memory budget, where uTP's buffers count as `MemoryUse.utp`.
final class UTPMemory: Sendable {
  static let owner = "uTP"
  /// Promised to the account, so that a few connections always get on however busy the others are.
  static let guaranteed = 2 << 20

  let budget: MemoryBudget
  let owner: String

  init(budget: MemoryBudget, owner: String = UTPMemory.owner) {
    self.budget = budget
    self.owner = owner
    budget.open(owner, guaranteed: Self.guaranteed)
  }

  func take(_ bytes: Int) -> MemoryHold? { budget.takeNow(bytes, for: owner, as: .utp) }

  func close() { budget.close(owner) }
}

/// What one connection has counted in the budget. It's counted in steps, so that the budget isn't asked about every
/// packet, and nothing stays counted while the connection keeps nothing.
struct UTPMemoryCounter: Sendable {
  static let step = 16 << 10

  private var holds: [MemoryHold] = []
  private(set) var counted = 0

  /// Counts at least `bytes` in all. False if there's no room for that much now: what was counted stays.
  mutating func cover(_ bytes: Int, in memory: UTPMemory?) -> Bool {
    guard let memory else { return true }
    guard bytes > counted else {
      trim(to: bytes)
      return true
    }
    let missing = bytes - counted
    let rounded = (missing + Self.step - 1) / Self.step * Self.step
    guard let hold = memory.take(rounded) ?? memory.take(missing) else { return false }
    holds.append(hold)
    counted += hold.bytes
    return true
  }

  /// Gives back what's more than a step beyond `bytes`.
  mutating func trim(to bytes: Int) {
    guard bytes > 0 else { return releaseAll() }
    let keep = (max(bytes, 0) + Self.step - 1) / Self.step * Self.step
    guard counted > keep + Self.step else { return }
    var excess = counted - keep
    while excess > 0, let last = holds.last {
      let amount = min(excess, last.bytes)
      last.release(amount)
      excess -= amount
      counted -= amount
      if last.bytes == 0 { holds.removeLast() }
    }
  }

  mutating func releaseAll() {
    for hold in holds { hold.release() }
    holds = []
    counted = 0
  }
}
