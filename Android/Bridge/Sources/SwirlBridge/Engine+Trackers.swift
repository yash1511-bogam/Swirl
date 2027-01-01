import Foundation
import TorrentEngine

extension Engine {
  /// Trackers, every method with the prefix "trackers.":
  /// - `trackers.replace` {old,new,ids?} → {changed}: gives one tracker another address in every transfer that has it, or in
  ///   these, matched without logins. A login stays unless the new address has one.
  /// - `trackers.extraList` → ExtraTrackerList: the extra trackers' list from its address, and how fetching it went.
  /// - `trackers.updateExtraList` {address?} → ExtraTrackerList: fetches it again now, from this address or the settings' one.
  /// The settings themselves are `trackers` in `settings.get` and `settings.set`.
  func trackersCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "trackers.replace":
      let old = try a.text("old"), new = try a.text("new")
      let ids = a.values["ids"] == nil ? nil : a.texts("ids").map(TorrentID.init(rawValue:))
      return ["changed": await session.replaceTracker(old, with: new, in: ids)]
    case "trackers.extraList": return JSON.extraTrackers(await session.extraTrackerList())
    case "trackers.updateExtraList": return JSON.extraTrackers(await session.updateExtraTrackers(from: a.optionalText("address")))
    default: throw BridgeError.unknownMethod(method)
    }
  }
}

extension JSON {
  /// {address,trackers:[String],updated?,tried?,problem?}, with the dates in seconds since 1970 and `problem` in the
  /// person's language.
  static func extraTrackers(_ list: ExtraTrackerList) -> Object {
    object([
      "address": list.address, "trackers": list.trackers, "updated": list.updated?.timeIntervalSince1970, "tried": list.tried?.timeIntervalSince1970,
      "problem": list.problem,
    ])
  }
}
