import Foundation
import RemoteKit
import TorrentEngine

/// The bridge's states besides `update` (Docs/MOBILE.md), as a server sends them: its feeds and their rules, video and audio,
/// uploads, cloud connections and settings. What the bridge writes in a Codable form of the app's own types (`JSON.encode`) is
/// read with that form, and the app names those types, since this module doesn't know them. Every list is checked for its
/// length first, and one item that can't be read is left out and counted rather than taking the others with it.
public enum RemoteStates {
  /// More than the engines keep. A longer list isn't read at all.
  public static let maximumFeeds = 1_000
  /// For each feed; the engine keeps 300.
  public static let maximumFeedItems = 2_000
  public static let maximumRules = 1_000
  public static let maximumHistory = 2_000
  public static let maximumMedia = 20_000
  public static let maximumUploads = 100_000
  public static let maximumAccounts = 500
  /// What one name or path of a connection or upload may be.
  static let maximumText = 4_096

  /// The items of a list that could be read, and how many couldn't.
  public struct Decoded<Value> {
    public var values: [Value]
    public var unreadable: Int

    public init(values: [Value] = [], unreadable: Int = 0) {
      self.values = values
      self.unreadable = unreadable
    }
  }

  /// A list whose items have a Codable form, read one by one.
  public static func list<T: Decodable>(_ value: JSONValue?, as type: T.Type, limit: Int, at path: String) throws -> Decoded<T> {
    guard let value, value != .null else { return Decoded() }
    guard case .array(let items) = value, items.count <= limit else { throw RemoteDecodingError(path: path) }
    var decoded = Decoded<T>()
    decoded.values.reserveCapacity(items.count)
    for item in items {
      if let one = try? RemoteDecoding.coded(T.self, item, at: path) { decoded.values.append(one) } else { decoded.unreadable += 1 }
    }
    return decoded
  }

  // MARK: Feeds

  /// The `feeds` state: {feeds, items: {feed's id: [items]}, isRefreshing, downloadsAutomatically, lastError}.
  public struct Feeds<Feed, Item> {
    public var feeds: [Feed]
    public var items: [UUID: [Item]]
    public var isRefreshing: Bool
    public var downloadsAutomatically: Bool
    public var lastError: String?
    public var unreadable: Int
  }

  public static func feeds<F: Decodable, I: Decodable>(_ value: JSONValue, feed: F.Type, item: I.Type) throws -> Feeds<F, I> {
    let m = try Members(value, at: "feeds")
    let feeds = try list(m.member("feeds"), as: F.self, limit: maximumFeeds, at: "feeds.feeds")
    var items: [UUID: [I]] = [:]
    var unreadable = feeds.unreadable
    if let all = try m.object("items") {
      guard all.members.count <= maximumFeeds else { throw m.fail("items") }
      for (key, entries) in all.members {
        // Only a feed's id names its items.
        guard let id = UUID(uuidString: key) else {
          unreadable += 1
          continue
        }
        let decoded = try list(entries, as: I.self, limit: maximumFeedItems, at: "feeds.items")
        items[id] = decoded.values
        unreadable += decoded.unreadable
      }
    }
    return Feeds(
      feeds: feeds.values, items: items, isRefreshing: try m.flag("isRefreshing") ?? false,
      downloadsAutomatically: try m.flag("downloadsAutomatically") ?? false, lastError: try m.text("lastError").map { Self.clean($0) }, unreadable: unreadable)
  }

  /// The `feedRules` state: {rules: [rule with lastMatched, downloads, problem], history, waiting}.
  public struct FeedRules<History, Waiting> {
    public var rules: [FeedRule]
    public var lastMatched: [UUID: Date]
    public var downloads: [UUID: Int]
    public var problems: [UUID: String]
    public var history: [History]
    public var waiting: [Waiting]
    public var unreadable: Int
  }

