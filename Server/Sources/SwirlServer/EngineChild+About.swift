import Foundation
import Glibc
import ServerCore

/// What a person's engine says about the server in a diagnostics report, which on Linux has no app bundle to read it from.
extension EngineChild {
  /// The server's version, from the start message.
  static var version = "development"

  /// The `app`, `system` and `device` of `diagnostics.report` (ServerAbout).
  static var about: [String: String] {
    var names = utsname()
    let release = uname(&names) == 0 ? withUnsafeBytes(of: &names.release) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : nil
    #if arch(arm64)
    let architecture = "arm64"
    #elseif arch(x86_64)
    let architecture = "x86_64"
    #else
    let architecture = "other"
    #endif
    let process = ProcessInfo.processInfo
    return ServerAbout.arguments(version: version, kernel: release, architecture: architecture, memory: process.physicalMemory, cores: process.activeProcessorCount)
  }
}
