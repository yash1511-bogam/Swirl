import Foundation
import Synchronization

/// How many parts go to one service at once, for all the files that go there together.
///
/// It starts with a few, and takes one more each time a round of parts made the service take more bytes per second than
/// the round before. When one more didn't help, it stays, and when it made things slower, it goes back by one. When the
/// service says it's busy, or doesn't answer in time, it halves, and waits a while before it grows again. Each service has
/// a most of its own, from what its documentation allows.
final class PartPace: Sendable {
  /// The pace of the part whose requests run in this task, which hears when the service is busy.
  @TaskLocal static var current: PartPace?

  /// How long it doesn't grow after it had to shrink, or after one more made things slower.
  static let calm: Double = 30
  /// Busy answers within this many seconds of shrinking are part of the same crowd and don't halve it again.
  static let grouping: Double = 2

  private struct State {
    var allowed: Int
    var running = 0
    var waiting: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    var next: UInt64 = 0
    /// The round of parts that are arriving now: since when, how many, and how many bytes they had.
    var since: Double
    var parts = 0
    var bytes: Int64 = 0
    /// Bytes per second of the round before, and whether it grew after that one.
    var rate: Double?
    var grew = false
    /// It doesn't grow before then.
    var calmUntil: Double = 0
    var shrunk = -Double.infinity
  }

  let most: Int
  private let clock: @Sendable () -> Double
  private let state: Mutex<State>

  /// - Parameters:
  ///   - start: How many go at once at first.
  ///   - most: How many may go at once at most.
  ///   - clock: Seconds that only go forward, which tests choose.
  init(start: Int = 2, most: Int, clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) {
    self.most = max(most, 1)
    self.clock = clock
    state = Mutex(State(allowed: min(max(start, 1), max(most, 1)), since: clock()))
  }

  /// How many may go at once now.
  var allowed: Int { state.withLock { $0.allowed } }
  /// How many are on their way.
  var running: Int { state.withLock { $0.running } }

  /// Waits until another part may go, and counts it.
  /// - Throws: `CancellationError` if the task is cancelled first.
  func take() async throws {
    try Task.checkCancellation()
    let id: UInt64? = state.withLock { state in
      guard state.running >= state.allowed || !state.waiting.isEmpty else {
        state.running += 1
        return nil
      }
      state.next += 1
      return state.next
    }
    guard let id else { return }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let answer: Result<Void, any Error>? = state.withLock { state in
          if Task.isCancelled { return .failure(CancellationError()) }
          // A part may have arrived since it looked.
          if state.running < state.allowed, state.waiting.isEmpty {
            state.running += 1
            return .success(())
          }
          state.waiting.append((id: id, continuation: continuation))
          return nil
        }
        if let answer { continuation.resume(with: answer) }
      }
    } onCancel: {
      let waiter = state.withLock { state -> CheckedContinuation<Void, any Error>? in
        guard let index = state.waiting.firstIndex(where: { $0.id == id }) else { return nil }
        return state.waiting.remove(at: index).continuation
      }
      waiter?.resume(throwing: CancellationError())
    }
  }

  /// A part arrived. Once as many have as may go at once, it's measured whether more would help.
  func arrived(_ bytes: Int64) {
    let now = clock()
    let ready = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
      state.running = max(state.running - 1, 0)
      state.parts += 1
      state.bytes += max(bytes, 0)
      if state.parts >= state.allowed, now > state.since {
        let rate = Double(state.bytes) / (now - state.since)
        if let before = state.rate {
          if rate > before * 1.1 {
            let grew = grow(&state, now)
            state.grew = grew
          } else if state.grew, rate < before * 0.9 {
            // One more made it slower, so it goes back, and stays there for a while.
            state.allowed = max(state.allowed - 1, 1)
            state.grew = false
            state.calmUntil = now + Self.calm
          } else {
            state.grew = false
          }
        } else {
          let grew = grow(&state, now)
          state.grew = grew
        }
        state.rate = rate
        state.since = now
        state.parts = 0
        state.bytes = 0
      }
      return wake(&state)
    }
    for continuation in ready { continuation.resume() }
  }

  /// A part didn't arrive. What went wrong told the service's mood already, if it was that.
  func failed() {
    let ready = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
      state.running = max(state.running - 1, 0)
      return wake(&state)
    }
    for continuation in ready { continuation.resume() }
  }

  /// The service said it's busy, or didn't answer in time: half as many go from now on.
  func busy() {
    let now = clock()
    state.withLock { state in
      guard now - state.shrunk > Self.grouping else { return }
      state.allowed = max(state.allowed / 2, 1)
      state.shrunk = now
      state.calmUntil = now + Self.calm
      state.rate = nil
      state.grew = false
      state.since = now
      state.parts = 0
      state.bytes = 0
    }
  }

  private func grow(_ state: inout State, _ now: Double) -> Bool {
    guard state.allowed < most, now >= state.calmUntil else { return false }
    state.allowed += 1
    return true
  }

  /// Takes the slots that are free now for those that wait, in their order.
  private func wake(_ state: inout State) -> [CheckedContinuation<Void, any Error>] {
    var ready: [CheckedContinuation<Void, any Error>] = []
    while state.running < state.allowed, !state.waiting.isEmpty {
      state.running += 1
      ready.append(state.waiting.removeFirst().continuation)
    }
    return ready
  }
}

extension CloudDrive {
  /// How many files may go to this service at once, side by side, besides the parts of each that go at once.
  public var filesAtOnce: Int {
    // An encrypted connection's files go to the service below it.
    let drive: any CloudDrive = (self as? CryptDrive)?.inner ?? self
    return switch drive {
    case is S3Drive, is AzureDrive: 3
    case is SFTPDrive: 2
    // FTP servers often allow only a few connections for each person, and the browser and the player use two.
    default: 1
    }
  }
}
