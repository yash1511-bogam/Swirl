import Foundation
import RemoteKit
import Testing
import TorrentEngine
@testable import RemoteModel

/// The server's own pages as a server sends them (Android/Bridge/Sources/SwirlBridge: Engine+Route.swift's `routeState`,
/// Engine+Backup.swift's `backupState` and answers, Engine+WatchedFolders.swift's `watchedState`, `ban.list`, `history.get` and
/// `diagnostics.report`), with damaged and hostile input next to the real thing.
@Suite struct ServerPagesTests {
  static func parse(_ text: String) throws -> JSONValue { try JSONValue(parsing: Data(text.utf8)) }

  static func array(_ count: Int, _ item: String) -> String { "[" + Array(repeating: item, count: count).joined(separator: ",") + "]" }

  // MARK: Route

  @Test func theRouteAsTheServerSendsIt() throws {
    let state = try Self.parse(
      """
      {"lines":[{"group":"transfers","name":"Transfers","summary":"Through the VPN","isWaiting":false,"isOff":false},{"name":"no group"}],
      "interfaces":[{"name":"eth0","title":"Ethernet (eth0)","isVPN":false,"network":7},{"name":"wg\\u00070","title":"bad"},{"name":""}],
      "candidates":[{"name":"wg0","title":"VPN (wg0)","isVPN":true}],"vpn":{"name":"wg0","title":"VPN (wg0)","isVPN":true},
      "savedLogin":true,"loginUnreadable":false,"isTesting":true,"proxyProblems":["No port",7],"outsideVPN":["DHT"],
      "waiting":"Waits for the VPN\\u0007","report":{"delay":42,"address":"[address]","udp":"Works","udpWorks":true},"fromTheFuture":{}}
      """)
    let route = try RemoteStates.route(state)
    #expect(route.lines.map(\.group) == ["transfers"])
    #expect(route.lines.first?.summary == "Through the VPN")
    // A name with a control character or none at all can't pick a network there.
    #expect(route.interfaces.map(\.name) == ["eth0"])
    #expect(route.unreadable == 3)
    #expect(route.candidates.map(\.isVPN) == [true])
    #expect(route.vpn?.name == "wg0")
    #expect(route.hasSavedLogin)
    #expect(!route.loginUnreadable)
    #expect(route.isTesting)
    #expect(route.proxyProblems == ["No port"])
    #expect(route.outsideVPN == ["DHT"])
    #expect(route.waiting == "Waits for the VPN")
    #expect(route.report == RemoteStates.Route.Report(delay: 42, address: "[address]", udp: "Works", udpWorks: true, problem: nil))
  }

