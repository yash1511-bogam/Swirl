import Foundation
import RemoteKit
import Testing

@testable import SwirlCLI

@Suite("The command line's words")
struct ArgumentTests {
  @Test("Commands with their options, in any order")
  func commands() throws {
    let list = try Invocation.parse(["list", "--filter", "seeding", "--json", "--sort=ratio"])
    #expect(list.command == .list(filter: "seeding", category: nil, label: nil, sort: "ratio"))
    #expect(list.json)
    let add = try Invocation.parse(["--server", "nas", "add", "a.torrent", "magnet:?xt=urn:btih:x", "--folder", "/srv/tv", "--paused", "--label", "x", "--label=y"])
    #expect(add.server == "nas")
    #expect(add.command == .add(items: ["a.torrent", "magnet:?xt=urn:btih:x"], folder: "/srv/tv", paused: true, category: nil, labels: ["x", "y"], sequential: false))
    #expect(try Invocation.parse(["remove", "abcdef12", "--delete-files"]).command == .remove(["abcdef12"], deleteFiles: true))
    #expect(try Invocation.parse(["speed", "--down", "off", "--up", "500", "--alternative", "on"]).command == .speed(download: 0, upload: 500, alternative: true))
    #expect(try Invocation.parse(["settings", "set", "downloadLimit=5000", "dhtEnabled=false"]).command == .set([Setting("downloadLimit", "5000"), Setting("dhtEnabled", "false")]))
    #expect(try Invocation.parse(["settings"]).command == .settings([]))
    #expect(try Invocation.parse(["settings", "get", "listenPort"]).command == .settings(["listenPort"]))
    #expect(try Invocation.parse(["categories", "assign", "tv", "abc123", "def456"]).command == .assignCategory(category: "tv", ids: ["abc123", "def456"]))
    #expect(try Invocation.parse(["feeds", "refresh"]).command == .refreshFeeds(nil))
    #expect(try Invocation.parse(["pair", "--rights", "add", "--user", "anna"]).command == .openPairing(rights: "add"))
    #expect(try Invocation.parse(["pair", "swirl://pair?v=1"]).command == .pair(link: "swirl://pair?v=1", code: nil, address: nil))
    #expect(try Invocation.parse(["pair", "--code", "1234 5678", "--address", "nas.local:7443"]).command == .pair(link: nil, code: "1234 5678", address: "nas.local:7443"))
    #expect(try Invocation.parse(["devices", "rights", "ab12", "look"]).command == .deviceRights("ab12", "look"))
    #expect(try Invocation.parse(["hash-password", "--cost", "15", "--stdin"]).command == .hashPassword(cost: 15, fromInput: true))
    #expect(try Invocation.parse([]).command == .help(nil))
    #expect(try Invocation.parse(["--version"]).command == .version)
    #expect(try Invocation.parse(["add", "--help"]).command == .help("add"))
    #expect(try Invocation.parse(["remove", "--", "--name-with-dashes"]).command == .remove(["--name-with-dashes"], deleteFiles: false))
  }

  @Test("Mistakes say what's wrong, with the command's help")
  func mistakes() {
    #expect(throws: UsageError.self) { try Invocation.parse(["frobnicate"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["list", "--colour"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["list", "--filter"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["list", "--filter", "sideways"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["pause"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["speed", "--down", "-5"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["settings", "set", "novalue"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["hash-password", "--cost", "30"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["pair", "https://example.com"]) }
    #expect(throws: UsageError.self) { try Invocation.parse(["completions", "powershell"]) }
    do {
      _ = try Invocation.parse(["details"])
      Issue.record("details without a transfer was taken")
    } catch {
      #expect(error.topic == "details")
    }
  }