  public static func feedRules<H: Decodable, W: Decodable>(_ value: JSONValue, history: H.Type, waiting: W.Type) throws -> FeedRules<H, W> {
    let m = try Members(value, at: "feedRules")
    var result = FeedRules<H, W>(rules: [], lastMatched: [:], downloads: [:], problems: [:], history: [], waiting: [], unreadable: 0)
    let items = try m.list("rules", limit: maximumRules) ?? []
    var seen = Set<UUID>()
    for item in items {
      // The rule's own form, and next to it what the server noted about it. Its form makes up an id for a rule without one,
      // which would be another one with every state, so only a rule that has its own is read.
      guard let notes = try? Members(item, at: "feedRules.rules"), let id = ((try? notes.text("id")) ?? nil).flatMap(UUID.init(uuidString:)),
        let rule = try? RemoteDecoding.coded(FeedRule.self, item, at: "feedRules.rules"), rule.id == id, seen.insert(rule.id).inserted
      else {
        result.unreadable += 1
        continue
      }
      result.rules.append(rule)
      if let date = (try? notes.date("lastMatched")) ?? nil { result.lastMatched[rule.id] = date }
      result.downloads[rule.id] = max(((try? notes.int("downloads")) ?? nil) ?? 0, 0)
      if let problem = (try? notes.text("problem")) ?? nil { result.problems[rule.id] = clean(problem) }
    }
    let history = try list(m.member("history"), as: H.self, limit: maximumHistory, at: "feedRules.history")
    let waiting = try list(m.member("waiting"), as: W.self, limit: maximumHistory, at: "feedRules.waiting")
    result.history = history.values
    result.waiting = waiting.values
    result.unreadable += history.unreadable + waiting.unreadable
    return result
  }

  // MARK: Video and audio

  /// The `media` state: {items: [the item's own form, with bytesPerSecond, eta, stream, canPlay, errorMessage]}.
  public static func media<M: Decodable>(_ value: JSONValue, as type: M.Type) throws -> Decoded<M> {
    try list(try Members(value, at: "media").member("items"), as: M.self, limit: maximumMedia, at: "media.items")
  }

  // MARK: Uploads

  /// A file on its way to one of the server's cloud connections, from the server.
  public struct Upload: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// The connection, and the path there.
    public var account: UUID
    public var path: String
    public var size: Int64
    public var sent: Int64
    public var problem: String?
    /// `CloudProblem`'s name.
    public var problemKind: String?
    public var nextTry: Date?
  }

  /// A file that arrived in the cloud.
  public struct FinishedUpload: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var account: UUID
    public var path: String
    public var size: Int64
    /// `CloudVerification`'s name.
    public var verification: String
    public var isComparing: Bool
    /// Whether the server can read it back and compare it with what was sent (`uploads.compare`).
    public var canCompare: Bool
    public var problem: String?
  }

  /// The `uploads` state: {items, finished, done, held}.
  public struct Uploads: Sendable, Hashable {
    public var items: [Upload] = []
    public var finished = 0
    public var done: [FinishedUpload] = []
    public var isHeld = false
    public var unreadable = 0

    public init() {}
  }

  public static func uploads(_ value: JSONValue) throws -> Uploads {
    let m = try Members(value, at: "uploads")
    var result = Uploads()
    for item in try m.list("items", limit: maximumUploads) ?? [] {
      guard let one = try? upload(item) else {
        result.unreadable += 1
        continue
      }
      result.items.append(one)
    }
    for item in try m.list("done", limit: maximumUploads) ?? [] {
      guard let one = try? finishedUpload(item) else {
        result.unreadable += 1
        continue
      }
      result.done.append(one)
    }
    result.finished = max(try m.int("finished") ?? 0, 0)
    result.isHeld = try m.flag("held") ?? false
    return result
  }

  static func upload(_ value: JSONValue) throws -> Upload {
    let m = try Members(value, at: "uploads.items")
    let (account, path) = try location(m)
    let size = max(try m.int64("size") ?? 0, 0)
    return Upload(
      id: try uuid(m, "id"), name: clean(try m.text("name") ?? ""), account: account, path: path, size: size, sent: min(max(try m.int64("sent") ?? 0, 0), size),
      problem: try m.text("problem").map { clean($0) }, problemKind: try m.text("problemKind"), nextTry: try m.date("nextTry"))
  }

  static func finishedUpload(_ value: JSONValue) throws -> FinishedUpload {
    let m = try Members(value, at: "uploads.done")
    let (account, path) = try location(m)
    return FinishedUpload(
      id: try uuid(m, "id"), name: clean(try m.text("name") ?? ""), account: account, path: path, size: max(try m.int64("size") ?? 0, 0),
      verification: try m.text("verification") ?? "", isComparing: try m.flag("isComparing") ?? false, canCompare: try m.flag("canCompare") ?? false,
      problem: try m.text("problem").map { clean($0) })
  }

  /// {account, path}, as a cloud folder's Codable form.
  static func location(_ m: Members) throws -> (UUID, String) {
    guard let place = try m.object("location") else { throw m.fail("location") }
    let path = try place.text("path") ?? ""
    guard path.utf8.count <= maximumText else { throw place.fail("path") }
    return (try uuid(place, "account"), path)
  }

  // MARK: Cloud

  /// One of the server's cloud connections, as `JSON.account` sends it: never with anything that signs in.
  public struct CloudAccount: Sendable, Hashable, Identifiable {
    public var id: UUID
    /// `CloudProvider`'s name.
    public var provider: String
    public var name: String
    public var added: Date
    /// What the connection's form shows, by `CloudField`'s name: an address, a user name, a folder.
    public var shown: [String: String]
    /// Whether its files are encrypted before they leave the server.
    public var isEncrypted: Bool
  }

  /// The `cloud` state: {accounts, problem}.
  public struct Cloud: Sendable, Hashable {
    public var accounts: [CloudAccount] = []
    /// Why the server can't open its saved connections, in its words.
    public var problem: String?
    public var unreadable = 0

    public init() {}
  }

  public static func cloud(_ value: JSONValue) throws -> Cloud {
    let m = try Members(value, at: "cloud")
    var result = Cloud()
    var seen = Set<UUID>()
    for item in try m.list("accounts", limit: maximumAccounts) ?? [] {
      guard let account = try? cloudAccount(item), seen.insert(account.id).inserted else {
        result.unreadable += 1
        continue
      }
      result.accounts.append(account)
    }
    result.problem = try m.text("problem").map { clean($0) }
    return result
  }

  static func cloudAccount(_ value: JSONValue) throws -> CloudAccount {
    let m = try Members(value, at: "cloud.accounts")
    var shown: [String: String] = [:]
    if let fields = try m.object("shown") {
      guard fields.members.count <= 64 else { throw m.fail("shown") }
      // A server sends nothing that signs in, and this device never keeps one that came all the same.
      guard case .object(let kept) = Redaction.scrub(.object(fields.members)) else { throw m.fail("shown") }
      for (name, field) in kept {
        guard case .string(let text) = field, name.utf8.count <= 64, text.utf8.count <= maximumText else { continue }
        shown[name] = clean(text)
      }
    }
    // Present only for a connection whose files are encrypted before they leave the server.
    let encryption = try m.object("encryption")
    return CloudAccount(
      id: try uuid(m, "id"), provider: try m.needText("provider"), name: clean(try m.text("name") ?? ""), added: try m.date("added") ?? Date(timeIntervalSince1970: 0),
      shown: shown, isEncrypted: encryption != nil)
  }

  // MARK: Parts

  static func uuid(_ m: Members, _ key: String) throws -> UUID {
    guard let id = UUID(uuidString: try m.needText(key)) else { throw m.fail(key) }
    return id
  }

  /// Words from a server, without control characters and at most a few thousand characters long.
  static func clean(_ text: String) -> String {
    var kept = String.UnicodeScalarView()
    var count = 0
    for scalar in text.unicodeScalars where scalar == "\n" || !CharacterSet.controlCharacters.contains(scalar) {
      guard count < maximumText else { break }
      kept.append(scalar)
      count += 1
    }
    return String(kept)
  }
}

