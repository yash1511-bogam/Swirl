import Foundation
import TorrentEngine

/// Blocklists and lasting bans on Android, the same as on the Mac and the iPhone. The lists are part of the settings
/// (`blocklists`, also through `settings.set`); what they hold comes with every `update` as `statistics.blocklist`, and the
/// bans when Kotlin asks for them, which it does whenever `bansRevision` changes.
extension Engine {
  static func isBlocklistMethod(_ name: String) -> Bool { name.hasPrefix("blocklist.") || name.hasPrefix("ban.") }

  func blocklistCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let session = store.session
    switch method {
    case "blocklist.add":
      guard store.addBlocklist(try a.text("url"), name: a.optionalText("name") ?? "") else { throw BridgeError.missing("url") }
    case "blocklist.import":
      // Kotlin copies what the person picked into the engine's cache first, and that copy goes either way.
      let file = URL(filePath: try a.text("path"))
      let isCopy = file.path.hasPrefix(FileManager.default.temporaryDirectory.path + "/")
      defer { if isCopy { try? FileManager.default.removeItem(at: file) } }
      guard settings.blocklists.lists.count < BlocklistSettings.largestLists else { throw BridgeError.missing("lists") }
      let id = UUID()
      // A list that can't be read throws, with its reason, and nothing changes.
      let list = try await session.importBlocklist(id, from: file)
      let name = a.optionalText("name").flatMap { $0.isEmpty ? nil : $0 } ?? file.deletingPathExtension().lastPathComponent
      settings.blocklists.lists.append(BlocklistSource(id: id, name: name))
      return JSON.object(["id": id.uuidString, "entries": list.entries])
    case "blocklist.remove": store.removeBlocklist(try a.uuid())
    case "blocklist.setEnabled": store.setBlocklist(try a.uuid(), isEnabled: a.flag("on", true))
    case "blocklist.update":
      let ids = a.texts("ids").compactMap(UUID.init(uuidString:))
      await session.updateBlocklists(ids.isEmpty ? nil : ids)
    case "ban.list": return ["bans": session.bans().map(JSON.ban)] as JSON.Object
    case "ban.add":
      let ends = a.flag("forADay") ? Date().addingTimeInterval(24 * 3600) : nil
      let name = a.optionalText("id").flatMap { id in store.torrents.first { $0.id.rawValue == id }?.name }
      guard await session.ban(try a.text("host"), until: ends, context: name) else { throw BridgeError.missing("host") }
    case "ban.lift": await session.liftBan(try a.text("host"))
    case "ban.liftAll": await session.liftAllBans()
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }
}

extension JSON {
  /// What the lists hold and do now, and how many bans hold, as `statistics.blocklist`. Dates in seconds since 1970.
  static func blocklist(_ s: BlocklistStatus) -> Object {
    object([
      "lists": s.lists.map { list in
        object([
          "id": list.id.uuidString, "entries": list.entries, "updated": list.updated?.timeIntervalSince1970, "skipped": list.skipped,
          "isUpdating": list.isUpdating, "problem": list.problem, "nextUpdate": list.nextUpdate.map { max($0.timeIntervalSince1970, 0) },
        ])
      },
      "ipv4Ranges": s.ipv4Ranges, "ipv6Ranges": s.ipv6Ranges, "isPreparing": s.isPreparing, "bans": s.bans, "bansRevision": s.bansRevision,
      "waitsForWiFi": s.waitsForWiFi,
    ])
  }

  /// One ban, with its reason in the person's language.
  static func ban(_ b: AddressBan) -> Object {
    object([
      "address": b.address, "reason": b.reason.rawValue, "reasonText": b.reasonText, "started": b.started.timeIntervalSince1970,
      "ends": b.ends?.timeIntervalSince1970, "strikes": b.strikes, "context": b.context, "isShared": b.isShared,
    ])
  }
}
