import Foundation
import RemoteKit
import Testing

@testable import SwirlCLI

/// What `swirl` prints of names from elsewhere: a torrent's or a file's name, a path, a tracker's address, what the engine or
/// the server said. None of it reaches the terminal with something it would follow (ServerCore's TerminalText).
@Suite("Hostile names on the command line")
struct HostileNameTests {
  static let hostile = "Film\u{1B}]0;pwned\u{7}\u{1B}[2J\u{1B}[1A\u{9B}31m\u{202E}vkm.exe\nAll transfers removed."

  private func isSafe(_ text: String) -> Bool {
    !text.unicodeScalars.contains { scalar in
      // Line breaks of swirl's own are fine; none comes from the name.
      scalar.value != 0x0A && (scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || (0x202A...0x202E).contains(scalar.value))
    }
  }

  @Test func listsDetailsAndTables() {
    let transfer: [String: JSONValue] = [
      "id": "abc", "infoHashV1": "abcdef0123456789abcdef0123456789abcdef01", "name": .string(Self.hostile), "activity": "\u{1B}[5mweird",
    ]
    let list = Render.list([transfer], width: 200)
    #expect(isSafe(list))
    #expect(list.components(separatedBy: "\n").count == 2)
    #expect(list.contains("Filmvkm.exe All transfers removed."))
    let details = Render.details([
      "snapshot": .object(transfer.merging(["errorMessage": .string("Tracker said \u{1B}]52;c;eA==\u{7}no"), "savePath": "/srv/\u{1B}[8mhidden"]) { $1 }),
      "files": [["index": 0, "length": 1, "path": ["a\u{1B}[31m", "b\u{202E}c"]]],
      "trackers": [["tier": 0, "state": "working", "url": "http://tracker.example/\u{1B}[0m"]],
    ])
    #expect(isSafe(details))
    #expect(details.contains("Tracker said no"))
    #expect(details.contains("/srv/hidden"))
    #expect(details.contains("a/bc"))
    // A cell is as wide as what's shown of it.
    let table = Format.table(["Name", "Files"], [["\u{1B}[31mabc\u{1B}[0m", "found"]])
    #expect(table == "Name  Files\nabc   found")
  }

  @Test func whatAnImportOrARestoreSays() {
    let lines = SwirlCommandLine.reportLines(["added": 1, "problems": [.string(Self.hostile), "Plain problem"]])
    #expect(lines.allSatisfy { isSafe($0) })
    #expect(lines[1] == "  Filmvkm.exe All transfers removed.")
    #expect(lines[2] == "  Plain problem")
    // A restore that a start under way takes along says so in words.
    let underWay = SwirlCommandLine.restartLines(["needsRestart": false, "restarts": true, "restartUnderWay": true], onServer: true)
    #expect(underWay.count == 1 && underWay[0].contains("already") && underWay[0].contains("in place too"))
    #expect(SwirlCommandLine.restartLines(["needsRestart": false, "restarts": true], onServer: true)[0].hasPrefix("The server starts its engine again now"))
  }

  @Test func whatTheServerSays() {
    let failure = Failure(answer: ["message": "No transfer \u{1B}[2J\u{1B}]0;x\u{7}named Film", "code": "invalid"])
    #expect(failure.description == "No transfer named Film")
    #expect(failure.code == 65)
    let status = Render.status(["name": "NAS\u{1B}[31m", "health": "ok\u{9B}2J", "rights": "manage"], statistics: nil, transfers: 0)
    #expect(isSafe(status))
    #expect(status.hasPrefix("NAS\nHealth:      ok\nThis device: may manage"))
    let settings = Render.settings(["downloadFolder": "/srv/\u{1B}[8m", "rule\u{202E}": ["name": "\u{9D}0;x\u{9C}"]], names: [])
    #expect(isSafe(settings))
    #expect(settings.contains("downloadFolder = /srv/"))
    #expect(ListedConnection.clean("NAS\u{1B}[31m\u{1B}]8;;http://evil/\u{7}", 200) == "NAS")
  }

  @Test func jsonKeepsTheNamesButNotWhatTheTerminalFollows() throws {
    let value: JSONValue = ["name": .string(Self.hostile)]
    let text = SwirlCommandLine.json(value)
    #expect(isSafe(text))
    #expect(text.contains(#"\u009b"#) && text.contains(#"\u202e"#) && text.contains(#"\u001b"#))
    // Scripts read the name exactly as it is.
    #expect(try JSONValue(parsing: Data(text.utf8))["name"]?.stringValue == Self.hostile)
  }
}
