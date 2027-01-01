import CloudStorage
import Foundation
import TorrentEngine

/// Backups of the library, automatic copies, moving in from other apps and out of Swirl, and repairs, for the Android app.
/// Docs/MOBILE.md describes every method and the `backups` event. Files and folders are paths the engine can read and write: the
/// app copies what the person picks into its cache first, and hands a new backup on from there.
extension Engine {
  /// For the `backups` event: what's under way with how far it got, and the automatic copies.
  var backupState: JSON.Object {
    JSON.object([
      "work": backups.work.map(JSON.backupWork), "copies": backups.copies.map(JSON.backupCopy), "automaticProblem": backups.automaticProblem,
      "waitsForRestart": backups.waitsForRestart, "hasAutomaticPassword": backups.hasAutomaticPassword, "folder": backups.automaticFolder.path,
      // The same under a name that remote control passes on: it takes out every member that's named like a password.
      "automaticCopiesEncrypted": backups.hasAutomaticPassword,
    ])
  }

  func backupCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "backup.state":
      backups.refreshCopies()
      return backupState
    case "backup.create":
      return JSON.backupSummary(try await backups.backUp(to: URL(filePath: try a.text("path")), password: Self.password(a)))
    case "backup.open":
      let preview = try await backups.open(try backupFile(a), password: Self.password(a))
      // Only the newest is kept: it holds everything that restoring needs.
      BackupHolding.previews = [preview.id.uuidString: preview]
      return JSON.backupPreview(preview)
    case "backup.restore":
      let token = try a.text("token")
      guard let preview = BackupHolding.previews[token] else { throw BridgeError.missing("token") }
      // From afar, only inside the folders that device may name (Engine+BackupFromAfar.swift).
      var choices = try Self.restoreChoices(a)
      try confine(&choices, a)
      let summary = try await backups.restore(preview, choices: choices)
      BackupHolding.previews[token] = nil
      return JSON.restoreSummary(summary)
    case "backup.close": BackupHolding.previews[try a.text("token")] = nil
    case "backup.cancel": backups.cancel()
    case "backup.makeCopy": return JSON.backupCopy(try await backups.makeAutomaticCopy())
    case "backup.setPassword": try await backups.setAutomaticPassword(Self.password(a))
    case "backup.platform":
      // The app's own settings, which every backup takes along from now on, the automatic ones too.
      let data = JSON.data(a.values["settings"] as? JSON.Object ?? [:])
      backups.platformSettings = { data }
    case "backup.export":
      let ids = a.values["ids"] == nil ? nil : a.texts("ids").map(TorrentID.init(rawValue:))
      return JSON.exportReport(try await backups.export(ids, to: URL(filePath: try a.text("folder"), directoryHint: .isDirectory)))
    case "backup.health": return ["isHealthy": await backups.libraryIsHealthy()]
    case "backup.repair":
      return JSON.repairReport(try await backups.repair(torrentFolders: Self.folders(a, "torrentFolders"), dataFolders: Self.folders(a, "dataFolders")))

    case "import.detect":
      // A folder that someone picked can be large, so it's looked at away from the main thread.
      let folder = URL(filePath: try a.text("folder"), directoryHint: .isDirectory)
      let client = await Task.detached(priority: .userInitiated) { TorrentClient.detect(folder) }.value
      return JSON.object(["client": client?.rawValue])
    case "import.scan":
      guard let client = TorrentClient(rawValue: try a.text("client")) else { throw BridgeError.missing("client") }
      let scan = try await backups.scan(client, at: URL(filePath: try a.text("folder"), directoryHint: .isDirectory))
      let token = UUID().uuidString
      BackupHolding.scans = [token: scan]
      return JSON.importScan(scan, token: token, suggestions: backups.suggestedFolders(for: scan))
    case "import.preview":
      let scan = try Self.heldScan(a)
      var options = try Self.importOptions(a)
      try confine(&options, a, scan: scan)
      return ["items": await backups.preview(scan, options: options).map(JSON.importPreview)]
    case "import.makeCategories": return backups.makeCategories(a.texts("names"))
    case "import.run":
      let token = try a.text("token"), scan = try Self.heldScan(a)
      var options = try Self.importOptions(a)
      try confine(&options, a, scan: scan)
      let report = try await backups.importTransfers(scan, options: options)
      BackupHolding.scans[token] = nil
      return JSON.restoreReport(report)
    case "import.close": BackupHolding.scans[try a.text("token")] = nil
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// An empty one is none.
  private static func password(_ a: Arguments) -> String? { a.optionalText("password").flatMap { $0.isEmpty ? nil : $0 } }

  private static func folders(_ a: Arguments, _ key: String) -> [URL] { a.texts(key).map { URL(filePath: $0, directoryHint: .isDirectory) } }

  /// [{from, to}], where the other device's or app's folders are here.
  private static func mappings(_ a: Arguments) throws -> [FolderMapping] {
    a.values["folders"] == nil ? [] : try JSON.decode([FolderMapping].self, a.values["folders"])
  }

  private static func only(_ a: Arguments) -> Set<TorrentID>? {
    a.values["only"] == nil ? nil : Set(a.texts("only").map(TorrentID.init(rawValue:)))
  }

  private static func restoreChoices(_ a: Arguments) throws -> RestoreChoices {
    var choices = RestoreChoices()
    choices.transfers = a.flag("transfers", true)
    choices.settings = a.flag("settings", true)
    choices.feeds = a.flag("feeds", true)
    choices.connections = a.flag("connections", true)
    choices.folders = try mappings(a)
    choices.fallbackFolder = a.optionalText("fallbackFolder").flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
    choices.accounts = (a.values["accounts"] as? JSON.Object ?? [:]).compactMapValues { $0 as? String }
    choices.only = only(a)
    choices.replacesExisting = a.flag("replacesExisting")
    choices.check = a.optionalText("check").flatMap(ImportCheck.init(rawValue:)) ?? .quick
    return choices
  }