/// Which settings are a server's and which stay this device's, while a server is shown. The server's are read from
/// its `settings` state and changed with `settings.set`, by its rights; this device's own go on as they are, and the pages show
/// them. Docs/MOBILE.md lists both.
public enum RemoteSettings {
  /// How this device looks, locks and tells, what it shows in the system, how it adds, keeps itself awake and works in the
  /// background, and whether its library goes into the system's backups. Nothing else: while a server is shown, the app shows
  /// that server, so what governs its transfers and its library is the server's: the queue with its time plans and
  /// conditions (`queue`, and the alternative speeds' schedule from before, which is one of the plans), its watched folders, its
  /// automatic backups, and its route. This device's own route also carries remote control, so it's changed while this device
  /// is shown; on these pages it stays as it is.
  public static let deviceKeys: Set<String> = [
    "appearance", "compactRows", "showLiveActivity", "showMenuBarItem", "showDockProgress", "locksApp", "notifyOnCompletion", "playCompletionSound",
    "notifyOnErrors", "widgetsIncludeCompleted", "keepAwake", "keepAwakeBatteryLevel", "localNetworkRequested", "keepsWorkingInBackground",
    "showAddOptions", "confirmRemoval", "asksWhereToSave", "haptics", "includesInDeviceBackups",
  ]

  /// Whether a setting is the server's while it's shown.
  public static func isServers(_ key: String) -> Bool { !deviceKeys.contains(key) }

  /// The server's own settings out of all it sent.
  public static func servers(_ settings: [String: JSONValue]) -> [String: JSONValue] { settings.filter { isServers($0.key) } }

