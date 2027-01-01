import Foundation
import RemoteKit
import TorrentCore
import TorrentEngine

/// More of the bridge's states and answers as a server sends them (Docs/MOBILE.md): its categories, the uploads its cloud
/// connections keep unfinished at their services and the folders it keeps in step, and its paired devices. As in
/// ServerStates.swift, every list is checked for its length first, and an item that can't be read is left out and counted
/// rather than taking the others with it. Nothing here names a file on this device: paths are the server's, to show.
extension RemoteStates {
  /// Far more than anyone makes. A longer list isn't read at all.
  public static let maximumCategories = 1_000
  /// The engine keeps the last ten.
  public static let maximumBatches = 100
  /// One for each transfer of a batch, at most.
  public static let maximumFailures = 100_000
  /// For each connection; a look lists a thousand at most.
  public static let maximumUnfinished = 5_000
  public static let maximumSyncPairs = 1_000
  /// Of each kind of step; the bridge sends the first 300.
  public static let maximumPlanSteps = 1_000
  public static let maximumDevices = 1_000
  /// One for each transfer.
  public static let maximumPreview = 100_000
  /// What an id, a kind or a name of a choice may be.
  static let maximumName = 128

  // MARK: Categories

  /// The `categories` state: {settings, counts: {category: transfers}, batches, waiting}. `waiting` is what the server's own app
  /// still has to do, such as a Shortcut, and isn't shown elsewhere.
  public struct Categories: Sendable, Hashable {
    public var settings = CategorySettings()
    /// How many of the server's transfers each category has, by its id.
    public var counts: [String: Int] = [:]
    /// Changes of many transfers at once, the newest last.
    public var batches: [BatchStatus] = []
    public var unreadable = 0

    public init() {}
  }

  public static func categories(_ value: JSONValue) throws -> Categories {
    let m = try Members(value, at: "categories")
    var result = Categories()
    if let settings = m.member("settings") { result.settings = try categorySettings(settings) }
    if let counts = try m.object("counts") {
      guard counts.members.count <= maximumCategories else { throw m.fail("counts") }
      for (id, number) in counts.members {
        guard id.utf8.count <= maximumName, case .integer(let count) = number, count >= 0, let small = Int(exactly: count) else {
          result.unreadable += 1
          continue
        }
        result.counts[id] = small
      }
    }
    var seen = Set<String>()
    for item in try m.list("batches", limit: maximumBatches) ?? [] {
      guard let status = try? batch(item), seen.insert(status.id).inserted else {
        result.unreadable += 1
        continue
      }
      result.batches.append(status)
    }
    return result
  }

  /// `CategorySettings` as the bridge writes it, in the `categories` state and in the `settings` state: at most a thousand
  /// categories and as many rules, and tidied as the engine tidies them. Categories and rules that can't be read are left out
  /// by `CategorySettings` itself.
  public static func categorySettings(_ value: JSONValue, at path: String = "categories.settings") throws -> CategorySettings {
    let m = try Members(value, at: path)
    _ = try m.list("categories", limit: maximumCategories)
    _ = try m.list("rules", limit: maximumCategories)
    return try RemoteDecoding.coded(CategorySettings.self, value, at: path).tidied
  }

  static func batch(_ value: JSONValue) throws -> BatchStatus {
    let m = try Members(value, at: "categories.batches")
    let id = try m.needText("id")
    guard !id.isEmpty, id.utf8.count <= maximumName else { throw m.fail("id") }
    var failures: [String: String] = [:]
    if let all = try m.object("failures") {
      guard all.members.count <= maximumFailures else { throw m.fail("failures") }
      for (key, message) in all.members {
        guard key.utf8.count <= maximumName, case .string(let text) = message else { continue }
        failures[key] = clean(text)
      }
    }
    let total = max(try m.int("total") ?? 0, 0)
    let undoes = try m.text("undoes").flatMap { $0.isEmpty || $0.utf8.count > maximumName ? nil : $0 }
    return BatchStatus(
      id: id, total: total, done: min(max(try m.int("done") ?? 0, 0), total), failures: failures, isFinished: try m.flag("isFinished") ?? false,
      wasCancelled: try m.flag("wasCancelled") ?? false, canUndo: try m.flag("canUndo") ?? false, undoes: undoes,
      movesFiles: try m.flag("movesFiles") ?? false)
  }

