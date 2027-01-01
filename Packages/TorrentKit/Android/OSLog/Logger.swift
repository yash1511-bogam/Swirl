#if os(Android)
import Android
#else
import Glibc
import Synchronization
#endif

/// Writes to Android's log, but only in debug builds: unlike on Apple's systems, there's one log for everything, and what
/// somebody downloads has no place in it. Even there, values are left out as `LogMessage` says.
///
/// On Linux it writes to `LogOutput`: standard error unless the program that hosts the engine says otherwise. A server's
/// log is its owner's, so it's written in every build, with the same values left out.
public struct Logger: Sendable {
  private let tag: String

  public init(subsystem: String, category: String) { tag = "\(subsystem).\(category)" }

  public func trace(_ message: LogMessage) { write(.trace, message) }
  public func debug(_ message: LogMessage) { write(.debug, message) }
  public func info(_ message: LogMessage) { write(.info, message) }
  public func notice(_ message: LogMessage) { write(.notice, message) }
  public func log(_ message: LogMessage) { write(.notice, message) }
  public func warning(_ message: LogMessage) { write(.warning, message) }
  public func error(_ message: LogMessage) { write(.error, message) }
  public func critical(_ message: LogMessage) { write(.critical, message) }
  public func fault(_ message: LogMessage) { write(.fault, message) }

  private func write(_ level: LogLevel, _ message: LogMessage) {
    #if os(Android)
    #if DEBUG
    let priority: android_LogPriority =
      switch level {
      case .trace: ANDROID_LOG_VERBOSE
      case .debug: ANDROID_LOG_DEBUG
      case .info, .notice: ANDROID_LOG_INFO
      case .warning: ANDROID_LOG_WARN
      case .error, .critical: ANDROID_LOG_ERROR
      case .fault: ANDROID_LOG_FATAL
      }
    _ = __android_log_write(Int32(priority.rawValue), tag, message.text)
    #endif
    #else
    LogOutput.write(level, tag, message.text)
    #endif
  }
}

/// How much a message matters, in the order of Apple's levels.
public enum LogLevel: Int, Sendable, Comparable, CaseIterable {
  case trace, debug, info, notice, warning, error, critical, fault

  public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }

  /// The syslog priority, which systemd's journal reads from a `<N>` in front of a line.
  public var syslogPriority: Int {
    switch self {
    case .trace, .debug: 7
    case .info: 6
    case .notice: 5
    case .warning: 4
    case .error: 3
    case .critical: 2
    case .fault: 1
    }
  }
}

#if !os(Android)
/// Where `Logger` writes on Linux. Until the program that hosts the engine chooses, that's standard error, one line each, from
/// notices on, and in debug builds from the first trace.
public enum LogOutput {
  /// Takes one message: its level, who wrote it ("Swirl.Route") and its text, already without what may not be shown.
  public typealias Writer = @Sendable (_ level: LogLevel, _ tag: String, _ text: String) -> Void

  #if DEBUG
  private static let current = Mutex<(minimum: LogLevel, writer: Writer?)>((.trace, nil))
  #else
  private static let current = Mutex<(minimum: LogLevel, writer: Writer?)>((.notice, nil))
  #endif

  /// Messages below `minimum` are dropped. Without a writer, they go to standard error.
  public static func use(minimum: LogLevel, writer: Writer? = nil) { current.withLock { $0 = (minimum, writer) } }

  static func write(_ level: LogLevel, _ tag: String, _ text: String) {
    let (minimum, writer) = current.withLock { $0 }
    guard level >= minimum else { return }
    if let writer { return writer(level, tag, text) }
    // A message with a line break of its own would look like two, one of them made up.
    let line = "\(level) \(tag): \(text.replacing("\n", with: " ").replacing("\r", with: " "))\n"
    var bytes = Array(line.utf8)
    bytes.withUnsafeMutableBytes { buffer in
      var done = 0
      while done < buffer.count {
        let count = Glibc.write(2, buffer.baseAddress! + done, buffer.count - done)
        if count > 0 {
          done += count
        } else if count < 0, errno == EINTR {
          continue
        } else {
          return
        }
      }
    }
  }
}
#endif
