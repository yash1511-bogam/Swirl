import Foundation
import TorrentEngine

extension JSON {
  /// Whether uTP can be used now and, while the settings want it and it can't, why, in the person's language. It comes with
  /// every `update`, as `statistics.utp`.
  static func utp(_ u: UTPStatus) -> Object {
    object([
      "isOn": u.isOn, "problem": u.problem, "isWaiting": u.isWaiting, "connections": u.connections, "holdsBackTCP": u.holdsBackTCP,
    ])
  }
}
