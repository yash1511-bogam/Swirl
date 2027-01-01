import Foundation
import OSLog
import ServerCore

/// The server's log and its engines' go to standard error, which systemd puts into the journal with each line's level. The
/// engine's own rules (the OSLog stand-in's `LogMessage`) already left out every name, address and password, and an
/// engine's lines say whose they are by the person's place in the settings file.
enum Logging {
  /// Whether standard error is systemd's journal, which sets this.
  static var isJournal: Bool { Posix.environment["JOURNAL_STREAM"] != nil }

  static func use(level name: String, journal: Bool, user: Int?) {
    let minimum: LogLevel =
      switch name {
      case "trace": .trace
      case "debug": .debug
      case "info": .info
      case "warning": .warning
      case "error": .error
      default: .notice
      }
    LogOutput.use(minimum: minimum) { level, tag, text in
      let line = LogLine.format(priority: level.syslogPriority, level: "\(level)", tag: tag, text: text, user: user, forJournal: journal)
      Posix.writeAll(2, Data(line.utf8))
    }
  }

  /// For what the owner has to read before anything runs, such as what's wrong with the settings file.
  static func say(_ text: String) { Posix.writeAll(2, Data((text.hasSuffix("\n") ? text : text + "\n").utf8)) }
}
