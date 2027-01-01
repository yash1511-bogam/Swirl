import Foundation
import NetworkRoute
import RemoteKit
import Testing
import TorrentEngine
@testable import Swirl

/// A shown server's own pages (ServerMirror+Pages.swift) and whose settings are whose while it's shown (AppSettings+Server.swift):
/// what each call sends, and that this device's own queue, route, watched folders and backups never go into the server's copy,
/// nor come back from it.
@MainActor
@Suite struct ServerPagesTests {
  private func settings(_ name: String) throws -> AppSettings {
    let suite = "ServerPagesTests.\(name)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    return AppSettings(defaults: defaults)
  }

  // MARK: Settings

  @Test func theServersPagesStayApartFromThisDevicesOwn() throws {
    let device = try settings("device"), server = try settings("server")
    device.queue.plans = [TimePlan(days: [2], start: 60, end: 120, action: .pause)]
    device.watchedFolders.folders = [WatchedFolder(name: "Watch", path: "/Users/anna/Watch")]
    device.backupFolderPath = "/Users/anna/Backups"
    device.route.everything = .vpn
    var queue = QueueRules()
    queue.plans = [TimePlan(days: [7], start: 0, end: 60, action: .alternativeSpeeds)]
    let folders = WatchedFolderSettings(folders: [WatchedFolder(name: "Inbox", path: "/srv/inbox")])
    server.take(server: [
      "queue": try #require(ServerMirror.json(queue)), "watchedFolders": try #require(ServerMirror.json(folders)), "backupFolderPath": "/srv/backups",
      "backsUpAutomatically": true, "backupInterval": 3, "backupCopies": 4,
    ])
    // Both ways, as the mirror copies this device's own settings.
    server.copyDeviceSettings(from: device)
    device.copyDeviceSettings(from: server)
    #expect(device.queue.plans.map(\.action) == [.pause])
    #expect(device.watchedFolders.folders.map(\.path) == ["/Users/anna/Watch"])
    #expect(device.backupFolderPath == "/Users/anna/Backups")
    #expect(device.route.everything == .vpn)
    #expect(server.queue.plans.map(\.action) == [.alternativeSpeeds])
    #expect(server.watchedFolders.folders.map(\.path) == ["/srv/inbox"])
    #expect(server.backupFolderPath == "/srv/backups")
    #expect(server.backsUpAutomatically)
    #expect(server.backupInterval == 3)
    #expect(server.backupCopies == 4)
    #expect(server.route.everything == .direct)
  }

