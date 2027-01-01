import Foundation

/// When the server starts a person's engine again that ended by itself (Supervisor.swift): after one second, then twice as
/// long each time, at most a minute, and from the start again once it ran for ten minutes. Without an engine, so that its
/// tests need no process.
public enum RestartPlan {
  /// The codes of an engine that won't get better by trying again: settings it refused (78, EX_CONFIG) and a start message
  /// it couldn't read (64, EX_USAGE).
  public static let finalCodes: Set<Int32> = [64, 78]
  /// How long an engine has to run before its next end counts as the first again.
  public static let longRun = Duration.seconds(600)
  public static let longestWait = Duration.seconds(60)

  /// How long to wait before the engine starts again, or nil when it isn't started again.
  /// - Parameters:
  ///   - code: How the engine ended: its exit code, or 128 and the signal's number.
  ///   - uptime: How long it ran since it last started, nil if it never did.
  ///   - restarts: How often it was started again since the server started.
  public static func wait(code: Int32, uptime: Duration?, restarts: Int) -> Duration? {
    guard !finalCodes.contains(code) else { return nil }
    let tries = (uptime ?? .zero) > longRun ? 0 : min(max(restarts, 0), 6)
    return min(.seconds(1 << tries), longestWait)
  }
}
