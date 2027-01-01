import Foundation
import TorrentEngine

extension JSON {
  /// How far the files got on their way to the cloud, next to the download, as a transfer's `sending`.
  static func sending(_ s: SendingProgress) -> Object {
    object([
      "sentSize": s.sentSize, "totalSize": s.totalSize, "rate": s.rate, "eta": s.eta, "places": s.places, "keepsCopy": s.keepsCopy,
      "waiting": s.waiting, "capacity": s.capacity, "bufferSize": s.bufferSize, "pace": s.pace, "problem": s.problem?.rawValue,
      "retryAt": s.retryAt?.timeIntervalSince1970,
    ])
  }
}
