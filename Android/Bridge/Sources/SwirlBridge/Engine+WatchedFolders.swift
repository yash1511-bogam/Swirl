import Foundation
import TorrentEngine

/// Watched folders on Android. Android's folders come from its picker and have no paths, so its app lists them and reads
/// their files (service/FolderWatch.kt), and hands them over one step at a time: `watch.plan` with what a folder has,
/// `watch.take` with a file's contents, `watch.done` once it did with the file what the answer said, and `watch.report` at
/// the end of a look. Everything is decided by the same `FolderWatching` as on Apple's devices; the `watchedFolders` event
/// says what each folder did, and `watch.notify` what the person should hear about.
extension Engine {
  static func isWatchMethod(_ name: String) -> Bool { name.hasPrefix("watch.") }

  func watchCall(_ method: String, _ a: Arguments) async throws -> Any? {
    let watched = self.watched
    let folder = try watchedFolder(a)
    switch method {
    case "watch.plan":
      // A stranger's listing: only so much of it, and only plain paths, which FolderWatch checks again.
      let entries = a.list("entries").prefix(FolderWatch.maximumEntries).compactMap { Self.watchedEntry($0) }
      let listing = WatchedListing(entries: entries, isComplete: a.flag("complete") && a.list("entries").count <= FolderWatch.maximumEntries)
      let plan = await watched.watching.plan(folder, listing: listing, now: Date().timeIntervalSince1970)
      WatchLooks.begin(folder.id, plan: plan)
      let own = await watched.watching.ownFolders(of: folder.id)
      return JSON.object([
        "read": plan.read.map { Self.json($0) }, "again": plan.again, "waiting": plan.waiting, "own": own.sorted(),
        "limits": ["torrent": WatchedFileKind.torrent.limit, "text": WatchedFileKind.text.limit],
      ])
    case "watch.take":
      guard let entry = Self.watchedEntry(a.values["entry"]) else { throw BridgeError.missing("entry") }
      let read: WatchRead
      switch a.optionalText("failure") {
      case "changed"?: read = .changed
      case "tooLarge"?: read = .tooLarge
      case "unreadable"?: read = .unreadable(a.optionalText("message") ?? "")
      default:
        guard let text = a.optionalText("base64"), let data = Data(base64Encoded: text) else { throw BridgeError.missing("base64") }
        read = .data(data)
      }
      let taken = await watched.watching.take(folder, entry: entry, read: read, now: { Date().timeIntervalSince1970 }, adding: watched.adding)
      WatchLooks.took(folder.id, added: taken.added, again: taken.again)
      return JSON.object(["action": taken.action.map { Self.json($0, for: entry) }, "added": taken.added, "again": taken.again])
    case "watch.done":
      guard let entry = Self.watchedEntry(a.values["entry"]), let action = Self.watchAction(a.values["action"]) else { throw BridgeError.missing("action") }
      let succeeded = a.flag("ok")
      await watched.watching.finished(folder, entry: entry, action: action, succeeded: succeeded)
      WatchLooks.did(folder.id, entry: entry, action: action, problem: succeeded ? nil : a.optionalText("message") ?? "")
    case "watch.report":
      var report = WatchLooks.end(folder.id)
      report.problem = a.optionalText("problem")
      watched.note(report, for: folder)
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// What each folder did, for its row: {"folders":{id:{lastLook,problem,waiting,added,recent,setAside:[{name,reason}],failures}}}.
  var watchedState: JSON.Object {
    var folders: JSON.Object = [:]
    for (id, status) in watched.statuses {
      folders[id] = JSON.object([
        "lastLook": status.lastLook?.timeIntervalSince1970, "problem": status.problem, "waiting": status.waiting, "added": status.added,
        "recent": status.recent, "setAside": status.setAside.map { ["name": $0.name, "reason": $0.reason] as JSON.Object }, "failures": status.failures,
      ])
    }
    return ["folders": folders, "addedFolder": FolderWatch.addedFolderName, "notAddedFolder": FolderWatch.notAddedFolderName]
  }

  private func watchedFolder(_ a: Arguments) throws -> WatchedFolder {
    guard let folder = settings.watchedFolders.folder(try a.text("folder")) else { throw BridgeError.missing("folder") }
    return folder
  }

  /// {"path":…,"size":…,"modified":…}, with the time in seconds since 1970.
  static func watchedEntry(_ value: Any?) -> WatchedEntry? {
    guard let object = value as? JSON.Object, let path = object["path"] as? String, !path.isEmpty, path.utf8.count <= 4_096 else { return nil }
    return WatchedEntry(path: path, size: max((object["size"] as? NSNumber)?.int64Value ?? 0, 0), modified: (object["modified"] as? NSNumber)?.doubleValue ?? 0)
  }

  static func json(_ entry: WatchedEntry) -> JSON.Object { ["path": entry.path, "size": entry.size, "modified": entry.modified] }

  /// {"kind":"leave"}, {"kind":"delete"}, {"kind":"move","folder":name} into a folder inside the watched one or
  /// {"kind":"move","tree":…,"name":…} into another, and {"kind":"aside","folder":name,"reason":…,"note":…}, where the note is
  /// the text that goes beside the file, named like it with ".txt" added.
  static func json(_ action: WatchAction, for entry: WatchedEntry) -> JSON.Object {
    switch action {
    case .leave: return ["kind": "leave"]
    case .delete: return ["kind": "delete"]
    case .moveInside(let name): return ["kind": "move", "folder": name]
    case .move(let place): return JSON.object(["kind": "move", "tree": place.tree, "name": place.name])
    case .setAside(let name, let reason): return ["kind": "aside", "folder": name, "reason": reason, "note": FolderWatch.note(for: entry.name, reason: reason)]
    }
  }

  static func watchAction(_ value: Any?) -> WatchAction? {
    guard let object = value as? JSON.Object else { return nil }
    switch object["kind"] as? String {
    case "leave": return .leave
    case "delete": return .delete
    case "move":
      if let name = object["folder"] as? String { return .moveInside(name) }
      return .move(WatchedPlace(name: object["name"] as? String ?? "", tree: object["tree"] as? String))
    case "aside": return .setAside(folder: object["folder"] as? String ?? "", reason: object["reason"] as? String ?? "")
    default: return nil
    }
  }
}

/// What Android's look into a folder did so far, until `watch.report` ends it.
@MainActor
private enum WatchLooks {
  private static var reports: [String: WatchReport] = [:]

  static func begin(_ id: String, plan: WatchPlan) {
    var report = reports[id] ?? WatchReport()
    report.waiting = plan.waiting
    report.again = plan.again
    reports[id] = report
  }

  static func took(_ id: String, added: String?, again: Double?) {
    var report = reports[id] ?? WatchReport()
    if let added, report.added.count < 1_000 { report.added.append(added) }
    if let again {
      report.waiting += 1
      report.again = min(report.again ?? again, again)
    }
    reports[id] = report
  }

  static func did(_ id: String, entry: WatchedEntry, action: WatchAction, problem: String?) {
    var report = reports[id] ?? WatchReport()
    if let problem {
      // A file that couldn't be set aside stays where it is, and still wasn't added for its reason.
      var why = problem
      if case .setAside(_, let reason) = action { why = problem.isEmpty ? reason : reason + " " + problem }
      if report.failures.count < 100 { report.failures.append(String(localized: "“\(entry.name)”: \(why)")) }
    } else if case .setAside(_, let reason) = action, report.setAside.count < 100 {
      report.setAside.append(WatchReport.Aside(name: entry.name, reason: reason))
    }
    reports[id] = report
  }

  static func end(_ id: String) -> WatchReport { reports.removeValue(forKey: id) ?? WatchReport() }
}
