import Foundation
import RemoteKit
import Testing
import TorrentEngine
@testable import RemoteModel

/// The bridge's states besides `update`, as a server sends them (Android/Bridge/Sources/SwirlBridge: Engine.swift's `feedState`,
/// `cloudState` and `uploadState`, Engine+FeedRules.swift and `JSON.media`), and the settings that stay this device's.
@Suite struct ServerStatesTests {
  /// Stand-ins for the app's Feed and FeedItem, which the app hands to the decoder.
  struct Feed: Decodable, Equatable {
    var id: UUID
    var title: String
  }

  struct Item: Decodable, Equatable {
    var id: String
    var feedID: UUID
    var title: String
    var isRead: Bool
  }

  static let feedA = UUID(uuidString: "00000000-0000-4000-8000-00000000000A")!
  static let feedB = UUID(uuidString: "00000000-0000-4000-8000-00000000000B")!
  static let account = UUID(uuidString: "0E7A1B2C-0000-4000-8000-000000000001")!

  static func parse(_ text: String) throws -> JSONValue { try JSONValue(parsing: Data(text.utf8)) }

  // MARK: Feeds

  @Test func feedsWithTheirItems() throws {
    let state = try Self.parse(
      """
      {"feeds":[{"id":"\(Self.feedA)","title":"Linux"},{"id":"\(Self.feedB)","title":"Films"},{"title":"no id"}],
      "items":{"\(Self.feedA)":[{"id":"1","feedID":"\(Self.feedA)","title":"Ubuntu","isRead":false},{"id":"2","title":"damaged"}],
      "not a feed":[]},"isRefreshing":true,"downloadsAutomatically":true,"lastError":"Timed out\\u0007 again","fromTheFuture":1}
      """)
    let feeds = try RemoteStates.feeds(state, feed: Feed.self, item: Item.self)
    #expect(feeds.feeds == [Feed(id: Self.feedA, title: "Linux"), Feed(id: Self.feedB, title: "Films")])
    #expect(feeds.items[Self.feedA] == [Item(id: "1", feedID: Self.feedA, title: "Ubuntu", isRead: false)])
    #expect(feeds.isRefreshing && feeds.downloadsAutomatically)
    // A control character from the server doesn't reach the screens.
    #expect(feeds.lastError == "Timed out again")
    // The feed without an id, the damaged item and the list under a name that isn't a feed's.
    #expect(feeds.unreadable == 3)
  }

