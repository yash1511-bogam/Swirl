import Foundation
import Testing

@testable import RemoteKit

/// The server's own pages from afar: what each method needs, the folders in their arguments, what no right allows, and what
/// the server says about itself (Rights.swift, FromAfar.swift).
@Suite("The server's own pages from afar", .timeLimit(.minutes(1)))
struct ServerPagesRightsTests {
  private func failure(_ connection: RemoteConnection, _ method: String, _ arguments: JSONValue = [:]) async -> RemoteError? {
    do {
      _ = try await connection.call(method, arguments)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  /// A folder the server allows and one beside it, which it doesn't.
  private func folders() throws -> (root: URL, allowed: URL, outside: URL) {
    let root = URL.temporaryDirectory.appending(path: "ServerPagesRightsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let allowed = root.appending(path: "Downloads", directoryHint: .isDirectory), outside = root.appending(path: "Private", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: allowed, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    return (root, allowed, outside)
  }

  @Test func eachRightDoesItsPart() {
    for method in ["queue.timeline", "history.get", "ban.list", "trackers.extraList", "backup.state", "backup.health", "diagnostics.report"] {
      #expect(RemoteMethods.all[method]?.right == .look, "\(method)")
    }
    for method in ["ban.add", "blocklist.update", "trackers.updateExtraList"] { #expect(RemoteMethods.all[method]?.right == .control, "\(method)") }
    for method in [
      "route.setProxy", "route.useInterface", "route.pickVPN", "route.addException", "route.test", "route.stopTest", "blocklist.add", "blocklist.import",
      "blocklist.remove", "blocklist.setEnabled", "ban.lift", "ban.liftAll", "trackers.replace", "history.delete", "mobileData.reset", "portMapping.retry",
      "reachability.check", "backup.create", "backup.open", "backup.restore", "backup.close", "backup.cancel", "backup.makeCopy", "backup.setPassword",
      "backup.export", "backup.repair", "import.detect", "import.scan", "import.preview", "import.makeCategories", "import.run", "import.close",
    ] {
      #expect(RemoteMethods.all[method]?.right == .manage, "\(method)")
    }
    // What Android measures and reads of its own device, the password of its own relay, and a file in the server's cache.
    for method in [
      "conditions.report", "route.networks", "route.relay", "watch.plan", "watch.take", "watch.done", "watch.report", "history.export", "backup.platform",
    ] {
      #expect(RemoteMethods.all[method] == nil, "\(method)")
    }
    // Another address for the extra trackers is one for the server to visit.
    let extra = RemoteMethods.all["trackers.updateExtraList"]
    #expect(extra?.needs([:]) == .control)
    #expect(extra?.needs(["address": "http://192.168.1.1/list.txt"]) == .manage)
    #expect(RemoteMethods.confined == ["backup.restore", "import.preview", "import.run"])
  }

  @Test func aDeviceThatOnlyLooksCantChangeTimePlans() async throws {
    let rig = Rig()
    let (look, _) = try await rig.connect(.look)
    let plans: JSONValue = ["queue": ["plans": [["id": "p", "name": "Nights", "days": [1, 2, 3], "start": 1_320, "end": 360]]]]
    let changing = await failure(look, "settings.set", plans)
    #expect(changing == .forbidden)
    for method in ["route.setProxy", "backup.makeCopy", "ban.add", "ban.lift", "history.delete", "mobileData.reset"] {
      let refused = await failure(look, method, ["host": "203.0.113.9"])
      #expect(refused == .forbidden, "\(method)")
    }
    // What the plans do over a week is only looked at.
    _ = try await look.call("queue.timeline", ["from": 0, "to": 604_800])
    #expect(rig.dispatch.count("queue.timeline") == 1)
    #expect(rig.dispatch.count("settings.set") == 0)
    let (manage, _) = try await rig.connect(.manage)
    _ = try await manage.call("settings.set", plans)
    #expect(rig.dispatch.count("settings.set") == 1)
  }

  @Test func pathsOutsideTheAllowedFoldersAreRefused() async throws {
    let (root, allowed, outside) = try folders()
    defer { try? FileManager.default.removeItem(at: root) }
    let rig = Rig(folders: [allowed.path])
    let (manage, _) = try await rig.connect(.manage)
    let away = JSONValue.string(outside.appending(path: "Swirl.swirlbackup").path), folder = JSONValue.string(outside.path)
    let sneaking: [(String, JSONValue)] = [
      ("backup.create", ["path": away, "password": "correct horse"]), ("backup.open", ["path": away]),
      ("backup.restore", ["token": "t", "folders": [["from": "D:\\Films", "to": folder]]]), ("backup.restore", ["token": "t", "fallbackFolder": folder]),
      ("backup.export", ["folder": folder]), ("backup.repair", ["torrentFolders": [folder], "dataFolders": []]), ("import.detect", ["folder": folder]),
      ("import.scan", ["client": "qBittorrent", "folder": folder]), ("import.run", ["token": "t", "folders": [["from": "/mnt/media", "to": folder]]]),
      ("blocklist.import", ["path": away]),
      // The way out through ".." is closed as well.
      ("backup.open", ["path": .string(allowed.path + "/../Private/Swirl.swirlbackup")]),
    ]
    for (method, arguments) in sneaking {
      let refused = await failure(manage, method, arguments)
      #expect(refused == .forbiddenFolder, "\(method) \(arguments)")
    }
    for method in ["backup.create", "backup.open", "backup.restore", "backup.export", "backup.repair", "import.detect", "import.scan", "import.run", "blocklist.import"] {
      #expect(rig.dispatch.count(method) == 0, "\(method)")
    }
    // Inside them, the engine gets the path as it was checked.
    let inside = allowed.appending(path: "Swirl.swirlbackup").path
    _ = try await manage.call("backup.create", ["path": .string(inside), "password": "correct horse"])
    #expect(rig.dispatch.arguments("backup.create").first?["path"]?.stringValue == FolderRule.resolve(inside))
  }

  @Test func restoringNeedsTheRightToManageAndKeepsToTheAllowedFolders() async throws {
    let (root, allowed, _) = try folders()
    defer { try? FileManager.default.removeItem(at: root) }
    let rig = Rig(folders: [allowed.path])
    let (control, _) = try await rig.connect(.control)
    for method in ["backup.open", "backup.restore", "import.scan", "import.run"] {
      let refused = await failure(control, method, ["token": "t"])
      #expect(refused == .forbidden, "\(method)")
    }
    #expect(rig.dispatch.count("backup.restore") == 0)
    let (manage, _) = try await rig.connect(.manage)
    // Whatever a device says about the folders, the engine gets the server's own list.
    _ = try await manage.call("backup.restore", ["token": "t", RemoteMethods.allowedFolders: ["/"]])
    let passed = try #require(rig.dispatch.arguments("backup.restore").last)
    let resolved = try #require(FolderRule.resolve(allowed.path))
    #expect(passed[RemoteMethods.allowedFolders] == .array([.string(resolved)]))
    _ = try await manage.call("import.run", ["token": "t"])
    #expect(rig.dispatch.arguments("import.run").last?[RemoteMethods.allowedFolders]?.arrayValue?.count == 1)
    // Other methods never get it, also when a device sends it.
    _ = try await manage.call("backup.makeCopy", [RemoteMethods.allowedFolders: ["/"]])
    #expect(rig.dispatch.arguments("backup.makeCopy").last?[RemoteMethods.allowedFolders] == nil)
  }

  @Test func aBackupFromAfarIsAlwaysEncrypted() async throws {
    let (root, allowed, _) = try folders()
    defer { try? FileManager.default.removeItem(at: root) }
    let rig = Rig(folders: [allowed.path])
    let (manage, _) = try await rig.connect(.manage)
    let file = JSONValue.string(allowed.appending(path: "Swirl.swirlbackup").path)
    let plain: [JSONValue] = [["path": file], ["path": file, "password": ""], ["path": file, "password": false]]
    for arguments in plain {
      let refused = await failure(manage, "backup.create", arguments)
      #expect(refused == .invalidArgument("password"), "\(arguments)")
    }
    #expect(rig.dispatch.count("backup.create") == 0)
    _ = try await manage.call("backup.create", ["path": file, "password": "correct horse"])
    #expect(rig.dispatch.count("backup.create") == 1)
  }

  @Test func diagnosticsComeBackWithoutAddresses() async throws {
    let rig = Rig()
    let (look, _) = try await rig.connect(.look)
    let report = try await look.call("diagnostics.report", ["app": "Swirl 1.0", "system": "iOS 26.1", "device": "iPhone"])
    let text = try #require(report["text"]?.stringValue)
    for leak in ["192.168.1.5", "fe80::1", "example.org", "anna", "/Users"] { #expect(!text.contains(leak), "\(leak)") }
    #expect(text.contains("at 12:30:45"))
    #expect(text.contains("[address]") && text.contains("[path]"))
    // The report is the server's own: what the device says about itself doesn't reach the engine.
    let passed = try #require(rig.dispatch.arguments("diagnostics.report").last)
    #expect(passed == [:])
  }

  @Test func takesOutAddressesAndPathsButNotTimesOrNumbers() {
    #expect(Redaction.withoutAddresses("peer=192.168.1.5:6881 seen") == "peer=[address] seen")
    #expect(Redaction.withoutAddresses("::1 and ::ffff:10.0.0.1") == "[address] and [address]")
    #expect(Redaction.withoutAddresses("(see ftp://nas/x)") == "(see [address])")
    #expect(Redaction.withoutAddresses("D:\\Films and ~/Films") == "[path] and [path]")
    let plain = "Budget: 12.0 MB of 512.0 MB, 1h 5m, 2026-03-29T12:30:45Z, v1.4.2"
    #expect(Redaction.withoutAddresses(plain) == plain)
    // Long and odd input is read to its end, and whitespace stays where it was.
    let tail = "\n\t" + String(repeating: "9", count: 5_000)
    #expect(Redaction.withoutAddresses(String(repeating: "a:b.", count: 10_000) + tail) == Redaction.addressMark + "." + tail)
    #expect(Redaction.withoutAddresses("") == "")
    #expect(Redaction.withoutAddresses("@ @@ :: /") == "@ @@ [address] /")
  }

  @Test func thePagesStatesTravelWithoutPasswords() {
    for topic in ["route", "backups", "watchedFolders"] { #expect(RemoteTopics.states[topic] != nil, "\(topic)") }
    let route = Redaction.scrub(["hasPassword": true, "passwordProblem": false, "savedLogin": true, "loginUnreadable": false, "isTesting": false])
    // Flags only say whether a password is saved, and travel under both names.
    #expect(route["hasPassword"] == true && route["passwordProblem"] == false)
    #expect(route["savedLogin"] == true && route["loginUnreadable"] == false)
    let backups = Redaction.scrub(["hasAutomaticPassword": true, "automaticCopiesEncrypted": true])
    #expect(backups["hasAutomaticPassword"] == true && backups["automaticCopiesEncrypted"] == true)
  }
}
