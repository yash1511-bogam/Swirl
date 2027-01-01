import Foundation
import TorrentEngine

/// Pausing and resuming checks of local data (D2), and how far they got, for the Android app.
extension Engine {
  func checkCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "check.pause": await session.pauseChecking(try a.torrents())
    case "check.resume": await session.resumeChecking(try a.torrents())
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}

extension JSON {
  /// A check that's under way or paused, as a transfer's `check`.
  static func check(_ c: CheckStatus) -> Object {
    object([
      "kind": c.kind.rawValue, "progress": c.progress, "remaining": c.remaining, "rate": c.rate, "isPaused": c.isPaused, "isWaiting": c.isWaiting,
    ])
  }
}