  @Test func theServersPagesGoBackAsItSentThem() throws {
    let server = try settings("sent")
    var queue = QueueRules()
    queue.conditions.onlyWhileCharging = true
    let sent = try #require(ServerMirror.json(queue))
    server.take(server: ["queue": sent, "backupFolderPath": "/srv/backups"])
    let values = server.serverValues()
    // Nothing changed, so nothing would be sent.
    #expect(JSONValue.same(values["queue"], sent))
    #expect(values["backupFolderPath"] == "/srv/backups")
    for name in ["route", "watchedFolders", "backsUpAutomatically", "backupInterval", "backupCopies"] { #expect(values[name] != nil, "\(name)") }
    // This device's own never go.
    for name in ["appearance", "keepAwake", "includesInDeviceBackups"] { #expect(values[name] == nil, "\(name)") }
  }

  // MARK: Calls

  @Test func aBackupFromAfarHasItsPasswordAndAFileName() {
    let date = Date(timeIntervalSince1970: 1_798_598_400)
    let arguments = ServerMirrorPages.backupArguments(folder: "/srv/backups/", password: "correct horse", date: date)
    #expect(arguments["password"] == "correct horse")
    let path = arguments["path"]?.stringValue ?? ""
    #expect(path.hasPrefix("/srv/backups/Swirl Backup "))
    #expect(path.hasSuffix(".swirlbackup"))
    #expect(ServerMirrorPages.backupArguments(folder: "/", password: "p", date: date)["path"]?.stringValue?.hasPrefix("/Swirl Backup ") == true)
  }

  @Test func anAutomaticCopyOpensByItsName() {
    #expect(ServerMirrorPages.openArguments(path: "/srv/x.swirlbackup", copy: "Swirl Automatic Backup 1.swirlbackup", password: "") == ["copy": "Swirl Automatic Backup 1.swirlbackup"])
    #expect(ServerMirrorPages.openArguments(path: "/srv/x.swirlbackup", copy: nil, password: "secret") == ["path": "/srv/x.swirlbackup", "password": "secret"])
  }

  @Test func aRestoreSendsWhatsChosenAndLeavesOutAnEmptyFolder() {
    var choice = ServerMirrorPages.RestoreChoice()
    choice.settings = false
    choice.folders = [.init(from: "/Users/anna/Downloads", to: "/srv/downloads"), .init(from: "/Volumes/Films", to: " ")]
    choice.fallbackFolder = "  "
    let arguments = ServerMirrorPages.restoreArguments(token: "T", choice)
    #expect(arguments["token"] == "T")
    #expect(arguments["transfers"] == true)
    #expect(arguments["settings"] == false)
    #expect(arguments["check"] == "quick")
    #expect(arguments["folders"] == [["from": "/Users/anna/Downloads", "to": "/srv/downloads"]])
    // The server takes "" for a folder, so none is sent.
    #expect(arguments["fallbackFolder"] == nil)
  }

  @Test func anImportSendsItsChoices() {
    var choice = ServerMirrorPages.ImportChoice()
    choice.categories = ["Linux": "category-1"]
    choice.keepsStates = true
    choice.checksEverything = true
    choice.fallbackFolder = "/srv/downloads"
    let arguments = ServerMirrorPages.importArguments(token: "T", choice)
    #expect(arguments["categories"] == ["Linux": "category-1"])
    #expect(arguments["categoriesBecomeLabels"] == true)
    #expect(arguments["keepsStates"] == true)
    #expect(arguments["check"] == "full")
    #expect(arguments["fallbackFolder"] == "/srv/downloads")
    #expect(arguments["folders"] == [])
  }

  @Test func theProxyNeverCarriesItsPassword() throws {
    let proxy = ProxyServer(kind: .socks5, host: "proxy.example", port: 1080, username: "anna", password: "secret")
    let arguments = try ServerMirrorPages.proxyArguments(proxy, password: nil)
    #expect(arguments["proxy"]?["host"] == "proxy.example")
    #expect(arguments["proxy"]?["password"] == nil)
    // No new password keeps the saved one there; an empty one removes it.
    #expect(arguments["password"] == nil)
    #expect(try ServerMirrorPages.proxyArguments(proxy, password: "")["password"] == "")
    #expect(try ServerMirrorPages.proxyArguments(nil, password: nil).isEmpty)
  }

  @Test func onlyWholePathsAreFoldersThere() {
    #expect(ServerMirrorPages.serverPath(" /srv/downloads/ ") == "/srv/downloads")
    #expect(ServerMirrorPages.serverPath("/") == "/")
    #expect(ServerMirrorPages.serverPath("Downloads") == nil)
    #expect(ServerMirrorPages.serverPath("/srv/a\nb") == nil)
  }

  @Test func aRepairNamesOnlyWholePathsThere() {
    // An empty field names none, so the repair uses only what the server keeps itself.
    #expect(ServerMirrorPages.repairArguments(torrentFolders: [""], dataFolders: []) == ["torrentFolders": [], "dataFolders": []])
    let arguments = ServerMirrorPages.repairArguments(torrentFolders: [" /srv/torrents/ ", "/srv/torrents", "torrents", "/srv/a\nb"], dataFolders: ["/srv/films"])
    #expect(arguments["torrentFolders"] == ["/srv/torrents"])
    #expect(arguments["dataFolders"] == ["/srv/films"])
    let many = (0..<30).map { "/srv/\($0)" }
    #expect(ServerMirrorPages.repairArguments(torrentFolders: many, dataFolders: [])["torrentFolders"]?.arrayValue?.count == ServerMirrorPages.mostRepairFolders)
  }

  @Test func theServersEstimateForSeedingFromTheCloudIsReadStrictly() {
    let estimate = ServerMirror.estimate(in: ["transfers": 3, "size": 4_000_000_000, "reading": 9_000_000_000, "monthAtUploadLimit": 2_592_000_000_000])
    #expect(estimate == CloudSeedingEstimate(transfers: 3, size: 4_000_000_000, reading: 9_000_000_000, monthAtUploadLimit: 2_592_000_000_000))
    // Without an upload limit there's no most for a month, and what isn't a count isn't believed.
    #expect(ServerMirror.estimate(in: ["transfers": 0, "size": 0, "reading": 0]) == CloudSeedingEstimate())
    #expect(ServerMirror.estimate(in: ["transfers": -1, "size": 0, "reading": 0]) == nil)
    #expect(ServerMirror.estimate(in: ["transfers": "3", "size": 0, "reading": 0]) == nil)
    #expect(ServerMirror.estimate(in: ["transfers": 1, "size": 10]) == nil)
    #expect(ServerMirror.estimate(in: "estimate") == nil)
  }

  @Test func theServersListOfExtraTrackersIsReadStrictly() {
    let list = TorrentStore.extraTrackers(in: [
      "address": "https://example.org/trackers.txt", "trackers": ["udp://tracker.example.org:1337/announce", "not a tracker", 3], "updated": 1_798_598_400,
      "tried": 1e300, "problem": "It\ncouldn’t be read",
    ])
    #expect(list?.address == "https://example.org/trackers.txt")
    #expect(list?.trackers == ["udp://tracker.example.org:1337/announce"])
    #expect(list?.updated == Date(timeIntervalSince1970: 1_798_598_400))
    // No list was loaded in a year that far away.
    #expect(list?.tried == nil)
    #expect(list?.problem == "It couldn’t be read")
    #expect(TorrentStore.extraTrackers(in: ["address": "", "trackers": []]) == ExtraTrackerList())
    #expect(TorrentStore.extraTrackers(in: ["address": ""]) == nil)
    let many = JSONValue.array(Array(repeating: "udp://tracker.example.org:1337/announce", count: TrackerSettings.limit + 1))
    #expect(TorrentStore.extraTrackers(in: ["address": "", "trackers": many]) == nil)
  }

  @Test func onlyANewAddressOfTheListIsNamed() {
    // Naming one needs the right to manage there; loading the server's own list again doesn't.
    #expect(TorrentStore.extraTrackerArguments(nil) == [:])
    #expect(TorrentStore.extraTrackerArguments("https://example.org/trackers.txt") == ["address": "https://example.org/trackers.txt"])
  }

  @Test func theTemporarySpaceThereIsReadStrictly() {
    // The server's words are left out: this device says it in its own, naming the server.
    let space = ServerAddDraft.temporarySpace(in: ["needed": 536_870_912, "available": 100_000_000, "note": "Words of the server"])
    #expect(space == TemporarySpace(needed: 536_870_912, available: 100_000_000))
    #expect(space?.isEnough == false)
    // Pieces that fit in memory there need nothing, and a free space that isn't a count isn't known.
    #expect(ServerAddDraft.temporarySpace(in: ["needed": 0]) == nil)
    #expect(ServerAddDraft.temporarySpace(in: ["needed": "512 MB"]) == nil)
    #expect(ServerAddDraft.temporarySpace(in: ["needed": 1_000, "available": -5]) == TemporarySpace(needed: 1_000, available: nil))
    #expect(ServerAddDraft.temporarySpace(in: nil) == nil)
  }
}