  @Test func aDamagedRouteIsntRead() throws {
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.route(.array([])) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.route(try Self.parse(#"{"isTesting":"yes"}"#)) }
    // More lines than any server has.
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.route(try Self.parse(#"{"lines":\#(Self.array(65, "{}"))}"#)) }
    // A password that came all the same is never read: only whether one is saved.
    let route = try RemoteStates.route(try Self.parse(#"{"hasPassword":true,"password":"secret"}"#))
    #expect(!route.hasSavedLogin)
  }

  // MARK: Backups

  @Test func backupsWithTheirCopies() throws {
    let state = try Self.parse(
      """
      {"work":{"kind":"backup","stage":"writing","done":3,"total":10,"item":"Ubuntu"},
      "copies":[{"path":"/srv/swirl/Backups/Swirl Automatic Backup 2026-12-30 03-00-00.swirlbackup","date":1798598400,"size":2048},
      {"path":"/srv/swirl/Backups/..","date":1},{"path":"/x/y","size":-5},{"date":2}],
      "automaticProblem":"Disk full","waitsForRestart":true,"automaticCopiesEncrypted":true,"folder":"/srv/swirl/Backups"}
      """)
    let backups = try RemoteStates.backups(state)
    #expect(backups.work == RemoteStates.Backups.Work(kind: "backup", stage: "writing", done: 3, total: 10, item: "Ubuntu"))
    #expect(backups.copies.map(\.name) == ["Swirl Automatic Backup 2026-12-30 03-00-00.swirlbackup"])
    #expect(backups.copies.first?.size == 2048)
    // "..", one without a date and one without a path.
    #expect(backups.unreadable == 3)
    #expect(backups.automaticProblem == "Disk full")
    #expect(backups.waitsForRestart)
    #expect(backups.automaticCopiesEncrypted)
    #expect(backups.folder == "/srv/swirl/Backups")
  }

  @Test func damagedBackups() throws {
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.backups(try Self.parse(#"{"work":[]}"#)) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.backups(try Self.parse(#"{"copies":\#(Self.array(501, "{}"))}"#)) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.backups(try Self.parse(#"{"work":{"done":1}}"#)) }
    let negative = try RemoteStates.backups(try Self.parse(#"{"work":{"kind":"repair","done":-4,"total":-1}}"#))
    #expect(negative.work?.done == 0)
    #expect(negative.work?.total == 0)
  }

  // MARK: Watched folders

  @Test func whatTheWatchedFoldersDid() throws {
    let state = try Self.parse(
      """
      {"folders":{"A":{"lastLook":1798598400,"waiting":2,"added":5,"recent":["Ubuntu.torrent",3],"setAside":[{"name":"x.torrent","reason":"Not a torrent"},{"reason":"no name"}],
      "failures":["Couldn’t move"]},"B":{"problem":"Not there\\u0007"},"C":"damaged"},"addedFolder":"Added","notAddedFolder":"Not Added"}
      """)
    let watched = try RemoteStates.watchedFolders(state)
    let a = try #require(watched.folders["A"])
    #expect(a.lastLook == Date(timeIntervalSince1970: 1798598400))
    #expect(a.waiting == 2)
    #expect(a.added == 5)
    #expect(a.recent == ["Ubuntu.torrent"])
    #expect(a.setAside == [RemoteStates.WatchedFolderStatus.Aside(name: "x.torrent", reason: "Not a torrent")])
    #expect(a.failures == ["Couldn’t move"])
    #expect(watched.folders["B"]?.problem == "Not there")
    #expect(watched.folders["C"] == nil)
    #expect(watched.unreadable == 1)
    #expect(watched.addedFolder == "Added")
    #expect(watched.notAddedFolder == "Not Added")
  }

  @Test func tooManyWatchedFoldersArentRead() throws {
    let folders = (0...WatchedFolderSettings.maximumFolders * 4).map { "\"\($0)\":{}" }.joined(separator: ",")
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.watchedFolders(try Self.parse(#"{"folders":{\#(folders)}}"#)) }
  }

  // MARK: Bans, history and diagnostics

  @Test func bansKeepTheirAddressAsItCame() throws {
    let answer = try Self.parse(
      """
      {"bans":[{"address":"2001:db8::7","reason":"corruptData","reasonText":"In the server's words","started":1798598400,"ends":1798684800,"strikes":2,"context":"Ubuntu","isShared":false},
      {"address":"10.0.0.9","reason":"fromTheFuture"},{"address":"10.0.0.\\n9","reason":"byHand"},{"reason":"byHand"},{"address":"10.0.0.10","reason":"byHand","strikes":-3}]}
      """)
    let bans = try RemoteStates.bans(answer)
    #expect(bans.values.map(\.address) == ["2001:db8::7", "10.0.0.10"])
    #expect(bans.values.first?.reason == .corruptData)
    #expect(bans.values.first?.ends == Date(timeIntervalSince1970: 1798684800))
    #expect(bans.values.first?.strikes == 2)
    #expect(bans.values.last?.strikes == 0)
    #expect(bans.unreadable == 3)
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.bans(try Self.parse(#"{"bans":{}}"#)) }
  }

  @Test func historyWithoutWhatCantBeADay() throws {
    let answer = try Self.parse(
      """
      {"entries":[{"day":"2026-12-30","category":"films","tracker":"tracker.example","downloaded":100,"uploaded":-5,"finished":1},
      {"day":"yesterday","category":"","tracker":"","downloaded":1,"uploaded":1,"finished":0},{"day":"2026-12-31"}]}
      """)
    let history = try RemoteStates.history(answer)
    #expect(history.values == [HistoryEntry(day: "2026-12-30", category: "films", tracker: "tracker.example", downloaded: 100, uploaded: 0, finished: 1)])
    #expect(history.unreadable == 1)
  }

  @Test func theDiagnosticsReportWithoutAddresses() throws {
    let answer = try Self.parse(#"{"text":"Swirl Server 1.0\n\tpeer 192.168.1.5:6881 in /home/anna/Films\u0007\nmail anna@example.com"}"#)
    let report = try RemoteStates.diagnostics(answer)
    #expect(report == "Swirl Server 1.0\n\tpeer [address] in [path]\nmail [address]")
    let large = String(repeating: "a", count: RemoteStates.maximumReport + 1)
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.diagnostics(.object(["text": .string(large)])) }
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.diagnostics(.object(["text": .integer(1)])) }
  }

  // MARK: Backups and moving in

  @Test func aBackupsPreview() throws {
    let answer = try Self.parse(
      """
      {"token":"6F9619FF-8B86-D011-B42D-00C04FC964FF","about":{"created":1798598400,"system":"macOS 26.2","appVersion":"0.26","isEncrypted":true},
      "transfers":[{"id":"abc","name":"Ubuntu","size":100,"progress":1.5,"savePath":"/Users/anna/Downloads"},{"name":"no id"}],
      "folders":["/Users/anna/Downloads"],"suggestions":[{"from":"/Users/anna/Downloads","to":"/srv/downloads"},{"from":"/x"}],
      "connections":[{"id":"1","name":"NAS","provider":"webdav"}],"hasSettings":true,"categoryCount":2,"feedCount":3,"ruleCount":4,"hasFeedLogins":true}
      """)
    let preview = try RemoteStates.backupPreview(answer)
    #expect(preview.token == "6F9619FF-8B86-D011-B42D-00C04FC964FF")
    #expect(preview.isEncrypted)
    #expect(preview.transfers.map(\.id) == ["abc"])
    #expect(preview.transfers.first?.progress == 1)
    #expect(preview.suggestions == [RemoteStates.FolderPair(from: "/Users/anna/Downloads", to: "/srv/downloads")])
    #expect(preview.connections == 1)
    #expect(preview.unreadable == 2)
    // Without a token there's nothing to restore.
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.backupPreview(try Self.parse(#"{"token":"not one"}"#)) }
  }

  @Test func anotherAppsListAndWhatItBrings() throws {
    let scan = try RemoteStates.importScan(
      try Self.parse(
        """
        {"token":"6F9619FF-8B86-D011-B42D-00C04FC964FF","client":"transmission","folder":"/home/anna/.config/transmission",
        "transfers":[{"id":"t1","name":"Debian","folder":"/home/anna/Downloads","hasTorrent":true}],"problems":["One list couldn’t be read"],
        "categories":[{"name":"Linux","count":1},{"count":2}],"folders":["/home/anna/Downloads"],"suggestions":[]}
        """))
    #expect(scan.client == "transmission")
    #expect(scan.transfers.map(\.name) == ["Debian"])
    #expect(scan.categories.map(\.name) == ["Linux"])
    #expect(scan.unreadable == 1)
    let items = try RemoteStates.importPreview(
      try Self.parse(#"{"items":[{"id":"t1","name":"Debian","folder":"/srv/downloads","isAlreadyHere":false,"filesFound":true,"size":5,"progress":-1,"notes":["Checked quickly"]},{}]}"#))
    #expect(items.values.map(\.progress) == [0])
    #expect(items.unreadable == 1)
    let report = try RemoteStates.importReport(try Self.parse(#"{"added":3,"replaced":-1,"alreadyHere":1,"checking":2,"withoutFiles":0,"problems":["x"],"ids":[]}"#))
    #expect(report.added == 3)
    #expect(report.replaced == 0)
    #expect(report.problems == ["x"])
    #expect(try RemoteStates.detectedClient(try Self.parse(#"{"client":"deluge"}"#)) == .deluge)
    #expect(try RemoteStates.detectedClient(try Self.parse(#"{"client":"fromTheFuture"}"#)) == nil)
    #expect(try RemoteStates.detectedClient(try Self.parse("{}")) == nil)
  }

  @Test func whatRestoringExportingAndRepairingDid() throws {
    let restored = try RemoteStates.restoreSummary(try Self.parse(#"{"transfers":{"added":2},"connections":1,"needsRestart":true}"#))
    #expect(restored.transfers?.added == 2)
    #expect(restored.connections == 1)
    #expect(restored.needsRestart)
    let exported = try RemoteStates.exportMade(try Self.parse(#"{"folder":"/srv/export","torrentFiles":4,"linksOnly":1,"problems":[]}"#))
    #expect(exported == RemoteStates.ExportMade(folder: "/srv/export", torrentFiles: 4, linksOnly: 1, problems: []))
    let repaired = try RemoteStates.repairMade(try Self.parse(#"{"wasDamaged":true,"fromLibrary":5,"lost":1,"details":{"checking":2}}"#))
    #expect(repaired.wasDamaged)
    #expect(repaired.details.checking == 2)
    let made = try RemoteStates.backupMade(try Self.parse(#"{"path":"/srv/Swirl Backup 2026.swirlbackup","transfers":3,"isEncrypted":true,"bytes":10}"#))
    #expect(made.name == "Swirl Backup 2026.swirlbackup")
    #expect(try RemoteStates.isHealthy(try Self.parse(#"{"isHealthy":false}"#)) == false)
    #expect(throws: RemoteDecodingError.self) { try RemoteStates.isHealthy(try Self.parse("{}")) }
  }
}
