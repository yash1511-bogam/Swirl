#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RemoteKit
import ServerCore

/// What the interfaces need of a person's engine: the Android bridge's dispatcher (Docs/MOBILE.md), and the newest of its states.
/// Swirl Server gives them one for the interface's person; tests give them one of their own.
public protocol CompatibilityEngine: Sendable {
  /// A call of the dispatcher, answered as the bridge answers: `{"ok": …}` or `{"error": {"message", "code", "detail"}}`.
  func call(_ method: String, _ arguments: JSONValue) async -> JSONValue
  /// The newest value of a state the engine publishes as an event (`update`, `settings`, `categories`), or nil before the first.
  func state(_ topic: String) async -> JSONValue?
  /// The person's download folders: the only ones that may be named.
  var folders: [String] { get }
  /// Free and total bytes of the disk that a folder is on.
  func space(at path: String) -> (free: Int64, total: Int64)?
}

/// Why something wasn't done, for the interface to say in its own way.
public struct Refusal: Error, Sendable, Equatable {
  public enum Kind: Sendable, Equatable {
    /// The interface's rights don't include it.
    case forbidden
    /// A folder outside the allowed ones.
    case forbiddenFolder
    case notFound
    case invalid
    case duplicate
    /// What the engine refused for another reason, with its message.
    case failed
  }

  public var kind: Kind
  public var message: String

  public init(_ kind: Kind, _ message: String) {
    self.kind = kind
    self.message = message
  }
}

/// Free and total bytes of the disk that a path is on.
public enum DiskSpace {
  public static func of(_ path: String) -> (free: Int64, total: Int64)? {
    var facts = statvfs()
    guard statvfs(path, &facts) == 0 else { return nil }
    let unit = Int64(facts.f_frsize == 0 ? facts.f_bsize : facts.f_frsize)
    return (Int64(facts.f_bavail) * unit, Int64(facts.f_blocks) * unit)
  }
}

/// The engine as one interface may use it: every call is checked against the interface's rights and its folders before the
/// engine sees it, the same way remote control checks a paired device's (RemoteKit's `RemoteMethods`, `FolderRule`).
struct EngineAccess: Sendable {
  enum Need: Sendable {
    case look, add, control, delete
  }

  /// Every method the interfaces call, what it needs, and which of its arguments name folders on the server.
  static let methods: [String: (need: Need, paths: [[String]])] = {
    var table: [String: (need: Need, paths: [[String]])] = [:]
    for name in ["settings.get", "torrent.details", "category.list"] { table[name] = (.look, []) }
    // Only a torrent file that's sent along: never a path on the server.
    table["torrent.inspect"] = (.add, [])
    for name in ["torrent.add", "torrent.addMagnet", "web.open"] { table[name] = (.add, [["save", "folder"]]) }
    for name in [
      "torrent.resume", "torrent.pause", "torrent.stop", "torrent.forceStart", "torrent.recheck", "torrent.reannounce", "torrent.setLabels",
      "torrent.setPriority", "torrent.setSequential", "torrent.setSuperSeeding", "torrent.setLimits", "torrent.setSeedingGoals",
      "torrent.setFilePriorities", "torrent.rename", "torrent.renameFile", "torrent.moveInQueue", "torrent.addTracker", "torrent.removeTracker",
      "torrent.remove", "category.assign", "category.relabel", "category.add", "reachability.check", "blocklist.update", "trackers.replace",
      "settings.set",
    ] {
      table[name] = (.control, [])
    }
    table["torrent.move"] = (.control, [["folder"]])
    table["category.save"] = (.control, [["category", "place", "folder"], ["category", "unfinishedFolder"]])
    return table
  }()

  /// The settings that a program may change: the speed limits of everything, which the apps have in their menus. Everything
  /// else in the settings is managing the server, which these interfaces never may.
  static let speedSettings: Set<String> = [
    "downloadLimitEnabled", "downloadLimit", "uploadLimitEnabled", "uploadLimit", "alternativeSpeedsEnabled", "alternativeDownloadLimit",
    "alternativeUploadLimit",
  ]

  /// The highest speed limit a program may set, in KiB a second: far beyond any line, and far from what overflows once the
  /// engine counts it in bytes.
  static let fastestLimit: Int64 = 1 << 30

  let engine: any CompatibilityEngine
  let rights: Set<CompatibilitySettings.Right>
  let folders: FolderRule

