import Foundation
import TorrentEngine

/// The queue's methods: what Android measured about the device, which the engine decides with, the history of what moved,
/// the mobile data that was counted, and what the time plans do over a week.
extension Engine {
  /// `conditions.report` {connection?, wifiName?, isRoaming?, isCharging?, batteryLevel?, heat?, isInUse?, idleSince?, isSavingPower?}: what
  /// Kotlin measured. `history.get` {since?} → {entries:[HistoryEntry]}. `history.export` {format:"csv"|"json"} → {path}, a
  /// file in the cache folder. `history.delete`. `mobileData.reset`. `queue.timeline` {from, to} → {spans:[PlanSpan]}.
  func queueCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "conditions.report": await session.deviceChanged(try JSON.decode(DeviceState.self, a.values))
    case "history.get": return ["entries": JSON.encode(await store.history(since: a.optionalText("since")))]
    case "history.export":
      let format = a.optionalText("format").flatMap(HistoryFormat.init(rawValue:)) ?? .csv
      let data = try await store.exportHistory(as: format)
      // Kotlin shares it from there (res/xml/files.xml), and the cache can go whenever Android needs room.
      let folder = FileManager.default.temporaryDirectory.appending(path: "history", directoryHint: .isDirectory)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appending(path: "Swirl History.\(format.rawValue)", directoryHint: .notDirectory)
      try data.write(to: file, options: .atomic)
      return ["path": file.path]
    case "history.delete": try await session.deleteHistory()
    case "mobileData.reset": await session.resetMobileDataCount()
    case "queue.timeline":
      guard let from = a.number("from")?.doubleValue, let to = a.number("to")?.doubleValue, from.isFinite, to.isFinite else {
        throw BridgeError.missing("from")
      }
      return ["spans": JSON.encode(await session.planTimeline(from: Date(timeIntervalSince1970: from), to: Date(timeIntervalSince1970: to)))]
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}

extension JSON {
  /// Why something waits: {kind, message, …} with what the kind carries, such as `until` for a time plan.
  static func reason(_ reason: WaitReason) -> Object {
    var result = encode(reason) as? Object ?? [:]
    result["message"] = reason.message
    return result
  }
}