  /// What `settings.set` has to send so that the server has `new`: the server's settings whose values differ, and nothing of this
  /// device's own.
  public static func changes(from old: [String: JSONValue], to new: [String: JSONValue]) -> [String: JSONValue] {
    new.filter { isServers($0.key) && old[$0.key] != $0.value }
  }
}

extension RemoteDecoding {
  /// The parts of `JSON.statistics` that the settings pages show about the whole server: port forwarding, uTP, holepunching,
  /// blocklists, the route and the reachability check. Words in them are the server's, in its language. A part that can't be
  /// read stays as this device's engine starts it.
  static func serverWide(_ m: Members, into s: inout SessionStatistics) {
    if let part = (try? m.object("portMapping")) ?? nil, let value = try? portMapping(part) { s.portMapping = value }
    if let part = (try? m.object("utp")) ?? nil {
      var utp = UTPStatus()
      utp.isOn = ((try? part.flag("isOn")) ?? nil) ?? false
      utp.problem = ((try? part.text("problem")) ?? nil).map(RemoteStates.clean)
      utp.isWaiting = ((try? part.flag("isWaiting")) ?? nil) ?? false
      utp.connections = max(((try? part.int("connections")) ?? nil) ?? 0, 0)
      utp.holdsBackTCP = ((try? part.flag("holdsBackTCP")) ?? nil) ?? false
      s.utp = utp
    }
    if let part = (try? m.object("holepunch")) ?? nil {
      var holepunch = HolepunchStatus()
      holepunch.isOn = ((try? part.flag("isOn")) ?? nil) ?? false
      holepunch.problem = ((try? part.text("problem")) ?? nil).map(RemoteStates.clean)
      holepunch.connected = max(((try? part.int("connected")) ?? nil) ?? 0, 0)
      holepunch.introduced = max(((try? part.int("introduced")) ?? nil) ?? 0, 0)
      s.holepunch = holepunch
    }
    if let part = (try? m.object("blocklist")) ?? nil, let value = try? blocklist(part) { s.blocklist = value }
    if let part = (try? m.object("route")) ?? nil, let value = try? route(part) { s.route = value }
    if let part = (try? m.object("reachability")) ?? nil, let value = try? reachability(part) { s.reachability = value }
  }

  static func portMapping(_ m: Members) throws -> PortMappingStatus {
    var p = PortMappingStatus()
    p.phase = try m.text("phase").flatMap(PortMappingStatus.Phase.init(rawValue:)) ?? .off
    p.method = try m.text("protocol").flatMap(PortMappingProtocol.init(rawValue:))
    p.upnpVersion = try m.int("upnpVersion")
    p.foundBy = try m.text("foundBy").flatMap(PortMappingDiscovery.init(rawValue:))
    p.routerName = try m.text("routerName").map(RemoteStates.clean)
    p.routerAddress = try m.text("routerAddress").map(RemoteStates.clean)
    p.outsideAddress = try m.text("outsideAddress").map(RemoteStates.clean)
    p.outsidePort = try m.int("outsidePort").flatMap(UInt16.init(exactly:))
    p.outsideUDPPort = try m.int("outsideUDPPort").flatMap(UInt16.init(exactly:))
    p.localPort = try m.int("localPort").flatMap(UInt16.init(exactly:)) ?? 0
    p.hasTCP = try m.flag("hasTCP") ?? false
    p.hasUDP = try m.flag("hasUDP") ?? false
    p.ipv6 = try m.text("ipv6").flatMap(PortMappingIPv6.init(rawValue:))
    p.renewsAt = try m.date("renewsAt")
    p.isPermanent = try m.flag("isPermanent") ?? false
    p.isInsideVPN = try m.flag("isInsideVPN") ?? false
    p.nextTry = try m.date("nextTry")
    return p
  }

  static func blocklist(_ m: Members) throws -> BlocklistStatus {
    var b = BlocklistStatus()
    b.lists = try (m.list("lists", limit: 1_000) ?? []).compactMap { item -> BlocklistStatus.List? in
      let l = try Members(item, at: "statistics.blocklist.lists")
      guard let id = UUID(uuidString: try l.needText("id")) else { return nil }
      var list = BlocklistStatus.List(id: id)
      list.entries = try l.int("entries")
      list.updated = try l.date("updated")
      list.skipped = max(try l.int("skipped") ?? 0, 0)
      list.isUpdating = try l.flag("isUpdating") ?? false
      list.problem = try l.text("problem").map(RemoteStates.clean)
      list.nextUpdate = try l.date("nextUpdate")
      return list
    }
    b.ipv4Ranges = max(try m.int("ipv4Ranges") ?? 0, 0)
    b.ipv6Ranges = max(try m.int("ipv6Ranges") ?? 0, 0)
    b.isPreparing = try m.flag("isPreparing") ?? false
    b.bans = max(try m.int("bans") ?? 0, 0)
    b.bansRevision = try m.int("bansRevision") ?? 0
    b.waitsForWiFi = try m.flag("waitsForWiFi") ?? false
    return b
  }

