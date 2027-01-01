import Foundation
import TorrentEngine

extension Engine {
  /// `app.memoryPressure` {level:"normal"|"warning"|"critical"}: Android wants memory back, from `onTrimMemory`.
  /// `app.cameToFront`: the app is on screen again, so what Android has left is read at once.
  /// `app.memoryUsage` → who's using how much, for the debug page.
  func memoryCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "app.memoryPressure":
      let name = try a.text("level")
      guard let level = MemoryBudget.Pressure(name: name) else { throw BridgeError.missing("level") }
      await session.memoryPressure(level)
      return nil
    case "app.cameToFront":
      await session.appCameToFront()
      return nil
    case "app.memoryUsage": return JSON.memory(await session.memoryUsage())
    default: throw BridgeError.unknownMethod(method)
    }
  }
}

extension JSON {
  static func memory(_ report: MemoryReport) -> Object {
    func uses(_ all: [MemoryUse: Int]) -> Object { Dictionary(uniqueKeysWithValues: all.map { ($0.key.rawValue, $0.value as Any) }) }
    return [
      "deviceClass": report.deviceClass.rawValue, "limit": report.limit, "ceiling": report.ceiling, "reserved": report.reserved, "peak": report.peak,
      "promised": report.promised, "waiting": report.waiting, "pressure": report.pressure.name, "byUse": uses(report.byUse),
      "holders": report.holders.map { holder -> Object in
        [
          "id": holder.id, "name": holder.name, "isTransfer": holder.isTransfer, "reserved": holder.reserved, "guaranteed": holder.guaranteed,
          "byUse": uses(holder.byUse),
        ]
      },
    ]
  }
}
