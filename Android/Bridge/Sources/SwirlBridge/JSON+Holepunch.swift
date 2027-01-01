import Foundation
import TorrentEngine

extension JSON {
  /// Whether peers behind closed routers can be met with another peer's help now, why not in the person's language,
  /// and what came of it. It comes with every `update`, as `statistics.holepunch`.
  static func holepunch(_ h: HolepunchStatus) -> Object {
    object(["isOn": h.isOn, "problem": h.problem, "connected": h.connected, "introduced": h.introduced])
  }
}