  /// The answer of `category.preview`: what the rules would do with every transfer.
  public static func categoryPreview(_ value: JSONValue) throws -> Decoded<CategoryPreview> {
    guard case .array(let items) = value, items.count <= maximumPreview else { throw RemoteDecodingError(path: "category.preview") }
    var decoded = Decoded<CategoryPreview>()
    for item in items {
      guard let m = try? Members(item, at: "category.preview"), let id = try? m.needText("id"), RemoteDecoding.isTransferID(id),
        let name = try? m.needText("name")
      else {
        decoded.unreadable += 1
        continue
      }
      decoded.values.append(
        CategoryPreview(
          id: TorrentID(rawValue: id), name: clean(name), current: choice(try? m.text("current")), proposed: choice(try? m.text("proposed")),
          rule: choice(try? m.text("rule")), isByTriedRule: ((try? m.flag("isByTriedRule")) ?? nil) ?? false,
          isUndecided: ((try? m.flag("isUndecided")) ?? nil) ?? false))
    }
    return decoded
  }

  /// The answer of `category.previewName`: {transfer: "Folder/Name"}.
  public static func namePreview(_ value: JSONValue) throws -> [TorrentID: String] {
    guard case .object(let members) = value, members.count <= maximumPreview else { throw RemoteDecodingError(path: "category.previewName") }
    var names: [TorrentID: String] = [:]
    for (id, name) in members {
      guard RemoteDecoding.isTransferID(id), case .string(let text) = name else { continue }
      names[TorrentID(rawValue: id)] = clean(text)
    }
    return names
  }

  /// An id of a category or rule, which a newer server could make longer than any this version knows.
  private static func choice(_ text: String??) -> String? {
    guard let text = text ?? nil, !text.isEmpty, text.utf8.count <= maximumName else { return nil }
    return text
  }

  // MARK: Unfinished uploads

  /// The `unfinished` state: {accounts: {connection: {uploads, isLooking, isAsked, isComplete, problem}}, reviewing}. Only the
  /// connections whose services keep unfinished uploads are in it. What a service needs to remove one never leaves the server.
  public struct Unfinished: Sendable, Hashable {
    public struct Upload: Sendable, Hashable, Identifiable {
      /// The server's name for it, which removing it there takes.
      public var id: String
      /// `UnfinishedUpload.Kind`'s name.
      public var kind: String
      /// Where it was going, as the person knows it.
      public var path: String
      public var started: Date?
      public var stored: Int64?
      public var isAtLeast: Bool
      public var expires: Date?
      public var isSwirls: Bool
      public var isRemoving: Bool
    }

    public struct Account: Sendable, Hashable {
      public var uploads: [Upload] = []
      public var isLooking = false
      /// Whether its service was asked, rather than only Swirl's notes.
      public var isAsked = false
      public var isComplete = false
      public var problem: String?

      public init() {}
    }

    public var accounts: [UUID: Account] = [:]
    public var unreadable = 0

    public init() {}
  }

  public static func unfinished(_ value: JSONValue) throws -> Unfinished {
    let m = try Members(value, at: "unfinished")
    var result = Unfinished()
    guard let all = try m.object("accounts") else { return result }
    guard all.members.count <= maximumAccounts else { throw m.fail("accounts") }
    for (key, entry) in all.members {
      guard let id = UUID(uuidString: key), let a = try? Members(entry, at: "unfinished.accounts") else {
        result.unreadable += 1
        continue
      }
      let items: [JSONValue]
      do { items = try a.list("uploads", limit: maximumUnfinished) ?? [] } catch {
        result.unreadable += 1
        continue
      }
      var account = Unfinished.Account()
      var seen = Set<String>()
      for item in items {
        guard let upload = try? unfinishedUpload(item), seen.insert(upload.id).inserted else {
          result.unreadable += 1
          continue
        }
        account.uploads.append(upload)
      }
      account.isLooking = ((try? a.flag("isLooking")) ?? nil) ?? false
      account.isAsked = ((try? a.flag("isAsked")) ?? nil) ?? false
      account.isComplete = ((try? a.flag("isComplete")) ?? nil) ?? false
      account.problem = ((try? a.text("problem")) ?? nil).map { clean($0) }
      result.accounts[id] = account
    }
    return result
  }

