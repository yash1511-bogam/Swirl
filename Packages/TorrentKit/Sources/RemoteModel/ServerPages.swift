import Foundation
import RemoteKit
import TorrentEngine

/// The server's own pages as a server sends them: the states `route`, `backups` and `watchedFolders`, and what its methods
/// for bans, the history, the diagnostics report, backups and moving in answer (Android/Bridge/Sources/SwirlBridge:
/// Engine+Route.swift, Engine+Backup.swift, Engine+WatchedFolders.swift, Engine+Blocklists.swift, Engine+Queue.swift,
/// Engine+Diagnostics.swift). Every list is checked for its length first, words lose their control characters, and one item
/// that can't be read is left out and counted rather than taking the others with it. Words are the server's, in its language.
extension RemoteStates {
  /// More than any server has of lines, networks and problems of its route.
  public static let maximumRouteItems = 64
  public static let maximumCopies = 500
  public static let maximumBans = 100_000
  /// Rows of the history: one a day for each category and tracker, for 400 days.
  public static let maximumHistoryRows = 200_000
  /// Transfers, folders and problems in a backup, another app's list or a report.
  public static let maximumListed = 100_000
  /// A diagnostics report, in bytes.
  public static let maximumReport = 1 << 20

  // MARK: Route

  /// The `route` state: what each group of traffic does now, the server's networks and its VPN, whether a proxy password is
  /// saved there, and the Test.
  public struct Route: Sendable, Hashable {
    /// A group of traffic, such as transfers or remote control, and what it does now.
    public struct Line: Sendable, Hashable, Identifiable {
      public var group: String
      public var name: String
      public var summary: String
      public var isWaiting: Bool
      public var isOff: Bool
      public var id: String { group }
    }

    /// One of the server's networks. Its name is what picks it there, so it's kept exactly as it came.
    public struct Network: Sendable, Hashable, Identifiable {
      public var name: String
      public var title: String
      public var isVPN: Bool
      public var id: String { name }
    }

    /// What the Test found.
    public struct Report: Sendable, Hashable {
      public var delay: Int?
      public var address: String?
      public var udp: String
      public var udpWorks: Bool
      public var problem: String?
    }

    public var lines: [Line] = []
    public var interfaces: [Network] = []
    public var candidates: [Network] = []
    public var vpn: Network?
    public var vpnProblem: String?
    /// Whether the proxy's password is saved there. The password itself never leaves the server, which takes out every member
    /// that's named like one: these come as `savedLogin` and `loginUnreadable`.
    public var hasSavedLogin = false
    public var loginUnreadable = false
    public var isTesting = false
    public var proxyProblems: [String] = []
    public var outsideVPN: [String] = []
    public var waiting: String?
    public var emergency: String?
    public var report: Report?
    public var unreadable = 0

    public init() {}
  }

  public static func route(_ value: JSONValue) throws -> Route {
    let m = try Members(value, at: "route")
    var r = Route()
    r.lines = try each(m, "lines", limit: maximumRouteItems, unreadable: &r.unreadable) { l in
      let group = try l.needText("group")
      guard !group.isEmpty, group.utf8.count <= 64 else { return nil }
      return Route.Line(
        group: group, name: clean(try l.text("name") ?? group), summary: clean(try l.text("summary") ?? ""), isWaiting: try l.flag("isWaiting") ?? false,
        isOff: try l.flag("isOff") ?? false)
    }
    r.interfaces = try each(m, "interfaces", limit: maximumRouteItems, unreadable: &r.unreadable, network)
    r.candidates = try each(m, "candidates", limit: maximumRouteItems, unreadable: &r.unreadable, network)
    r.vpn = try m.object("vpn").flatMap { try? network($0) }
    r.vpnProblem = try m.text("vpnProblem").map(clean)
    r.hasSavedLogin = try m.flag("savedLogin") ?? false
    r.loginUnreadable = try m.flag("loginUnreadable") ?? false
    r.isTesting = try m.flag("isTesting") ?? false
    r.proxyProblems = try words(m, "proxyProblems", limit: maximumRouteItems)
    r.outsideVPN = try words(m, "outsideVPN", limit: maximumRouteItems)
    r.waiting = try m.text("waiting").map(clean)
    r.emergency = try m.text("emergency").map(clean)
    if let p = try m.object("report") {
      r.report = Route.Report(
        delay: try p.int("delay").map { max($0, 0) }, address: try p.text("address").map(clean), udp: clean(try p.text("udp") ?? ""),
        udpWorks: try p.flag("udpWorks") ?? false, problem: try p.text("problem").map(clean))
    }
    return r
  }

