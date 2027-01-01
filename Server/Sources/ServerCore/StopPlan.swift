/// How the server stops within its time (`stop-within`, 8 seconds unless the file says otherwise), as systemd and container
/// runtimes expect: every engine is asked to stop at once and saves everything; one that's still running near the end is told
/// again with SIGTERM, and one that's still there at the very end is ended, so that stopping never takes longer than allowed.
public struct StopPlan: Sendable, Equatable {
  public enum Step: Sendable, Equatable {
    /// Send the message to stop.
    case ask([Int])
    case terminate([Int])
    case kill([Int])
  }

  public let started: Double
  public let within: Double
  public private(set) var running: Set<Int>
  private var hasAsked = false
  private var hasTerminated = false
  private var hasKilled = false

  /// - Parameters:
  ///   - engines: Those that run, by their number.
  ///   - started: When the signal came, in seconds of any clock that only goes forward.
  ///   - within: How long stopping may take.
  public init(engines: Set<Int>, started: Double, within: Double) {
    self.running = engines
    self.started = started
    self.within = max(within, 1)
  }

  /// When SIGTERM follows the message: after three quarters of the time, and at least a second before the end.
  public var terminateAt: Double { started + min(within * 0.75, within - 1) }
  /// When what's left is ended: half a second before the end, so the server itself is gone in time.
  public var killAt: Double { started + within - 0.5 }
  public var isDone: Bool { running.isEmpty }

  public mutating func stopped(_ engine: Int) { running.remove(engine) }

  /// What to do now, at `now`. Each step comes once.
  public mutating func steps(at now: Double) -> [Step] {
    var steps: [Step] = []
    if !hasAsked {
      hasAsked = true
      if !running.isEmpty { steps.append(.ask(running.sorted())) }
    }
    if !hasTerminated, now >= terminateAt {
      hasTerminated = true
      if !running.isEmpty { steps.append(.terminate(running.sorted())) }
    }
    if !hasKilled, now >= killAt {
      hasKilled = true
      if !running.isEmpty { steps.append(.kill(running.sorted())) }
    }
    return steps
  }

  /// A second signal while stopping: whoever presses Ctrl-C twice doesn't want to wait.
  public mutating func hurry() -> [Step] {
    hasTerminated = true
    hasKilled = true
    return running.isEmpty ? [] : [.kill(running.sorted())]
  }

  /// When to look again: the next moment something is due, or nil when nothing is.
  public func nextCheck(after now: Double) -> Double? {
    guard !running.isEmpty else { return nil }
    if !hasTerminated { return max(terminateAt, now) }
    if !hasKilled { return max(killAt, now) }
    return nil
  }
}