  init(engine: any CompatibilityEngine, rights: Set<CompatibilitySettings.Right>) {
    self.engine = engine
    self.rights = rights
    folders = FolderRule(engine.folders)
  }

  func allows(_ need: Need) -> Bool {
    switch need {
    case .look: true
    case .add: rights.contains(.add)
    case .control: rights.contains(.control)
    case .delete: rights.contains(.delete)
    }
  }

  /// The answer's `ok`, or a refusal.
  @discardableResult
  func call(_ method: String, _ arguments: [String: JSONValue] = [:]) async throws(Refusal) -> JSONValue {
    guard let rule = Self.methods[method] else { throw Refusal(.forbidden, "Swirl doesn’t let programs do this here.") }
    var need = rule.need
    if method == "torrent.remove", arguments["deleteData"] == .bool(true) || arguments["deleteFiles"] == .bool(true) { need = .delete }
    if method == "settings.set", !arguments.keys.allSatisfy(Self.speedSettings.contains) {
      throw Refusal(.forbidden, "Programs may only change Swirl’s speed limits. Everything else is for Swirl’s apps.")
    }
    // The bridge would read a torrent file from a path on the server, which no program may name.
    if method == "torrent.inspect", arguments["path"] != nil { throw Refusal(.forbidden, "Swirl takes torrent files from programs only as they send them.") }
    guard allows(need) else { throw Refusal(.forbidden, Self.words(for: need)) }
    var checked = JSONValue.object(method == "settings.set" ? arguments.mapValues(Self.bounded) : arguments)
    for path in rule.paths {
      guard let value = check(checked, path[...]) else { throw Refusal(.forbiddenFolder, "That folder isn’t one of the folders Swirl allows here.") }
      checked = value
    }
    let answer = await engine.call(method, checked)
    if let ok = answer["ok"] { return ok }
    let error = answer["error"]
    let message = error?["message"]?.stringValue ?? "The engine didn’t answer."
    switch error?["code"]?.stringValue {
    case "notFound": throw Refusal(.notFound, message)
    case "duplicate": throw Refusal(.duplicate, message)
    case "missing", "invalidTorrent", "badURL", "notWebAddress": throw Refusal(.invalid, message)
    default: throw Refusal(.failed, message)
    }
  }

  static func words(for need: Need) -> String {
    switch need {
    case .look: "Not allowed."
    case .add: "This program may not add transfers to Swirl (rights in the server’s settings)."
    case .control: "This program may not change transfers in Swirl (rights in the server’s settings)."
    case .delete: "This program may not delete downloaded files (rights in the server’s settings)."
    }
  }

  /// A speed limit within what the engine can count; the switches stay as they are.
  static func bounded(_ value: JSONValue) -> JSONValue {
    switch value {
    case .integer(let number): .integer(min(max(number, 0), fastestLimit))
    case .double(let number): .integer(number.isFinite ? Int64(min(max(number, 0), Double(fastestLimit))) : 0)
    default: value
    }
  }

  /// The arguments with each path as it was checked, or nil for one outside the allowed folders.
  private func check(_ value: JSONValue, _ path: ArraySlice<String>) -> JSONValue? {
    guard let first = path.first else {
      guard case .string(let text) = value else { return value }
      return folders.allows(text).map { JSONValue.string($0) }
    }
    guard case .object(var members) = value, let member = members[first] else { return value }
    guard let checked = check(member, path.dropFirst()) else { return nil }
    members[first] = checked
    return .object(members)
  }

  /// A folder that a program named, checked; nil for one outside the allowed folders.
  func folder(_ path: String) -> String? { folders.allows(path) }

  /// The newest state, or an empty one before the engine sent any.
  func state(_ topic: String) async -> [String: JSONValue] { await engine.state(topic)?.objectValue ?? [:] }

  /// Every transfer, in the queue's order.
  func transfers() async -> [Transfer] {
    let update = await state("update")
    return (update["torrents"]?.arrayValue ?? []).compactMap { $0.objectValue.map(Transfer.init) }.sorted { $0.queuePosition < $1.queuePosition }
  }
}

/// One transfer from the `update` event, as the bridge describes it (`TorrentSnapshot` in Docs/MOBILE.md).
struct Transfer: Sendable {
  let raw: [String: JSONValue]

  init(_ raw: [String: JSONValue]) { self.raw = raw }