  private static func importOptions(_ a: Arguments) throws -> ImportOptions {
    var options = ImportOptions()
    options.folders = try mappings(a)
    options.fallbackFolder = a.optionalText("fallbackFolder").flatMap { $0.isEmpty ? nil : $0 }
    options.categories = (a.values["categories"] as? JSON.Object ?? [:]).compactMapValues { $0 as? String }
    options.categoriesBecomeLabels = a.flag("categoriesBecomeLabels", true)
    options.keepsStates = a.flag("keepsStates")
    options.check = a.optionalText("check").flatMap(ImportCheck.init(rawValue:)) ?? .quick
    options.only = only(a)
    return options
  }

  private static func heldScan(_ a: Arguments) throws -> ImportScan {
    guard let scan = BackupHolding.scans[try a.text("token")] else { throw BridgeError.missing("token") }
    return scan
  }
}

/// What was opened or read, until it's restored or brought in, by the token the app was given. Only the newest of each is kept,
/// because each one holds a whole list.
@MainActor
private enum BackupHolding {
  static var previews: [String: BackupPreview] = [:]
  static var scans: [String: ImportScan] = [:]
}

extension JSON {
  static func backupWork(_ work: BackupStore.Work) -> Object {
    object([
      "kind": work.kind.rawValue, "stage": work.progress?.stage.rawValue, "done": work.progress?.done, "total": work.progress?.total,
      "item": work.progress?.item,
    ])
  }

  static func backupCopy(_ copy: BackupStore.Copy) -> Object { ["path": copy.url.path, "date": copy.date.timeIntervalSince1970, "size": copy.size] }

  static func backupSummary(_ s: BackupSummary) -> Object {
    ["path": s.url.path, "transfers": s.transfers, "sections": s.sections, "isEncrypted": s.isEncrypted, "bytes": s.bytes]
  }

  static func folderMapping(_ m: FolderMapping) -> Object { ["from": m.from, "to": m.to] }

  /// What a backup has, before anything changes. Never anything that signs in.
  static func backupPreview(_ p: BackupPreview) -> Object {
    object([
      "token": p.id.uuidString,
      "about": object(["created": p.about.created.timeIntervalSince1970, "system": p.about.system, "appVersion": p.about.appVersion, "isEncrypted": p.about.isEncrypted]),
      "transfers": p.transfers.map { t in
        object([
          "id": t.id.rawValue, "name": t.name, "size": t.size, "progress": t.progress, "savePath": t.savePath, "destination": t.destination,
          "category": t.category, "labels": t.labels,
        ])
      },
      "folders": p.folders, "suggestions": p.suggestions.map(folderMapping),
      "accounts": p.accounts.map { object(["id": $0.id, "name": $0.name, "provider": $0.provider?.rawValue, "isHere": $0.isHere, "comesAlong": $0.comesAlong]) },
      "connections": p.connections.map { ["id": $0.id.uuidString, "name": $0.name, "provider": $0.provider.rawValue] as Object },
      "hasSettings": p.hasSettings, "categoryCount": p.categoryCount, "feedCount": p.feedCount, "ruleCount": p.ruleCount,
      "hasFeedLogins": p.hasFeedLogins, "hasProxyPassword": p.hasProxyPassword,
    ])
  }

  static func restoreReport(_ r: RestoreReport) -> Object {
    [
      "added": r.added, "replaced": r.replaced, "alreadyHere": r.alreadyHere, "checking": r.checking, "withoutFiles": r.withoutFiles,
      "problems": r.problems, "ids": r.ids.map(\.rawValue),
    ]
  }

  /// With the app's own settings from the backup, when it was made on Android, for the app to put back.
  static func restoreSummary(_ s: RestoreSummary) -> Object {
    let platform = s.platform.flatMap { try? JSONSerialization.jsonObject(with: $0) }
    return object(["transfers": s.transfers.map(restoreReport), "connections": s.connections, "needsRestart": s.needsRestart, "platform": platform])
  }

  static func exportReport(_ r: ExportReport) -> Object {
    ["folder": r.folder.path, "torrentFiles": r.torrentFiles, "linksOnly": r.linksOnly, "problems": r.problems]
  }

  static func repairReport(_ r: RepairReport) -> Object {
    object([
      "wasDamaged": r.wasDamaged, "setAside": r.setAside?.path, "fromLibrary": r.fromLibrary, "fromBackups": r.fromBackups,
      "fromTorrentFiles": r.fromTorrentFiles, "lost": r.lost, "details": restoreReport(r.details),
    ])
  }

  static func importScan(_ s: ImportScan, token: String, suggestions: [FolderMapping]) -> Object {
    [
      "token": token, "client": s.client.rawValue, "folder": s.folder.path,
      "transfers": s.transfers.map { t in
        object([
          "id": t.id.rawValue, "name": t.name, "folder": t.folder, "category": t.category, "labels": t.labels, "state": t.state.rawValue,
          "hasTorrent": t.metainfo != nil,
        ])
      },
      "problems": s.problems, "categories": s.categories.map { ["name": $0.name, "count": $0.count] as Object }, "folders": s.folders,
      "suggestions": suggestions.map(folderMapping),
    ]
  }

  static func importPreview(_ i: ImportPreviewItem) -> Object {
    object([
      "id": i.id.rawValue, "name": i.name, "folder": i.folder, "isAlreadyHere": i.isAlreadyHere, "filesFound": i.filesFound, "size": i.size,
      "progress": i.progress, "category": i.category, "labels": i.labels, "notes": i.notes,
    ])
  }
}