  static func unfinishedUpload(_ value: JSONValue) throws -> Unfinished.Upload {
    let m = try Members(value, at: "unfinished.uploads")
    let id = try m.needText("id"), kind = try m.needText("kind"), path = try m.text("path") ?? ""
    guard !id.isEmpty, id.utf8.count <= maximumName else { throw m.fail("id") }
    guard !kind.isEmpty, kind.utf8.count <= 32 else { throw m.fail("kind") }
    guard path.utf8.count <= maximumText else { throw m.fail("path") }
    return Unfinished.Upload(
      id: id, kind: kind, path: clean(path), started: try m.date("started"), stored: try m.int64("stored").map { max($0, 0) },
      isAtLeast: try m.flag("isAtLeast") ?? false, expires: try m.date("expires"), isSwirls: try m.flag("isSwirls") ?? false,
      isRemoving: try m.flag("isRemoving") ?? false)
  }

  // MARK: Folders kept in step

  /// The `sync` state: {pairs, hasTrash, directions, schedules}. A pair's folder is on the server, and only shown here.
  public struct Sync: Sendable, Hashable {
    public struct Step: Sendable, Hashable {
      public var path: String
      /// Why, in the server's language.
      public var explanation: String
      /// `SyncStep.Reason`'s name, for saying it in this device's language.
      public var reason: String?
    }

    /// What a sync would do: the first steps of each kind, and how many there are.
    public struct Plan: Sendable, Hashable {
      public var copies: [Step] = []
      public var replacements: [Step] = []
      public var deletions: [Step] = []
      public var left: [Step] = []
      public var copyCount = 0
      public var replacementCount = 0
      public var deletionCount = 0
      public var leftCount = 0
      public var unchanged = 0
      public var bytes: Int64 = 0
      public var hasWork = false

      public init() {}
    }

    public struct Progress: Sendable, Hashable {
      public var done = 0
      public var total = 0
      public var bytes: Int64 = 0
      public var totalBytes: Int64 = 0
      public var current: String?

      public init() {}
    }

    public struct Pair: Sendable, Hashable, Identifiable {
      public var id: UUID
      /// The folder on the server, as it names it.
      public var folder: String
      public var name: String
      public var account: UUID
      public var path: String
      /// `SyncPair.Direction`'s and `SyncPair.Schedule`'s names.
      public var direction: String
      public var schedule: String
      public var replacesChanged: Bool
      public var mirrorsDeletions: Bool
      public var includesHidden: Bool
      public var lastRun: Date?
      public var lastResult: String?
      public var lastFailed: Bool
      public var isRunning: Bool
      public var isPlanning: Bool
      public var problem: String?
      public var deletesToTrash: Bool
      public var progress: Progress?
      public var plan: Plan?
    }

    public var pairs: [Pair] = []
    public var hasTrash = false
    public var unreadable = 0

    public init() {}
  }

  public static func sync(_ value: JSONValue) throws -> Sync {
    let m = try Members(value, at: "sync")
    var result = Sync()
    var seen = Set<UUID>()
    for item in try m.list("pairs", limit: maximumSyncPairs) ?? [] {
      guard let pair = try? syncPair(item), seen.insert(pair.id).inserted else {
        result.unreadable += 1
        continue
      }
      result.pairs.append(pair)
    }
    result.hasTrash = try m.flag("hasTrash") ?? false
    return result
  }

  static func syncPair(_ value: JSONValue) throws -> Sync.Pair {
    let m = try Members(value, at: "sync.pairs")
    let (account, path) = try location(m)
    let folder = try m.needText("folder"), direction = try m.needText("direction"), schedule = try m.text("schedule") ?? "manual"
    guard folder.utf8.count <= maximumText else { throw m.fail("folder") }
    guard direction.utf8.count <= 32, schedule.utf8.count <= 32 else { throw m.fail("direction") }
    var progress: Sync.Progress?
    if let p = try m.object("progress") {
      var value = Sync.Progress()
      value.total = max(try p.int("total") ?? 0, 0)
      value.done = min(max(try p.int("done") ?? 0, 0), value.total)
      value.totalBytes = max(try p.int64("totalBytes") ?? 0, 0)
      value.bytes = min(max(try p.int64("bytes") ?? 0, 0), value.totalBytes)
      value.current = try p.text("current").map { clean($0) }
      progress = value
    }
    return Sync.Pair(
      id: try uuid(m, "id"), folder: clean(folder), name: clean(try m.text("name") ?? ""), account: account, path: path, direction: direction,
      schedule: schedule, replacesChanged: try m.flag("replacesChanged") ?? false, mirrorsDeletions: try m.flag("mirrorsDeletions") ?? false,
      includesHidden: try m.flag("includesHidden") ?? false, lastRun: try m.date("lastRun"), lastResult: try m.text("lastResult").map { clean($0) },
      lastFailed: try m.flag("lastFailed") ?? false, isRunning: try m.flag("isRunning") ?? false, isPlanning: try m.flag("isPlanning") ?? false,
      problem: try m.text("problem").map { clean($0) }, deletesToTrash: try m.flag("deletesToTrash") ?? false, progress: progress,
      plan: try m.object("plan").map(syncPlan))
  }

