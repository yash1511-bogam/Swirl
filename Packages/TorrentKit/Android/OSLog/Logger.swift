import Android

/// Writes to Android's log, but only in debug builds: unlike on Apple's systems, there's one log for everything, and what
/// somebody downloads has no place in it. Text is left out unless it's marked as public.
public struct Logger: Sendable {
  private let tag: String

  public init(subsystem: String, category: String) { tag = "\(subsystem).\(category)" }

  public func debug(_ message: LogMessage) { write(ANDROID_LOG_DEBUG, message) }
  public func info(_ message: LogMessage) { write(ANDROID_LOG_INFO, message) }
  public func notice(_ message: LogMessage) { write(ANDROID_LOG_INFO, message) }
  public func error(_ message: LogMessage) { write(ANDROID_LOG_ERROR, message) }

  private func write(_ priority: android_LogPriority, _ message: LogMessage) {
    #if DEBUG
    _ = __android_log_write(Int32(priority.rawValue), tag, message.text)
    #endif
  }
}

public struct LogMessage: ExpressibleByStringInterpolation {
  public enum Privacy { case auto, `public`, `private` }

  public struct StringInterpolation: StringInterpolationProtocol {
    var text = ""
    public init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity) }
    public mutating func appendLiteral(_ literal: String) { text += literal }
    public mutating func appendInterpolation(_ value: some BinaryInteger, privacy: Privacy = .auto) {
      text += privacy == .private ? "<private>" : "\(value)"
    }
    public mutating func appendInterpolation(_ value: String, privacy: Privacy = .auto) {
      text += privacy == .public ? value : "<private>"
    }
  }

  let text: String
  public init(stringLiteral value: String) { text = value }
  public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }
}