  func text(_ key: String) -> String? { raw[key]?.stringValue }
  func number(_ key: String) -> Double? { raw[key]?.doubleValue }
  func whole(_ key: String) -> Int64? {
    switch raw[key] {
    case .integer(let value)?: value
    case .double(let value)? where value.isFinite && abs(value) < 9e18: Int64(value)
    default: nil
    }
  }
  func flag(_ key: String) -> Bool { raw[key]?.boolValue ?? false }

  var id: String { text("id") ?? "" }
  var name: String { text("name") ?? "" }
  var activity: String { text("activity") ?? "stopped" }
  var hasMetadata: Bool { flag("hasMetadata") }
  var progress: Double { number("progress") ?? 0 }
  var wantedSize: Int64 { whole("wantedSize") ?? 0 }
  var totalSize: Int64 { whole("totalSize") ?? 0 }
  var completedSize: Int64 { whole("completedSize") ?? 0 }
  var downloadRate: Int64 { Int64(max(number("downloadRate") ?? 0, 0)) }
  var uploadRate: Int64 { Int64(max(number("uploadRate") ?? 0, 0)) }
  var eta: Double? { number("eta").flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
  var connectedSeeds: Int { Int(whole("connectedSeeds") ?? 0) }
  var connectedPeers: Int { Int(whole("connectedPeers") ?? 0) }
  var swarmSeeds: Int? { whole("swarmSeeds").map(Int.init) ?? raw["swarmEstimate"]?["seeds"]?.intValue }
  var swarmLeechers: Int? { whole("swarmLeechers").map(Int.init) ?? raw["swarmEstimate"]?["peers"]?.intValue }
  var uploadedTotal: Int64 { whole("uploadedTotal") ?? 0 }
  var downloadedTotal: Int64 { whole("downloadedTotal") ?? 0 }
  var ratio: Double { number("ratio") ?? 0 }
  var addedDate: Double { number("addedDate") ?? 0 }
  var completedDate: Double? { number("completedDate") }
  var savePath: String { text("savePath") ?? "" }
  var errorMessage: String? { text("errorMessage") }
  var isPrivate: Bool { flag("isPrivate") }
  var labels: [String] { raw["labels"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
  var trackerHosts: [String] { raw["trackerHosts"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
  var isSequential: Bool { flag("isSequential") }
  var isForceStarted: Bool { flag("isForceStarted") }
  var queuePosition: Int { Int(whole("queuePosition") ?? 0) }
  var availability: Double { number("availability") ?? 0 }
  var infoHashV1: String? { text("infoHashV1") }
  var infoHashV2: String? { text("infoHashV2") }
  var downloadLimit: Int64? { whole("downloadLimit") }
  var uploadLimit: Int64? { whole("uploadLimit") }
  var magnetURI: String { text("magnetURI") ?? "" }
  /// `TransferPriority`: 1 low, 2 normal, 4 high, 8 highest.
  var priority: Int { Int(whole("priority") ?? 2) }
  var ratioLimit: Double? { number("ratioLimit") }
  var isComplete: Bool { flag("isComplete") }
  var isStalled: Bool { flag("isStalled") }
  var category: String? { text("category") }
  var isSuperSeeding: Bool { flag("isSuperSeeding") }
  var checkProgress: Double? { number("checkProgress") ?? raw["check"]?["progress"]?.doubleValue }
  var isCheckWaiting: Bool { raw["check"]?["isWaiting"]?.boolValue ?? false }
  /// Files that go somewhere else afterwards are being moved.
  var isMoving: Bool { raw["afterwards"]?["step"]?.stringValue == "move" }

  /// The hash that programs know a torrent by: its v1 info hash, or the first 40 digits of its v2 one, as BitTorrent's
  /// trackers and qBittorrent's own `hash` have it for a v2-only torrent.
  var hash: String { (infoHashV1 ?? infoHashV2.map { String($0.prefix(40)) } ?? id).lowercased() }

  /// Whether a hash or ID that a program sent names this transfer.
  func isNamed(_ given: String) -> Bool {
    let lower = given.lowercased()
    return lower == hash || lower == id || lower == infoHashV1 || lower == infoHashV2
  }

  var isPaused: Bool { activity == "paused" || activity == "stopped" }
  var isActive: Bool { ["checking", "fetchingMetadata", "downloading", "seeding"].contains(activity) }
  var left: Int64 { max(wantedSize - completedSize, 0) }
}

extension JSONValue {
  /// A number in JSON for a byte count or a rate, as a whole number.
  static func whole(_ value: Int64) -> JSONValue { .integer(value) }
  static func whole(_ value: Int) -> JSONValue { .integer(Int64(value)) }
}
