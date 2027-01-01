import Foundation

extension Error {
  /// What kind of error this is, for the system's log: its domain and code, such as "NSURLErrorDomain -1009" or
  /// "TorrentEngine.DiskError 2". Unlike its description, that never names a file, a server, a link or a password, so it may
  /// be public in the log, and the description stays private.
  public var kindForLog: String {
    #if os(Android) || os(Linux)
    // Foundation there doesn't turn every error into an NSError. These are what that would read.
    return "\(_domain) \(_code)"
    #else
    let error = self as NSError
    return "\(error.domain) \(error.code)"
    #endif
  }
}