  static func route(_ m: Members) throws -> SessionRoute {
    var r = SessionRoute()
    r.acceptsIncoming = try m.flag("acceptsIncoming") ?? true
    r.problems = try (m.list("problems", limit: 64) ?? []).compactMap { item -> SessionRoute.Problem? in
      let p = try Members(item, at: "statistics.route.problems")
      // Kinds of traffic and ways out that this version doesn't know are left out.
      guard let kind = raw(\SessionRoute.Problem.kind, try p.needText("kind")), let transport = raw(\SessionRoute.Problem.transport, try p.needText("transport"))
      else { return nil }
      return SessionRoute.Problem(kind: kind, transport: transport, message: RemoteStates.clean(try p.text("message") ?? ""), isWaiting: try p.flag("isWaiting") ?? false)
    }
    return r
  }

  static func reachability(_ m: Members) throws -> Reachability {
    var r = Reachability()
    r.verdict = try m.text("verdict").flatMap(Reachability.Verdict.init(rawValue:)) ?? .limited
    r.summary = RemoteStates.clean(try m.text("summary") ?? "")
    r.outsideIPv4 = try m.text("outsideIPv4").map(RemoteStates.clean)
    r.outsideIPv6 = try m.text("outsideIPv6").map(RemoteStates.clean)
    r.lines = try (m.list("lines", limit: 64) ?? []).compactMap { item -> Reachability.Line? in
      let l = try Members(item, at: "statistics.reachability.lines")
      guard let topic = try l.text("topic").flatMap(Reachability.Topic.init(rawValue:)),
        let verdict = try l.text("verdict").flatMap(Reachability.Verdict.init(rawValue:))
      else { return nil }
      return Reachability.Line(
        topic: topic, verdict: verdict, value: try l.text("value").map(RemoteStates.clean), reason: RemoteStates.clean(try l.text("reason") ?? ""),
        nextStep: try l.text("nextStep").map(RemoteStates.clean))
    }
    // The check from outside runs on the server, which a device with the right to manage it starts there (`reachability.check`).
    // A server from before, or what can't be read of it, leaves it to the server's own pages.
    if let part = (try? m.object("check")) ?? nil, let check = try? connectionCheck(part) {
      r.check = check
    } else {
      r.check.unavailableReason = String(localized: "The server checks its connection itself.")
    }
    return r
  }

  static func connectionCheck(_ m: Members) throws -> ConnectionCheckStatus {
    var c = ConnectionCheckStatus()
    c.isAvailable = try m.flag("isAvailable") ?? false
    c.isRunning = try m.flag("isRunning") ?? false
    c.unavailableReason = try m.text("unavailableReason").map(RemoteStates.clean)
    c.finishedAt = try m.date("finishedAt")
    c.nextAllowed = try m.date("nextAllowed")
    // One for each kind of address.
    c.results = try (m.list("results", limit: 8) ?? []).compactMap { item -> ConnectionCheckStatus.Result? in
      let x = try Members(item, at: "statistics.reachability.check.results")
      guard let family = try x.text("family").flatMap(AddressFamily.init(rawValue:)), let date = try x.date("date") else { return nil }
      var result = ConnectionCheckStatus.Result(family: family, date: date)
      result.address = try x.text("address").map(RemoteStates.clean)
      result.tcp = try x.text("tcp").flatMap(ConnectionCheckStatus.Outcome.init(rawValue:)) ?? .notTested
      result.utp = try x.text("utp").flatMap(ConnectionCheckStatus.Outcome.init(rawValue:)) ?? .notTested
      result.dht = try x.text("dht").flatMap(ConnectionCheckStatus.Outcome.init(rawValue:)) ?? .notTested
      result.problem = try x.text("problem").map(RemoteStates.clean)
      return result
    }
    return c
  }

  /// A value of an enumeration that's only known by the member it's for.
  private static func raw<Root, Value: RawRepresentable>(_ member: KeyPath<Root, Value>, _ text: String) -> Value? where Value.RawValue == String {
    Value(rawValue: text)
  }
}
