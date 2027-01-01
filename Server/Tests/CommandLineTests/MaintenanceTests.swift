import Foundation
import RemoteKit
import Testing

@testable import SwirlCLI

/// `swirl backup`, `swirl import` and `swirl proxy-password` (Maintenance.swift): their words, the paths they send, and what they show.
@Suite("Backups, moving in and the proxy's password on the command line", .timeLimit(.minutes(1)))
struct MaintenanceTests {
  @Test("Their commands with their options")
  func commands() throws {
    #expect(try Invocation.parse(["backup"]).command == .backups)
    #expect(try Invocation.parse(["backup", "list", "--json"]).command == .backups)
    #expect(try Invocation.parse(["backup", "create", "/srv/a.swirlbackup", "--encrypt"]).command == .backup(file: "/srv/a.swirlbackup", encrypted: true, fromInput: false))
    #expect(try Invocation.parse(["backup", "create", "a", "--stdin"]).command == .backup(file: "a", encrypted: true, fromInput: true))
    let restore = try Invocation.parse([
      "backup", "restore", "latest", "--only", "transfers, feeds", "--map", "D:\\Films=/srv/films", "--map=/mnt/a=/srv/a", "--fallback", "/srv/dl", "--replace",
      "--check", "full",
    ])
    let folders = [FolderPair(from: "D:\\Films", to: "/srv/films"), FolderPair(from: "/mnt/a", to: "/srv/a")]
    #expect(
      restore.command
        == .restore(RestoreRequest(file: "latest", parts: ["transfers", "feeds"], folders: folders, fallback: "/srv/dl", replaces: true, fullCheck: true)))
    #expect(try Invocation.parse(["backup", "restore", "/srv/x.swirlbackup"]).command == .restore(RestoreRequest(file: "/srv/x.swirlbackup")))
    let move = try Invocation.parse(["import", "/var/lib/qbittorrent", "--client", "qBittorrent", "--keep-states", "--dry-run", "--server", "nas"])
    #expect(move.server == "nas")
    #expect(move.command == .importFrom(ImportRequest(folder: "/var/lib/qbittorrent", client: "qBittorrent", keepsStates: true, dryRun: true)))
    #expect(try Invocation.parse(["import", "/a", "--client", "utorrent"]).command == .importFrom(ImportRequest(folder: "/a", client: "uTorrent")))
    #expect(try Invocation.parse(["proxy-password", "--stdin"]).command == .proxyPassword(clear: false, fromInput: true))
    #expect(try Invocation.parse(["proxy-password", "--clear"]).command == .proxyPassword(clear: true, fromInput: false))
  }

  @Test("Mistakes say what's wrong, and never take a password as an argument")
  func mistakes() {
    let wrong: [[String]] = [
      ["backup", "restore"], ["backup", "restore", "x", "--only", "everything"], ["backup", "restore", "x", "--only", ""],
      ["backup", "restore", "x", "--map", "nothing"], ["backup", "restore", "x", "--map", "=/srv"], ["backup", "restore", "x", "--map", "D:\\="],
      ["backup", "restore", "x", "--check", "slow"], ["backup", "create"], ["backup", "frob"], ["backup", "list", "extra"], ["import"],
      ["import", "/a", "/b"], ["import", "/a", "--client", "rtorrent"], ["proxy-password", "--clear", "--stdin"], ["proxy-password", "hunter2"],
      ["proxy-password", "--password", "hunter2"],
    ]
    for arguments in wrong { #expect(throws: UsageError.self, "\(arguments)") { try Invocation.parse(arguments) } }
  }

  @Test("Paths are whole paths on the server")
  func paths() throws {
    let here = Invocation(command: .backups)
    #expect(try SwirlCommandLine.serverPath("/srv/../srv/dl/a.swirlbackup", here) == "/srv/dl/a.swirlbackup")
    let relative = try SwirlCommandLine.serverPath("a.swirlbackup", here)
    #expect(relative.hasPrefix("/") && relative.hasSuffix("/a.swirlbackup"))
    // A paired server doesn't know this terminal's folder.
    var paired = Invocation(command: .backups)
    paired.server = "nas"
    #expect(throws: Failure.self) { try SwirlCommandLine.serverPath("a.swirlbackup", paired) }
    #expect(throws: Failure.self) { try SwirlCommandLine.serverPath("", here) }
    #expect(throws: Failure.self) { try SwirlCommandLine.serverPath("/srv/a\u{0}b", here) }
  }

  @Test("The person's folders come first, then the server's suggestions for the others")
  func folders() throws {
    let suggested: JSONValue = [
      ["from": "D:\\Films", "to": "/srv/dl/Films"], ["from": "/home/anna/TV", "to": "/srv/dl/TV"], ["from": "/srv/dl", "to": "/srv/dl"], ["from": 3],
    ]
    let folders = try SwirlCommandLine.folders([FolderPair(from: "D:\\Films", to: "/srv/films")], suggested: suggested, Invocation(command: .backups))
    let expected: JSONValue = [["from": "D:\\Films", "to": "/srv/films"], ["from": "/home/anna/TV", "to": "/srv/dl/TV"]]
    #expect(folders == expected)
    #expect(try SwirlCommandLine.folders([], suggested: nil, Invocation(command: .backups)) == [])
  }

  @Test("What a restore or an import did, with at most 20 problems")
  func reports() {
    let problems = JSONValue.array((1...25).map { .string("Problem \($0)") })
    let lines = SwirlCommandLine.reportLines(["added": 3, "alreadyHere": 1, "withoutFiles": 2, "problems": problems])
    #expect(lines.first == "Transfers: 3 added, 0 replaced, 1 here already, 2 without their files, 0 being checked")
    #expect(lines.count == 22)
    #expect(lines.last == "  … and 5 more")
    #expect(SwirlCommandLine.reportLines([:]) == ["Transfers: 0 added, 0 replaced, 0 here already, 0 without their files, 0 being checked"])
  }

  @Test("After a restore the server starts its engine again, or says why the settings and feeds wait for its next start")
  func restarts() {
    let now = SwirlCommandLine.restartLines(["needsRestart": false, "restarts": true], onServer: true)
    #expect(now.count == 1 && now[0].hasPrefix("The server starts its engine again now"))
    let busy = SwirlCommandLine.restartLines(["needsRestart": true, "restarts": false, "restartLater": "busy"], onServer: true)
    #expect(busy.count == 2 && busy[1].contains("systemctl restart swirl"))
    // From another computer there's nothing to type for it, and a server from before only says that they wait.
    let older = SwirlCommandLine.restartLines(["needsRestart": true], onServer: false)
    #expect(older == ["The settings and feeds come back when Swirl starts again on the server."])
    #expect(SwirlCommandLine.restartLines(["added": 2], onServer: true).isEmpty)
  }

  @Test("The server's own code of a refusal is kept, such as a backup that needs its password")
  func reasons() {
    #expect(Failure(answer: ["message": "This backup is encrypted.", "code": "needsPassword"]).reason == "needsPassword")
    #expect(Failure(RemoteError.failed(RemoteFailure(code: "wrongPassword", message: "Wrong."))).reason == "wrongPassword")
    #expect(Failure.refused("No.").reason == nil)
  }

  @Test("Help and completions know them")
  func helpAndCompletions() {
    for command in ["backup", "import", "proxy-password"] {
      #expect(Invocation.commands.contains(command))
      #expect(Help.text(for: command) != Help.overview, "\(command)")
      #expect(Help.overview.contains(command))
    }
    let bash = Completions.script(for: "bash")
    for word in ["--keep-states", "--dry-run", "--encrypt", "restore", "qbittorrent"] { #expect(bash.contains(word), "\(word)") }
  }
}
