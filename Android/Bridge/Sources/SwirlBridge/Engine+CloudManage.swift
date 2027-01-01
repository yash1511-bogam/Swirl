import CloudStorage
import Foundation

/// Renaming, moving, copying, links, searching and the free space in the cloud browser, and folders kept in step with cloud
/// folders, as the Mac and the iPhone have them: the `cloud.` methods below, the `sync.` methods and the `sync` event.
extension Engine {
  static let cloudManageMethods: Set<String> = ["cloud.capabilities", "cloud.rename", "cloud.move", "cloud.copy", "cloud.space", "cloud.share", "cloud.search"]

  static func isCloudManageMethod(_ name: String) -> Bool { cloudManageMethods.contains(name) || name.hasPrefix("sync.") }

  /// `cloud.capabilities` {id}: what the connection's service can do, and how long its links can last.
  /// `cloud.rename` {id, path, name}, `cloud.move` {id, paths, folder}: answer the items where they are now.
  /// `cloud.copy` {id, paths, to: {account, path}}: at the service where it can, otherwise through this device, as uploads.
  /// `cloud.space` {id}. `cloud.share` {id, path, lifetime?}: answers {url}. `cloud.search` {id, path, text}: answers {items}.
  func cloudManageCall(_ method: String, _ a: Arguments) async throws -> Any? {
    if method.hasPrefix("sync.") { return try syncCall(method, a) }
    let id = try a.uuid()
    guard let drive = cloud.drive(id) else { throw CloudError.connectionRemoved }
    switch method {
    case "cloud.capabilities":
      return ["capabilities": drive.capabilities.names, "linkLifetimes": drive.linkLifetimes.map { ["id": $0.rawValue, "title": $0.title] }] as JSON.Object
    case "cloud.rename":
      let item = try await listed(at: try a.text("path"), on: drive), name = try a.text("name").trimmingCharacters(in: .whitespacesAndNewlines)
      return JSON.encode(try await Task.detached { try await drive.rename(item, to: name) }.value)
    case "cloud.move":
      let folder = try a.text("folder")
      var moved: [CloudItem] = []
      for path in paths(a) {
        let item = try await listed(at: path, on: drive)
        moved.append(try await Task.detached { try await drive.move(item, to: folder) }.value)
      }
      return ["items": JSON.encode(moved)]
    case "cloud.copy":
      guard let target = a.values["to"] as? JSON.Object, let account = (target["account"] as? String).flatMap(UUID.init(uuidString:)) else {
        throw BridgeError.missing("to")
      }
      var items: [CloudItem] = []
      for path in paths(a) { items.append(try await listed(at: path, on: drive)) }
      let place = CloudLocation(account: account, path: target["path"] as? String ?? "")
      let outcome = try await uploads.copy(items, from: id, to: place, cloud: cloud)
      return ["atService": outcome.atService, "queued": outcome.queued]
    case "cloud.space":
      let space = try await Task.detached { try await drive.space() }.value
      return JSON.object(["total": space.total, "used": space.used, "available": space.available, "free": space.free, "summary": space.summary])
    case "cloud.share":
      let item = try await listed(at: try a.text("path"), on: drive), lifetime = a.optionalText("lifetime").flatMap(CloudLinkLifetime.init(rawValue:))
      let url = try await Task.detached {
        if let lifetime { try await drive.shareLink(for: item, lasting: lifetime) } else { try await drive.shareLink(for: item) }
      }.value
      return ["url": url.absoluteString]
    case "cloud.search":
      let folder = a.optionalText("path") ?? "", text = try a.text("text")
      return ["items": JSON.encode(try await Task.detached { try await drive.search(text, in: folder) }.value)]
    default: throw BridgeError.unknownMethod(method)
    }
  }

  private func paths(_ a: Arguments) -> [String] {
    let paths = a.texts("paths")
    return paths.isEmpty ? [a.optionalText("path")].compactMap(\.self) : paths
  }

  /// What the service lists under this path now.
  private func listed(at path: String, on drive: any CloudDrive) async throws -> CloudItem {
    let parent = CloudPath.parent(path)
    guard let item = try await Task.detached(operation: { try await drive.list(parent) }).value.first(where: { $0.path == path }) else {
      throw CloudError.notFound(CloudPath.name(path))
    }
    return item
  }

  // MARK: Keeping folders in step