  static func network(_ m: Members) throws -> Route.Network? {
    let name = try m.needText("name")
    // One the server's system wouldn't name like that can't be picked there.
    guard !name.isEmpty, name.utf8.count <= 64, name == clean(name), !name.contains("\n") else { return nil }
    return Route.Network(name: name, title: clean(try m.text("title") ?? name), isVPN: try m.flag("isVPN") ?? false)
  }

  // MARK: Backups

  /// The `backups` state: what's under way, the automatic copies, and whether they're encrypted.
  public struct Backups: Sendable, Hashable {
    public struct Work: Sendable, Hashable {
      /// `BackupStore.Work.Kind`'s name, and `BackupProgress.Stage`'s.
      public var kind: String
      public var stage: String?
      public var done: Int
      public var total: Int
      public var item: String?
    }

    /// An automatic copy, by the file name that `backup.open` finds it with there (`copy`).
    public struct Copy: Sendable, Hashable, Identifiable {
      public var name: String
      public var date: Date
      public var size: Int64
      public var id: String { name }
    }

    public var work: Work?
    /// The newest first, as the server sends them.
    public var copies: [Copy] = []
    public var automaticProblem: String?
    public var waitsForRestart = false
    /// The server takes out what's named like a password, so this comes as `automaticCopiesEncrypted`.
    public var automaticCopiesEncrypted = false
    /// Where the server keeps its automatic copies.
    public var folder = ""
    public var unreadable = 0

    public init() {}
  }

  public static func backups(_ value: JSONValue) throws -> Backups {
    let m = try Members(value, at: "backups")
    var b = Backups()
    if let w = try m.object("work") {
      b.work = Backups.Work(
        kind: clean(try w.needText("kind")), stage: try w.text("stage").map(clean), done: max(try w.int("done") ?? 0, 0), total: max(try w.int("total") ?? 0, 0),
        item: try w.text("item").map(clean))
    }
    b.copies = try each(m, "copies", limit: maximumCopies, unreadable: &b.unreadable) { c in
      let name = String(try c.needText("path").split(separator: "/").last ?? "")
      // Only a plain file name finds a copy there.
      guard !name.isEmpty, name.utf8.count <= 255, name == clean(name), !name.contains("\n"), name != "..", name != "." else { return nil }
      return Backups.Copy(name: name, date: try c.needDate("date"), size: max(try c.int64("size") ?? 0, 0))
    }
    b.automaticProblem = try m.text("automaticProblem").map(clean)
    b.waitsForRestart = try m.flag("waitsForRestart") ?? false
    b.automaticCopiesEncrypted = try m.flag("automaticCopiesEncrypted") ?? false
    b.folder = clean(try m.text("folder") ?? "")
    return b
  }

  // MARK: Watched folders

  /// What one of the server's watched folders did last, by the folder's id in its settings.
  public struct WatchedFolderStatus: Sendable, Hashable {
    public struct Aside: Sendable, Hashable {
      public var name: String
      public var reason: String
    }

    public var lastLook: Date?
    public var problem: String?
    public var waiting = 0
    public var added = 0
    public var recent: [String] = []
    public var setAside: [Aside] = []
    public var failures: [String] = []

    public init() {}
  }

