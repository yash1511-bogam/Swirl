import Foundation
import TorrentEngine

/// The connection check, the same on every device: what the Connection page shows comes with every update, as
/// `statistics.reachability`, and this asks the service of the build configuration to connect back.
extension TorrentStore {
  var reachability: Reachability { statistics.reachability }

  /// "Check from Outside". The engine does nothing while a check runs, shortly after one, or while nothing could reach Swirl.
  func checkReachability() {
    // This device's engine checks only this device; a shown server's check runs on the server, which is asked for it.
    guard remote == nil else {
      shownPages?.checkReachability()
      return
    }
    let session = self.session
    Task { await session.checkReachability() }
  }
}

extension Reachability.Verdict {
  /// The symbol beside a line, which the words beside it say too.
  var symbol: String {
    switch self {
    case .good: "checkmark.circle.fill"
    case .limited: "exclamationmark.circle.fill"
    case .notWorking: "xmark.circle.fill"
    }
  }
}