  @Test("Every command has help, and the completions know them")
  func helpAndCompletions() {
    for command in Invocation.commands { #expect(!Help.text(for: command).isEmpty) }
    for shell in ["bash", "zsh", "fish"] {
      let script = Completions.script(for: shell)
      for command in ["list", "add", "hash-password", "completions"] { #expect(script.contains(command)) }
    }
    #expect(Completions.script(for: "bash").contains("complete -F _swirl swirl"))
    #expect(Completions.script(for: "zsh").hasPrefix("#compdef swirl"))
  }
}

@Suite("The command line's output")
struct OutputTests {
  static let update: JSONValue = [
    "torrents": [
      [
        "id": "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d", "infoHashV1": "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d", "name": "Ubuntu 24.04",
        "activity": "downloading", "progress": 0.5, "wantedSize": 6_000_000_000, "downloadRate": 2_500_000, "uploadRate": 0, "ratio": 0.1,
        "queuePosition": 1, "labels": ["linux"], "category": "c1", "addedDate": 10,
      ],
      [
        "id": "bbf4c61ddcc5e8a2dabede0f3b482cd9aea9434d", "infoHashV1": "bbf4c61ddcc5e8a2dabede0f3b482cd9aea9434d", "name": "Ubuntu 22.04",
        "activity": "seeding", "progress": 1, "isComplete": true, "wantedSize": 4_000_000_000, "downloadRate": 0, "uploadRate": 1000, "ratio": 2,
        "queuePosition": 0, "labels": [], "addedDate": 20,
      ],
    ]
  ]

  @Test("Sizes, speeds, percentages and times read as the apps show them")
  func formats() {
    #expect(Format.bytes(999) == "999 B")
    #expect(Format.bytes(1_500_000) == "1.5 MB")
    #expect(Format.bytes(6_000_000_000) == "6.0 GB")
    #expect(Format.bytes(250_000_000_000) == "250 GB")
    #expect(Format.rate(0) == "–")
    #expect(Format.rate(2_500_000) == "2.5 MB/s")
    #expect(Format.percent(0.5) == "50%")
    #expect(Format.percent(0.9999) == "99.9%")
    #expect(Format.percent(0.051) == "5.1%")
    #expect(Format.duration(90) == "1m")
    #expect(Format.duration(3_900) == "1h 5m")
    #expect(Format.duration(nil) == "–")
  }

  @Test("list filters, orders and shows the start of each hash")
  func list() {
    let all = Render.transfers(Self.update, filter: nil, category: nil, label: nil, sort: nil, categories: [:])
    #expect(all.map { $0["name"] } == ["Ubuntu 22.04", "Ubuntu 24.04"])
    let downloading = Render.transfers(Self.update, filter: "downloading", category: nil, label: nil, sort: nil, categories: [:])
    #expect(downloading.count == 1)
    let tv = Render.transfers(Self.update, filter: nil, category: "TV", label: nil, sort: nil, categories: ["c1": "tv"])
    #expect(tv.first?["name"] == "Ubuntu 24.04")
    let byName = Render.transfers(Self.update, filter: nil, category: nil, label: nil, sort: "name", categories: [:])
    #expect(byName.first?["name"] == "Ubuntu 22.04")
    let text = Render.list(all, width: 100)
    #expect(text.hasPrefix("ID"))
    #expect(text.contains("aaf4c61d"))
    #expect(text.contains("Downloading"))
    #expect(text.contains("2.5 MB/s"))
    #expect(Render.list([], width: 80) == "No transfers.")
  }

  @Test("Transfers are named by the start of their hash, their name, or all")
  func choosing() throws {
    #expect(try Choose.transfers(["aaf4c6"], in: Self.update) == ["aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"])
    #expect(try Choose.transfers(["ubuntu 22.04"], in: Self.update) == ["bbf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"])
    #expect(try Choose.transfers(["all"], in: Self.update).count == 2)
    #expect(throws: Failure.self) { try Choose.transfers(["ffffff"], in: Self.update) }
    // Too short to be a hash, and no name.
    #expect(throws: Failure.self) { try Choose.transfers(["aa"], in: Self.update) }
  }

  @Test("Setting values: flags, numbers, JSON and text")
  func values() {
    #expect(SettingValue.parse("true") == true)
    #expect(SettingValue.parse("5000") == 5000)
    #expect(SettingValue.parse("1.5") == 1.5)
    #expect(SettingValue.parse("[1,2]") == [1, 2])
    #expect(SettingValue.parse("{\"a\":1}") == ["a": 1])
    #expect(SettingValue.parse("prefer") == "prefer")
    #expect(SettingValue.parse("{broken") == "{broken")
    #expect(Render.settings(["a": 1, "b": "text"], names: ["b", "c"]) == "b = text\nc = (there's no such setting)")
  }

  @Test("Speed limits and the answers' errors")
  func speedAndFailures() {
    let text = Render.speed(["downloadLimitEnabled": true, "downloadLimit": 5000, "uploadLimitEnabled": false, "uploadLimit": 100, "alternativeSpeedsEnabled": true])
    #expect(text.contains("Download:              5000 KiB/s"))
    #expect(text.contains("Upload:                none"))
    #expect(text.contains("Alternative limits:    on"))
    #expect(Failure(answer: ["message": "No.", "code": "forbidden"]).code == 77)
    #expect(Failure(answer: ["message": "Gone.", "code": "notFound"]).code == 1)
    #expect(Failure(answer: ["message": "Busy.", "code": "busy"]).code == 75)
    #expect(Failure(RemoteError.unreachable("no route")).code == 69)
  }

  @Test("Paired servers by name or by the start of their key")
  func servers() throws {
    let device = RemoteDeviceSummary(id: UUID(), name: "laptop", rights: .control)
    let one = PairedServer(key: Data(repeating: 0xAB, count: 32), name: "NAS", version: "1", endpoints: [], device: device, paired: Date(), lastConnected: nil)
    let two = PairedServer(key: Data(repeating: 0xCD, count: 32), name: "Office", version: "1", endpoints: [], device: device, paired: Date(), lastConnected: nil)
    #expect(try PairedServers.find("nas", in: [one, two]).name == "NAS")
    #expect(try PairedServers.find("cdcd", in: [one, two]).name == "Office")
    #expect(throws: Failure.self) { try PairedServers.find("garage", in: [one, two]) }
  }
}