  @Test func feedsThatCantBeRead() throws {
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.feeds(try Self.parse(#"{"feeds":{"a":1}}"#), feed: Feed.self, item: Item.self) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.feeds(try Self.parse("[]"), feed: Feed.self, item: Item.self) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.feeds(try Self.parse(#"{"isRefreshing":"yes"}"#), feed: Feed.self, item: Item.self) }
    let tooMany = "[" + Array(repeating: #"{"id":"\#(Self.feedA)","title":"x"}"#, count: RemoteStates.maximumFeeds + 1).joined(separator: ",") + "]"
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.feeds(try Self.parse(#"{"feeds":\#(tooMany)}"#), feed: Feed.self, item: Item.self) }
    // Nothing at all is no feeds.
    let empty = try RemoteStates.feeds(try Self.parse("{}"), feed: Feed.self, item: Item.self)
    #expect(empty.feeds.isEmpty && empty.items.isEmpty && !empty.isRefreshing && empty.lastError == nil)
  }

  @Test func rulesWithWhatTheServerNoted() throws {
    let rule = FeedRule(id: UUID(uuidString: "00000000-0000-4000-8000-0000000000C1")!, name: "Series", feeds: [Self.feedA])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard case .object(var form) = try JSONValue(parsing: try encoder.encode(rule)) else { Issue.record("Not an object"); return }
    form["lastMatched"] = 1_767_225_600
    form["downloads"] = 4
    form["problem"] = "The pattern took too long"
    let state: JSONValue = [
      "rules": [.object(form), .object(form), ["name": "no id"]],
      "history": [["id": "h1", "what": "anything"], "damaged"],
      "waiting": [],
    ]
    struct History: Decodable { var id: String }
    struct Waiting: Decodable { var id: String }
    let rules = try RemoteStates.feedRules(state, history: History.self, waiting: Waiting.self)
    #expect(rules.rules.map(\.id) == [rule.id])
    #expect(rules.rules.first?.feeds == [Self.feedA])
    #expect(rules.lastMatched[rule.id] == Date(timeIntervalSince1970: 1_767_225_600))
    #expect(rules.downloads[rule.id] == 4)
    #expect(rules.problems[rule.id] == "The pattern took too long")
    #expect(rules.history.map(\.id) == ["h1"])
    // The same rule twice, the one without an id, and the history entry that isn't one.
    #expect(rules.unreadable == 3)
  }

  // MARK: Video and audio

  @Test func mediaItems() throws {
    struct Media: Decodable { var id: String; var title: String }
    let state = try Self.parse(#"{"items":[{"id":"m1","title":"Talk","bytesPerSecond":100,"canPlay":true},{"title":"no id"}]}"#)
    let media = try RemoteStates.media(state, as: Media.self)
    #expect(media.values.map(\.id) == ["m1"])
    #expect(media.unreadable == 1)
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.media(try Self.parse(#"{"items":"m1"}"#), as: Media.self) }
  }

  // MARK: Uploads

  @Test func uploadsOfTheServer() throws {
    let state = try Self.parse(
      """
      {"items":[{"id":"00000000-0000-4000-8000-0000000000D1","name":"film.mkv","location":{"account":"\(Self.account)","path":"Films/film.mkv"},
      "size":1000,"sent":5000,"problem":"Offline","problemKind":"offline","nextTry":1767225700},
      {"id":"not an id","name":"x","location":{"account":"\(Self.account)","path":"x"},"size":1,"sent":0},
      {"id":"00000000-0000-4000-8000-0000000000D2","name":"no place","size":1}],
      "finished":7,"done":[{"id":"00000000-0000-4000-8000-0000000000D3","name":"a.iso","location":{"account":"\(Self.account)","path":"a.iso"},
      "size":10,"verification":"checked","canCompare":false,"isComparing":true}],"held":true}
      """)
    let uploads = try RemoteStates.uploads(state)
    #expect(uploads.items.count == 1)
    let upload = try #require(uploads.items.first)
    #expect(upload.account == Self.account && upload.path == "Films/film.mkv" && upload.name == "film.mkv")
    // More sent than the file has isn't believed.
    #expect(upload.sent == 1000)
    #expect(upload.problemKind == "offline" && upload.nextTry == Date(timeIntervalSince1970: 1_767_225_700))
    #expect(uploads.done.map(\.verification) == ["checked"] && uploads.done.first?.isComparing == true)
    #expect(uploads.finished == 7 && uploads.isHeld)
    #expect(uploads.unreadable == 2)
  }

  @Test func whatTheServerCanCompareIsForItToSay() throws {
    let state = try Self.parse(
      """
      {"items":[],"done":[{"id":"00000000-0000-4000-8000-0000000000D4","name":"b.iso","location":{"account":"\(Self.account)","path":"b.iso"},
      "size":10,"verification":"sizeMatches","canCompare":true},
      {"id":"00000000-0000-4000-8000-0000000000D5","name":"c.iso","location":{"account":"\(Self.account)","path":"c.iso"},"size":10,"verification":"notChecked"},
      {"id":"00000000-0000-4000-8000-0000000000D6","name":"d.iso","location":{"account":"\(Self.account)","path":"d.iso"},"size":10,"canCompare":"yes"}]}
      """)
    let uploads = try RemoteStates.uploads(state)
    // Without the member, it can't.
    #expect(uploads.done.map(\.canCompare) == [true, false])
    // A flag that isn't one makes the file unreadable, as any other member that's wrong does.
    #expect(uploads.unreadable == 1)
  }

  // MARK: Cloud

  @Test func connectionsNeverWithCredentials() throws {
    let state = try Self.parse(
      """
      {"accounts":[{"id":"\(Self.account)","provider":"webdav","name":"NAS","added":1767225600,
      "shown":{"url":"https://anna:secret@nas.local/dav","user":"anna","password":"secret","accessToken":"abc"},"encryption":{"names":"standard"}},
      {"id":"\(Self.account)","provider":"webdav","name":"Twice"},{"provider":"sftp","name":"no id"}],
      "problem":"The saved connections can’t be opened"}
      """)
    let cloud = try RemoteStates.cloud(state)
    let account = try #require(cloud.accounts.first)
    #expect(cloud.accounts.count == 1)
    #expect(account.provider == "webdav" && account.name == "NAS" && account.isEncrypted)
    #expect(account.shown["password"] == nil && account.shown["accessToken"] == nil)
    // An address keeps its user, never its password.
    #expect(account.shown["url"] == "https://anna@nas.local/dav")
    #expect(account.shown["user"] == "anna")
    #expect(cloud.problem == "The saved connections can’t be opened")
    #expect(cloud.unreadable == 2)
  }

  // MARK: The whole server

  @Test func whatTheSettingsPagesShow() throws {
    let statistics = try Self.parse(
      """
      {"portMapping":{"phase":"open","protocol":"natPMP","routerAddress":"192.168.1.1","outsideAddress":"198.51.100.7","outsidePort":51413,
      "localPort":51413,"hasTCP":true,"hasUDP":true,"renewsAt":1767229200,"summary":"Open"},
      "utp":{"isOn":true,"connections":12,"holdsBackTCP":true},"holepunch":{"isOn":true,"connected":2,"introduced":5},
      "blocklist":{"lists":[{"id":"00000000-0000-4000-8000-0000000000E1","entries":1000,"updated":1767225600,"isUpdating":false},{"id":"no"}],
      "ipv4Ranges":900,"ipv6Ranges":100,"bans":3,"bansRevision":2},
      "route":{"acceptsIncoming":false,"problems":[{"kind":"outgoingPeers","transport":"tcp","message":"The VPN is down","isWaiting":true},
      {"kind":"teleportation","transport":"tcp","message":"From a newer version"}]},
      "reachability":{"verdict":"good","summary":"Others can reach it","outsideIPv4":"198.51.100.7",
      "lines":[{"topic":"port","verdict":"good","value":"51413","reason":"Open on the router"},{"topic":"warp","verdict":"good","reason":"?"}]}}
      """)
    let s = try RemoteDecoding.statistics(statistics)
    #expect(s.portMapping.phase == .open && s.portMapping.method == .natPMP && s.portMapping.outsidePort == 51413 && s.portMapping.outsideAddress == "198.51.100.7")
    #expect(s.portMapping.hasTCP && s.portMapping.hasUDP && s.portMapping.renewsAt == Date(timeIntervalSince1970: 1_767_229_200))
    #expect(s.utp.isOn && s.utp.connections == 12 && s.utp.holdsBackTCP)
    #expect(s.holepunch.connected == 2 && s.holepunch.introduced == 5)
    #expect(s.blocklist.lists.map(\.entries) == [1000] && s.blocklist.ipv4Ranges == 900 && s.blocklist.bans == 3)
    #expect(!s.route.acceptsIncoming && s.route.problems.map(\.message) == ["The VPN is down"])
    #expect(s.reachability.verdict == .good && s.reachability.lines.map(\.topic) == [.port] && s.reachability.summary == "Others can reach it")
    // The check runs on the server: this device doesn't offer to run it.
    #expect(!s.reachability.check.canRun)
  }

  @Test func partsThatCantBeReadStayAsTheEngineStarts() throws {
    let s = try RemoteDecoding.statistics(try Self.parse(#"{"portMapping":{"phase":7},"blocklist":"many","reachability":[]}"#))
    #expect(s.portMapping == PortMappingStatus())
    #expect(s.blocklist == BlocklistStatus())
    #expect(s.reachability == Reachability())
  }

  @Test func aServersCheckFromOutsideIsReadSoThatItCanBeStartedThere() throws {
    let s = try RemoteDecoding.statistics(
      try Self.parse(
        #"{"reachability":{"verdict":"good","lines":[],"check":{"isAvailable":true,"isRunning":false,"finishedAt":1767229200,"results":[{"family":"ipv4","tcp":"reached","date":1767229200},{"family":"ipx","date":1}]}}}"#
      ))
    #expect(s.reachability.check.canRun && s.reachability.check.finishedAt == Date(timeIntervalSince1970: 1_767_229_200))
    #expect(s.reachability.check.results.map(\.family) == [.ipv4] && s.reachability.check.results.first?.tcp == .reached)
    // A check that can't be read is left to the server, and takes nothing else with it.
    let damaged = try RemoteDecoding.statistics(try Self.parse(#"{"reachability":{"verdict":"good","lines":[],"check":{"isAvailable":"yes"}}}"#))
    #expect(!damaged.reachability.check.canRun && damaged.reachability.verdict == .good)
  }

  // MARK: Settings

  @Test func settingsThatStayOnThisDevice() {
    for key in ["appearance", "locksApp", "notifyOnCompletion", "keepAwake", "showAddOptions", "includesInDeviceBackups", "keepsWorkingInBackground"] {
      #expect(!RemoteSettings.isServers(key), "\(key)")
    }
    // What governs the server's transfers and library is the server's while it's shown.
    for key in [
      "listenPort", "downloadLimit", "dhtEnabled", "categories", "trackers", "blocklists", "disk", "cloudTransfers", "downloadFolderPath", "queue", "route",
      "watchedFolders", "backsUpAutomatically", "backupInterval", "backupCopies", "backupFolderPath", "scheduleEnabled",
    ] {
      #expect(RemoteSettings.isServers(key), "\(key)")
    }
    let sent: [String: JSONValue] = ["listenPort": 51413, "appearance": "dark", "dhtEnabled": true]
    #expect(RemoteSettings.servers(sent) == ["listenPort": 51413, "dhtEnabled": true])
  }

  @Test func onlyWhatChangedGoesToTheServer() {
    let old: [String: JSONValue] = ["listenPort": 51413, "dhtEnabled": true, "downloadLimit": 5000]
    let new: [String: JSONValue] = ["listenPort": 51414, "dhtEnabled": true, "downloadLimit": 5000, "appearance": "dark", "maxConnections": 400]
    // This device's own never leave it; a setting the server didn't have yet goes too.
    #expect(RemoteSettings.changes(from: old, to: new) == ["listenPort": 51414, "maxConnections": 400])
    #expect(RemoteSettings.changes(from: old, to: old).isEmpty)
  }
}