  /// The `watchedFolders` state: {folders: {id: status}, addedFolder, notAddedFolder}.
  public struct WatchedFolders: Sendable, Hashable {
    public var folders: [String: WatchedFolderStatus] = [:]
    /// What the server calls the folders it makes inside a watched one.
    public var addedFolder = ""
    public var notAddedFolder = ""
    public var unreadable = 0

    public init() {}
  }

  public static func watchedFolders(_ value: JSONValue) throws -> WatchedFolders {
    let m = try Members(value, at: "watchedFolders")
    var w = WatchedFolders()
    if let all = try m.object("folders") {
      guard all.members.count <= WatchedFolderSettings.maximumFolders * 4 else { throw m.fail("folders") }
      for (id, entry) in all.members {
        guard !id.isEmpty, id.utf8.count <= 128, let s = try? Members(entry, at: "watchedFolders.folders"), let status = try? watchedStatus(s) else {
          w.unreadable += 1
          continue
        }
        w.folders[id] = status
      }
    }
    w.addedFolder = clean(try m.text("addedFolder") ?? "")
    w.notAddedFolder = clean(try m.text("notAddedFolder") ?? "")
    return w
  }

  static func watchedStatus(_ s: Members) throws -> WatchedFolderStatus {
    var status = WatchedFolderStatus()
    status.lastLook = try s.date("lastLook")
    status.problem = try s.text("problem").map(clean)
    status.waiting = max(try s.int("waiting") ?? 0, 0)
    status.added = max(try s.int("added") ?? 0, 0)
    status.recent = try words(s, "recent", limit: 1_000)
    var skipped = 0
    status.setAside = try each(s, "setAside", limit: 1_000, unreadable: &skipped) { a in
      WatchedFolderStatus.Aside(name: clean(try a.needText("name")), reason: clean(try a.text("reason") ?? ""))
    }
    status.failures = try words(s, "failures", limit: 1_000)
    return status
  }

  // MARK: Bans

  /// `ban.list`'s answer: {bans: [{address, reason, started, ends, strikes, context, isShared}]}. A ban for a reason this
  /// version doesn't know is left out and counted: "Lift All" still lifts it there.
  public static func bans(_ value: JSONValue) throws -> Decoded<AddressBan> {
    let m = try Members(value, at: "ban.list")
    var result = Decoded<AddressBan>()
    result.values = try each(m, "bans", limit: maximumBans, unreadable: &result.unreadable) { b in
      let address = try b.needText("address")
      // The address is what lifts it there, so it's kept exactly as it came.
      guard !address.isEmpty, address.utf8.count <= 64, address == clean(address), !address.contains("\n"),
        let reason = try AddressBan.Reason(rawValue: b.needText("reason"))
      else { return nil }
      return AddressBan(
        address: address, reason: reason, started: try b.date("started") ?? Date(timeIntervalSince1970: 0), ends: try b.date("ends"),
        strikes: max(try b.int("strikes") ?? 0, 0), context: try b.text("context").map(clean), isShared: try b.flag("isShared") ?? false)
    }
    return result
  }

  // MARK: History and diagnostics

  /// `history.get`'s answer: {entries: [HistoryEntry]}, in its Codable form, with amounts that can't be below nothing.
  public static func history(_ value: JSONValue) throws -> Decoded<HistoryEntry> {
    var decoded = try list(try Members(value, at: "history.get").member("entries"), as: HistoryEntry.self, limit: maximumHistoryRows, at: "history.get.entries")
    decoded.values = decoded.values.compactMap { entry in
      // A day is "2026-03-29": anything else can't be put on a day.
      guard entry.day.utf8.count == 10, entry.day.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-") }) else { return nil }
      var entry = entry
      entry.category = String(clean(entry.category).prefix(100))
      entry.tracker = String(clean(entry.tracker).prefix(255))
      entry.downloaded = max(entry.downloaded, 0)
      entry.uploaded = max(entry.uploaded, 0)
      entry.finished = max(entry.finished, 0)
      return entry
    }
    return decoded
  }