  /// `sync.add` {folder, id, path, direction, replacesChanged, mirrorsDeletions, includesHidden, schedule}: answers {sync}.
  /// `sync.update` {sync, replacesChanged?, mirrorsDeletions?, includesHidden?, schedule?}. `sync.remove` {sync}.
  /// `sync.preview` {sync}, `sync.run` {sync, confirmed}, `sync.cancel` {sync}: the answers come with the `sync` event.
  private func syncCall(_ method: String, _ a: Arguments) throws -> Any? {
    switch method {
    case "sync.add":
      let folder = URL(filePath: try a.text("folder"), directoryHint: .isDirectory)
      guard let direction = SyncPair.Direction(rawValue: try a.text("direction")) else { throw BridgeError.missing("direction") }
      let options = SyncOptions(
        replacesChanged: a.flag("replacesChanged"), mirrorsDeletions: a.flag("mirrorsDeletions"), includesHidden: a.flag("includesHidden"))
      let schedule = a.optionalText("schedule").flatMap(SyncPair.Schedule.init(rawValue:)) ?? .manual
      let id = sync.add(
        folder: folder, cloud: CloudLocation(account: try a.uuid(), path: a.optionalText("path") ?? ""), direction: direction, options: options,
        schedule: schedule)
      return ["sync": id.uuidString]
    case "sync.update":
      let id = try a.uuid("sync")
      guard let pair = sync.pairs.first(where: { $0.id == id }) else { throw BridgeError.missing("sync") }
      var options = pair.options
      if a.values["replacesChanged"] != nil { options.replacesChanged = a.flag("replacesChanged") }
      if a.values["mirrorsDeletions"] != nil { options.mirrorsDeletions = a.flag("mirrorsDeletions") }
      if a.values["includesHidden"] != nil { options.includesHidden = a.flag("includesHidden") }
      sync.update(id, options: options, schedule: a.optionalText("schedule").flatMap(SyncPair.Schedule.init(rawValue:)))
    case "sync.remove": sync.remove(try a.uuid("sync"))
    case "sync.preview": sync.preview(try a.uuid("sync"))
    case "sync.run": sync.run(try a.uuid("sync"), confirmed: a.flag("confirmed"))
    case "sync.cancel": sync.cancel(try a.uuid("sync"))
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// For the `sync` event. Long plans only send their first steps of each kind, with how many there are.
  var syncState: JSON.Object {
    JSON.object([
      "pairs": sync.pairs.map { pair in
        let progress = sync.progress[pair.id], plan = sync.plans[pair.id]
        return JSON.object([
          "id": pair.id.uuidString, "folder": pair.folder.path, "name": pair.name, "location": JSON.encode(pair.cloud), "direction": pair.direction.rawValue,
          "replacesChanged": pair.options.replacesChanged, "mirrorsDeletions": pair.options.mirrorsDeletions, "includesHidden": pair.options.includesHidden,
          "schedule": pair.schedule.rawValue, "lastRun": pair.lastRun?.timeIntervalSince1970, "lastResult": pair.lastResult, "lastFailed": pair.lastFailed,
          "isRunning": sync.isRunning(pair.id), "isPlanning": sync.planning.contains(pair.id), "problem": sync.problems[pair.id],
          "deletesToTrash": SyncWords.deletesToTrash(pair, cloud: cloud),
          "progress": progress.map { JSON.object(["done": $0.done, "total": $0.total, "bytes": $0.bytes, "totalBytes": $0.totalBytes, "current": $0.current]) },
          "plan": plan.map(Self.plan),
        ])
      },
      "hasTrash": CloudSync.hasTrash,
      // Their names in the person's language, for the choices.
      "directions": SyncPair.Direction.allCases.map { ["id": $0.rawValue, "title": $0.title] },
      "schedules": SyncPair.Schedule.allCases.map { ["id": $0.rawValue, "title": $0.title] },
    ])
  }

  private static func plan(_ plan: SyncPlan) -> JSON.Object {
    // The reason too, so that another device can say it in its own language.
    func steps(_ steps: [SyncStep]) -> [JSON.Object] {
      steps.prefix(300).map { JSON.object(["path": $0.path, "explanation": $0.explanation, "reason": $0.reason?.rawValue]) }
    }
    return JSON.object([
      "copies": steps(plan.copies), "copyCount": plan.copies.count, "replacements": steps(plan.replacements), "replacementCount": plan.replacements.count,
      "deletions": steps(plan.deletions), "deletionCount": plan.deletions.count, "left": steps(plan.left), "leftCount": plan.left.count,
      "unchanged": plan.unchanged, "bytes": plan.bytes, "hasWork": plan.hasWork, "total": SyncWords.total(plan),
    ])
  }
}
