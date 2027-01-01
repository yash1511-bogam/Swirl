import CloudStorage
import Foundation

/// Uploads that were begun at the services and never finished, by connection, as the Mac and the iPhone show them: the
/// `unfinished` event and the `unfinished.` methods. What's needed to remove one never leaves the engine.
extension Engine {
  /// For the `unfinished` event: the connections whose services keep unfinished uploads, and what's known of each.
  var unfinishedState: JSON.Object {
    let list = cloud.unfinished
    var accounts: JSON.Object = [:]
    for account in cloud.accounts where list.canTidy(account.id) {
      let id = account.id, look = list.looks[id]
      accounts[id.uuidString] = JSON.object([
        "uploads": list.uploads(in: id).map { upload in
          JSON.object([
            "id": upload.id, "kind": upload.kind.rawValue, "path": upload.shownPath, "name": upload.name, "started": upload.started?.timeIntervalSince1970,
            "stored": upload.stored, "isAtLeast": upload.isAtLeast, "expires": upload.expires?.timeIntervalSince1970, "isSwirls": upload.isSwirls,
            "isRemoving": list.removing.contains(upload.id),
          ])
        },
        "isLooking": list.looking.contains(id), "isAsked": look?.isAsked ?? false, "isComplete": look?.isComplete ?? false, "problem": list.problems[id],
      ])
    }
    return JSON.object(["accounts": accounts, "reviewing": list.reviewing?.uuidString])
  }

  /// `unfinished.remember` {id}: what Swirl's own notes know of a connection, without asking its service.
  /// `unfinished.look` {id}: asks the service. `unfinished.review` {id}: opens the list and asks the service.
  /// `unfinished.close`: closes the list. `unfinished.remove` {id, upload}: removes one, by its `id` in the event.
  /// `unfinished.removeSwirls` {id}: removes all of those Swirl began. The answers come with the event.
  func unfinishedCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let list = cloud.unfinished
    switch method {
    case "unfinished.remember": list.remember(try a.uuid())
    case "unfinished.look": list.look(in: try a.uuid())
    case "unfinished.review": list.review(try a.uuid())
    case "unfinished.close": list.reviewing = nil
    case "unfinished.remove":
      let account = try a.uuid(), id = try a.text("upload")
      guard let upload = list.uploads(in: account).first(where: { $0.id == id }) else { throw BridgeError.missing("upload") }
      list.remove(upload, in: account)
    case "unfinished.removeSwirls": list.removeSwirls(in: try a.uuid())
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}