  /// `diagnostics.report`'s answer: {text}. The server takes out addresses and paths itself; this device does it again, so
  /// that an older server's report can't show them either.
  public static func diagnostics(_ value: JSONValue) throws -> String {
    let m = try Members(value, at: "diagnostics.report")
    let text = try m.needText("text")
    guard text.utf8.count <= maximumReport else { throw m.fail("text") }
    // Lines and tabs stay; other control characters go.
    let kept = text.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }
    return Redaction.withoutAddresses(String(String.UnicodeScalarView(kept)))
  }

  // MARK: Backups and moving in

  /// A folder of a backup or another app, and the one on the server that takes its place.
  public struct FolderPair: Sendable, Hashable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
      self.from = from
      self.to = to
    }
  }

  /// What a restore, an import or a repair did with transfers.
  public struct TransferReport: Sendable, Hashable {
    public var added = 0
    public var replaced = 0
    public var alreadyHere = 0
    public var checking = 0
    public var withoutFiles = 0
    public var problems: [String] = []

    public init() {}
  }

  /// `backup.create`'s answer.
  public struct BackupMade: Sendable, Hashable {
    public var name: String
    public var transfers: Int
    public var isEncrypted: Bool
    public var bytes: Int64
  }

  /// `backup.restore`'s answer.
  public struct RestoreSummary: Sendable, Hashable {
    public var transfers: TransferReport?
    public var connections: Int
    /// The server takes the settings and feeds only when it starts again.
    public var needsRestart: Bool
  }

  /// `backup.export`'s answer.
  public struct ExportMade: Sendable, Hashable {
    public var folder: String
    public var torrentFiles: Int
    public var linksOnly: Int
    public var problems: [String]
  }

  /// `backup.repair`'s answer.
  public struct RepairMade: Sendable, Hashable {
    public var wasDamaged: Bool
    public var fromLibrary: Int
    public var fromBackups: Int
    public var fromTorrentFiles: Int
    public var lost: Int
    public var details: TransferReport
  }

  /// `backup.open`'s answer: what a backup has, before anything changes, with the token that restores it.
  public struct BackupPreview: Sendable, Hashable {
    public struct Transfer: Sendable, Hashable, Identifiable {
      public var id: String
      public var name: String
      public var size: Int64
      public var progress: Double
      public var folder: String?
    }

    public var token: String
    public var created: Date?
    public var system: String
    public var appVersion: String
    public var isEncrypted: Bool
    public var transfers: [Transfer]
    /// The folders its transfers were in, which the server's folders take the place of.
    public var folders: [String]
    public var suggestions: [FolderPair]
    public var connections: Int
    public var hasSettings: Bool
    public var categoryCount: Int
    public var feedCount: Int
    public var ruleCount: Int
    public var hasFeedLogins: Bool
    public var unreadable: Int
  }

  /// `import.scan`'s answer: another app's list on the server, with the token that brings it in.
  public struct ImportScan: Sendable, Hashable {
    public struct Transfer: Sendable, Hashable, Identifiable {
      public var id: String
      public var name: String
      public var folder: String
      public var category: String?
      public var hasTorrent: Bool
    }

    public struct Category: Sendable, Hashable, Identifiable {
      public var name: String
      public var count: Int
      public var id: String { name }
    }

    public var token: String
    /// `TorrentClient`'s name.
    public var client: String
    public var folder: String
    public var transfers: [Transfer]
    public var problems: [String]
    public var categories: [Category]
    public var folders: [String]
    public var suggestions: [FolderPair]
    public var unreadable: Int
  }

  /// One transfer as `import.preview` says it would come in.
  public struct ImportItem: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var folder: String
    public var isAlreadyHere: Bool
    public var filesFound: Bool
    public var size: Int64
    public var progress: Double
    public var category: String?
    public var notes: [String]
  }

  public static func backupMade(_ value: JSONValue) throws -> BackupMade {
    let m = try Members(value, at: "backup.create")
    let name = String(try m.needText("path").split(separator: "/").last ?? "")
    return BackupMade(
      name: clean(name), transfers: max(try m.int("transfers") ?? 0, 0), isEncrypted: try m.flag("isEncrypted") ?? false, bytes: max(try m.int64("bytes") ?? 0, 0))
  }

  public static func restoreSummary(_ value: JSONValue) throws -> RestoreSummary {
    let m = try Members(value, at: "backup.restore")
    return RestoreSummary(
      transfers: try m.object("transfers").map(transferReport), connections: max(try m.int("connections") ?? 0, 0), needsRestart: try m.flag("needsRestart") ?? false)
  }

  /// `import.run`'s answer.
  public static func importReport(_ value: JSONValue) throws -> TransferReport { try transferReport(try Members(value, at: "import.run")) }

  public static func exportMade(_ value: JSONValue) throws -> ExportMade {
    let m = try Members(value, at: "backup.export")
    return ExportMade(
      folder: clean(try m.text("folder") ?? ""), torrentFiles: max(try m.int("torrentFiles") ?? 0, 0), linksOnly: max(try m.int("linksOnly") ?? 0, 0),
      problems: try words(m, "problems", limit: maximumListed))
  }

  public static func repairMade(_ value: JSONValue) throws -> RepairMade {
    let m = try Members(value, at: "backup.repair")
    return RepairMade(
      wasDamaged: try m.flag("wasDamaged") ?? false, fromLibrary: max(try m.int("fromLibrary") ?? 0, 0), fromBackups: max(try m.int("fromBackups") ?? 0, 0),
      fromTorrentFiles: max(try m.int("fromTorrentFiles") ?? 0, 0), lost: max(try m.int("lost") ?? 0, 0),
      details: try m.object("details").map(transferReport) ?? TransferReport())
  }

  /// `backup.health`'s answer.
  public static func isHealthy(_ value: JSONValue) throws -> Bool { try Members(value, at: "backup.health").needFlag("isHealthy") }

  public static func backupPreview(_ value: JSONValue) throws -> BackupPreview {
    let m = try Members(value, at: "backup.open")
    let token = try m.needText("token")
    guard UUID(uuidString: token) != nil else { throw m.fail("token") }
    let about = try m.object("about")
    var unreadable = 0
    let transfers = try each(m, "transfers", limit: maximumListed, unreadable: &unreadable) { t in
      BackupPreview.Transfer(
        id: try t.needText("id"), name: clean(try t.text("name") ?? ""), size: max(try t.int64("size") ?? 0, 0), progress: fraction(try t.double("progress")),
        folder: try t.text("savePath").map(clean))
    }
    return BackupPreview(
      token: token, created: try about?.date("created"), system: clean(try about?.text("system") ?? ""), appVersion: clean(try about?.text("appVersion") ?? ""),
      isEncrypted: try about?.flag("isEncrypted") ?? false, transfers: transfers, folders: try words(m, "folders", limit: maximumListed),
      suggestions: try folderPairs(m, "suggestions", unreadable: &unreadable), connections: try m.list("connections", limit: maximumAccounts)?.count ?? 0,
      hasSettings: try m.flag("hasSettings") ?? false, categoryCount: max(try m.int("categoryCount") ?? 0, 0), feedCount: max(try m.int("feedCount") ?? 0, 0),
      ruleCount: max(try m.int("ruleCount") ?? 0, 0), hasFeedLogins: try m.flag("hasFeedLogins") ?? false, unreadable: unreadable)
  }

  /// `import.detect`'s answer: the other app whose list is in the folder, or nil.
  public static func detectedClient(_ value: JSONValue) throws -> TorrentClient? {
    try Members(value, at: "import.detect").text("client").flatMap(TorrentClient.init(rawValue:))
  }

  public static func importScan(_ value: JSONValue) throws -> ImportScan {
    let m = try Members(value, at: "import.scan")
    let token = try m.needText("token")
    guard UUID(uuidString: token) != nil else { throw m.fail("token") }
    var unreadable = 0
    let transfers = try each(m, "transfers", limit: maximumListed, unreadable: &unreadable) { t in
      ImportScan.Transfer(
        id: try t.needText("id"), name: clean(try t.text("name") ?? ""), folder: clean(try t.text("folder") ?? ""), category: try t.text("category").map(clean),
        hasTorrent: try t.flag("hasTorrent") ?? false)
    }
    let categories = try each(m, "categories", limit: maximumListed, unreadable: &unreadable) { c in
      ImportScan.Category(name: clean(try c.needText("name")), count: max(try c.int("count") ?? 0, 0))
    }
    return ImportScan(
      token: token, client: clean(try m.needText("client")), folder: clean(try m.text("folder") ?? ""), transfers: transfers,
      problems: try words(m, "problems", limit: maximumListed), categories: categories, folders: try words(m, "folders", limit: maximumListed),
      suggestions: try folderPairs(m, "suggestions", unreadable: &unreadable), unreadable: unreadable)
  }

  /// `import.preview`'s answer: {items}.
  public static func importPreview(_ value: JSONValue) throws -> Decoded<ImportItem> {
    let m = try Members(value, at: "import.preview")
    var result = Decoded<ImportItem>()
    result.values = try each(m, "items", limit: maximumListed, unreadable: &result.unreadable) { i in
      ImportItem(
        id: try i.needText("id"), name: clean(try i.text("name") ?? ""), folder: clean(try i.text("folder") ?? ""), isAlreadyHere: try i.flag("isAlreadyHere") ?? false,
        filesFound: try i.flag("filesFound") ?? false, size: max(try i.int64("size") ?? 0, 0), progress: fraction(try i.double("progress")),
        category: try i.text("category").map(clean), notes: try words(i, "notes", limit: 100))
    }
    return result
  }

  static func transferReport(_ m: Members) throws -> TransferReport {
    var r = TransferReport()
    r.added = max(try m.int("added") ?? 0, 0)
    r.replaced = max(try m.int("replaced") ?? 0, 0)
    r.alreadyHere = max(try m.int("alreadyHere") ?? 0, 0)
    r.checking = max(try m.int("checking") ?? 0, 0)
    r.withoutFiles = max(try m.int("withoutFiles") ?? 0, 0)
    r.problems = try words(m, "problems", limit: maximumListed)
    return r
  }

  static func folderPairs(_ m: Members, _ key: String, unreadable: inout Int) throws -> [FolderPair] {
    try each(m, key, limit: maximumListed, unreadable: &unreadable) { p in
      let from = try p.needText("from"), to = try p.needText("to")
      guard from.utf8.count <= maximumText, to.utf8.count <= maximumText else { return nil }
      return FolderPair(from: from, to: to)
    }
  }

  // MARK: Parts

  /// Each item of a list that `read` can make something of, and how many it couldn't.
  static func each<T>(_ m: Members, _ key: String, limit: Int, unreadable: inout Int, _ read: (Members) throws -> T?) throws -> [T] {
    var values: [T] = []
    let path = m.path.isEmpty ? key : m.path + "." + key
    for item in try m.list(key, limit: limit) ?? [] {
      guard let members = try? Members(item, at: path), let value = try? read(members) else {
        unreadable += 1
        continue
      }
      values.append(value)
    }
    return values
  }

  /// A list of words, without what isn't one.
  static func words(_ m: Members, _ key: String, limit: Int) throws -> [String] {
    (try m.list(key, limit: limit) ?? []).compactMap { item in
      guard case .string(let text) = item else { return nil }
      return clean(text)
    }
  }

  /// A part of the whole, between nothing and all of it.
  static func fraction(_ value: Double?) -> Double {
    guard let value, value.isFinite else { return 0 }
    return min(max(value, 0), 1)
  }
}