  static func syncPlan(_ m: Members) throws -> Sync.Plan {
    func steps(_ key: String) throws -> [Sync.Step] {
      try (m.list(key, limit: maximumPlanSteps) ?? []).compactMap { item -> Sync.Step? in
        guard let s = try? Members(item, at: m.path + "." + key), let path = (try? s.text("path")) ?? nil, path.utf8.count <= maximumText else { return nil }
        let reason = ((try? s.text("reason")) ?? nil).flatMap { $0.utf8.count <= 32 ? $0 : nil }
        return Sync.Step(path: clean(path), explanation: clean(((try? s.text("explanation")) ?? nil) ?? ""), reason: reason)
      }
    }
    func count(_ key: String, _ shown: [Sync.Step]) throws -> Int { max(try m.int(key) ?? shown.count, shown.count) }
    var plan = Sync.Plan()
    plan.copies = try steps("copies")
    plan.replacements = try steps("replacements")
    plan.deletions = try steps("deletions")
    plan.left = try steps("left")
    plan.copyCount = try count("copyCount", plan.copies)
    plan.replacementCount = try count("replacementCount", plan.replacements)
    plan.deletionCount = try count("deletionCount", plan.deletions)
    plan.leftCount = try count("leftCount", plan.left)
    plan.unchanged = max(try m.int("unchanged") ?? 0, 0)
    plan.bytes = max(try m.int64("bytes") ?? 0, 0)
    plan.hasWork = try m.flag("hasWork") ?? (plan.copyCount + plan.replacementCount + plan.deletionCount > 0)
    return plan
  }

  // MARK: Paired devices

  /// One device paired with the server, as `remote.devices` answers: never with its key.
  public struct Device: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var system: String
    public var app: String
    public var rights: RemoteRight
    public var paired: Date?
    public var lastUsed: Date?
    public var isConnected: Bool
    /// The device that asked.
    public var isThis: Bool
  }

  public static func devices(_ value: JSONValue) throws -> Decoded<Device> {
    guard case .array(let items) = value, items.count <= maximumDevices else { throw RemoteDecodingError(path: "remote.devices") }
    var decoded = Decoded<Device>()
    var seen = Set<UUID>()
    for item in items {
      guard let one = try? device(item), seen.insert(one.id).inserted else {
        decoded.unreadable += 1
        continue
      }
      decoded.values.append(one)
    }
    return decoded
  }

  static func device(_ value: JSONValue) throws -> Device {
    let m = try Members(value, at: "remote.devices")
    guard let rights = try m.text("rights").flatMap(RemoteRight.init(rawValue:)) else { throw m.fail("rights") }
    // As the server cuts them, for names that a device chose itself.
    func short(_ key: String) throws -> String { String(clean(try m.text(key) ?? "").filter { !$0.isNewline }.prefix(64)) }
    return Device(
      id: try uuid(m, "id"), name: try short("name"), system: try short("system"), app: try short("app"), rights: rights, paired: try m.date("paired"),
      lastUsed: try m.date("lastUsed"), isConnected: try m.flag("isConnected") ?? false, isThis: try m.flag("isThis") ?? false)
  }
}

extension RemoteStates.Sync.Pair {
  /// One that a device asked the server for, shown until the server's state has it with its own id.
  public init(
    pending id: UUID, folder: String, account: UUID, path: String, direction: String, schedule: String, replacesChanged: Bool, mirrorsDeletions: Bool,
    includesHidden: Bool
  ) {
    self.init(
      id: id, folder: folder, name: URL(filePath: folder).lastPathComponent, account: account, path: path, direction: direction, schedule: schedule,
      replacesChanged: replacesChanged, mirrorsDeletions: mirrorsDeletions, includesHidden: includesHidden, lastRun: nil, lastResult: nil, lastFailed: false,
      isRunning: false, isPlanning: false, problem: nil, deletesToTrash: false, progress: nil, plan: nil)
  }
}
