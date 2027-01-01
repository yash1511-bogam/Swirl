import Foundation
import Testing

@testable import ServerCore

/// The same bytes in every run, so that nothing depends on luck.
struct SplitMix: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

@Suite("TOML")
struct TOMLTests {
  @Test("Reads every kind of value, with the line of each key")
  func values() throws {
    let document = try TOML.parse(
      """
      # Swirl
      name = "Living room"   # a comment
      literal = 'C:\\path'
      escaped = "tab\\there \\u00e9 \\U0001F600"
      lines = \"\"\"
      one
      two\"\"\"
      whole = 1_000
      negative = -17
      hex = 0xff
      octal = 0o17
      binary = 0b101
      float = 6.5e-1
      flag = true
      list = [ 1, 2,
        3, # inside
      ]
      inline = { a = 1, b.c = "x" }

      [server]
      data = "/srv/swirl"

      [[users]]
      name = "anna"
      [users.settings]
      uploadLimit = 100

      [[users]]
      name = "ben"
      """)
    #expect(document["name"] == .string("Living room"))
    #expect(document["literal"] == .string("C:\\path"))
    #expect(document["escaped"] == .string("tab\there é 😀"))
    #expect(document["lines"] == .string("one\ntwo"))
    #expect(document["whole"] == .integer(1000))
    #expect(document["negative"] == .integer(-17))
    #expect(document["hex"] == .integer(255))
    #expect(document["octal"] == .integer(15))
    #expect(document["binary"] == .integer(5))
    #expect(document["float"] == .float(0.65))
    #expect(document["flag"] == .bool(true))
    #expect(document["list"] == .array([.integer(1), .integer(2), .integer(3)]))
    #expect(document.line(of: "whole") == 8)
    guard case .table(let inline)? = document["inline"], case .table(let b)? = inline["b"] else { Issue.record("no inline table"); return }
    #expect(b["c"] == .string("x"))
    guard case .array(let users)? = document["users"], users.count == 2, case .table(let anna) = users[0] else { Issue.record("no users"); return }
    #expect(anna["name"] == .string("anna"))
    guard case .table(let own)? = anna["settings"] else { Issue.record("no settings"); return }
    #expect(own["uploadLimit"] == .integer(100))
    #expect(own.line(of: "uploadLimit") == 26)
  }

  @Test(
    "Refuses damaged documents with their line",
    arguments: [
      ("a = 1\na = 2", 2),
      ("a = [\n1,\n2]\na = [\n3]", 4),
      ("[a]\n[a]", 2),
      ("a = \"open", 1),
      ("a = 'open", 1),
      ("a = \"\"\"never", 1),
      ("a = [1, 2", 1),
      ("a = { b = 1", 1),
      ("a = { b = 1,\n c = 2 }", 1),
      ("a = \"bad \\q\"", 1),
      ("a = \"\\uD800\"", 1),
      ("a = 01", 1),
      ("a = 1__0", 1),
      ("a = 99999999999999999999", 1),
      ("a = inf", 1),
      ("a = nan", 1),
      ("a = 1979-05-27", 1),
      ("a = 07:32:00", 1),
      ("a = yes", 1),
      ("a = 1 b = 2", 1),
      ("= 1", 1),
      ("a b = 1", 1),
      ("[a\nb = 1", 1),
      ("[[a]\n", 1),
      ("a = 1\n[a]", 2),
      ("a.b = 1\n[a]", 2),
      ("[a]\nb = 1\n[[a]]", 3),
      ("a = { b = 1 }\n[a.c]", 2),
      ("a = \"x\u{0001}y\"", 1),
      ("a = 1\r", 1),
      ("# bell \u{0007}", 1),
      ("x = [[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]", 1),
    ])
  func damaged(_ text: String, line: Int) {
    #expect(throws: TOMLError.self) { try TOML.parse(text) }
    do {
      _ = try TOML.parse(text)
    } catch let error as TOMLError {
      #expect(error.line == line, "\(text): \(error)")
    } catch {
      Issue.record("Another error: \(error)")
    }
  }

  @Test("Refuses what isn't UTF-8, and what's too large")
  func bytes() {
    #expect(throws: TOMLError.self) { try TOML.parse(Data([0x61, 0x20, 0x3D, 0x20, 0x22, 0xFF, 0xFE, 0x22])) }
    #expect(throws: TOMLError.self) { try TOML.parse(Data(repeating: UInt8(ascii: "#"), count: TOML.maximumSize + 1)) }
    #expect(throws: Never.self) { try TOML.parse(Data([0xEF, 0xBB, 0xBF] + Array("a = 1".utf8))) }
  }

  @Test("Random bytes and cut documents only ever give an answer or an error")
  func hostile() throws {
    var random = SplitMix(state: 31)
    let alphabet = Array("[]{}=\"'#.,\n\r\t abc123_-+:\\u".utf8) + [0x00, 0x7F, 0xC3, 0xA9]
    for _ in 0..<2_000 {
      let count = Int.random(in: 0..<120, using: &random)
      let bytes = (0..<count).map { _ in alphabet.randomElement(using: &random)! }
      _ = try? TOML.parse(Data(bytes))
    }
    let valid = Array(Self.example.utf8)
    for cut in 0...valid.count { _ = try? TOML.parse(Data(valid[..<cut])) }
  }

  static let example = """
    [server]
    data = "/var/lib/swirl"
    memory = "600 MB"
    [status]
    listen = ["127.0.0.1:8471", "[::1]:8471"]
    [settings]
    downloadLimitEnabled = true
    downloadLimit = 5000
    disk = { reserveFree = 5 }
    [[users]]
    name = "anna"
    space = "500 GB"
    [users.settings]
    listenPort = 51500
    """
}

@Suite("The settings file")
struct ServerSettingsTests {
  let defaults = ServerDefaults(data: "/var/lib/swirl", downloads: "/var/lib/swirl/downloads", cache: "/var/cache/swirl")

  func read(_ text: String) throws -> ServerSettings { try ServerSettings.read(Data(text.utf8), file: "server.toml", defaults: defaults) }

  func problems(_ text: String) -> [SettingsProblem] {
    do {
      _ = try read(text)
      return []
    } catch let problems as SettingsProblems {
      return problems.problems
    } catch {
      return [SettingsProblem(line: nil, "\(error)")]
    }
  }

  @Test("Without a file, one person with the server's folders, and only this computer sees the status")
  func empty() throws {
    let settings = try read("")
    #expect(settings.users.count == 1)
    #expect(settings.users[0].name == "owner")
    #expect(settings.users[0].downloads == "/var/lib/swirl/downloads")
    #expect(settings.users[0].data == "/var/lib/swirl/users/owner")
    #expect(settings.users[0].settings["downloadFolderPath"] == .string("/var/lib/swirl/downloads"))
    #expect(settings.status == [ServerSettings.defaultStatus])
    #expect(settings.status[0].isLoopback)
    #expect(settings.streaming.isEmpty)
    #expect(settings.keys == .file)
    #expect(settings.keyFile == "/var/lib/swirl/keys/vault.key")
    #expect(settings.stopWithin == 8)
  }

  @Test("Several people get folders and ports of their own, with their settings on top of the server's")
  func people() throws {
    let settings = try read(TOMLTests.example + "\n[[users]]\nname = \"ben\"\n[users.settings]\nuploadLimit = 10\n[[users]]\nname = \"cleo\"\n")
    #expect(settings.users.map(\.name) == ["anna", "ben", "cleo"])
    #expect(settings.users.map(\.number) == [1, 2, 3])
    #expect(settings.users[0].space == 500_000_000_000)
    #expect(settings.users[1].downloads == "/var/lib/swirl/downloads/ben")
    #expect(settings.users[0].settings["listenPort"] == .integer(51500))
    #expect(settings.users[1].settings["listenPort"] == .integer(51414))
    #expect(settings.users[2].settings["listenPort"] == .integer(51415))
    #expect(settings.users[1].settings["uploadLimit"] == .integer(10))
    #expect(settings.users[2].settings["uploadLimit"] == nil)
    #expect(settings.users[2].settings["downloadLimit"] == .integer(5000))
    #expect(settings.memory == 600_000_000)
  }

  @Test(
    "Everything that's wrong comes at once, each with its line",
    arguments: [
      ("[sever]\ndata = \"/x\"", 1),
      ("[sign-in]\nclientID = \"x\"", 1),
      ("[server]\ndata = \"relative\"", 2),
      ("[server]\ndata = \"/a/../b\"", 2),
      ("[server]\nmemory = \"lots\"", 2),
      ("[server]\nmemory = \"1 KB\"", 2),
      ("[server]\nstop-within = 600", 2),
      ("[server]\nlog-level = \"loud\"", 2),
      ("[server]\nlanguage = \"Deutsch\"", 2),
      ("[server]\ntime-zone = \"../../etc/passwd\"", 2),
      ("[status]\nlisten = \"127.0.0.1:8471\"", 2),
      ("[status]\nlisten = [\"127.0.0.1\"]", 2),
      ("[status]\nlisten = [\"300.1.1.1:80\"]", 2),
      ("[status]\nlisten = [\"[::1:80\"]", 2),
      ("[status]\nlisten = [\"127.0.0.1:0\"]", 2),
      ("[streaming]\naddress = \"ftp://nas\"", 2),
      ("[streaming]\naddress = \"http://anna:secret@nas\"", 2),
      ("[streaming]\nconversions = 99", 2),
      ("[keys]\nkind = \"tpm\"", 2),
      ("[settings]\ndownloadFolderPath = \"/x\"", 2),
      ("[[users]]\nname = \"Anna Smith\"", 2),
      ("[[users]]\nname = \"../root\"", 2),
      ("[[users]]\nage = 3\nname = \"anna\"", 2),
      ("[[users]]\nname = \"anna\"\nspace = \"10 MB\"", 3),
      ("[[users]]\nname = \"anna\"\n[[users]]\nname = \"anna\"", 4),
      ("[[users]]\nspace = \"1 TB\"", 1),
      ("users = 3", 1),
    ])
  func wrong(_ text: String, line: Int) {
    let found = problems(text)
    #expect(!found.isEmpty, "\(text)")
    #expect(found.contains { $0.line == line }, "\(text): \(found)")
  }

  @Test("Two people on the same port, or in each other's folders, aren't started")
  func clashes() {
    let ports = problems("[[users]]\nname = \"a\"\n[users.settings]\nlistenPort = 6000\n[[users]]\nname = \"b\"\n[users.settings]\nlistenPort = 6000\n")
    #expect(ports.contains { $0.message.contains("listenPort 6000") })
    let folders = problems("[[users]]\nname = \"a\"\ndownloads = \"/srv/media\"\n[[users]]\nname = \"b\"\ndownloads = \"/srv/media/b\"\n")
    #expect(folders.contains { $0.message.contains("download folders of their own") })
    let key = problems("[keys]\nfile = \"/var/lib/swirl/downloads/key\"\n")
    #expect(key.contains { $0.message.contains("key of the saved passwords") })
    let typed = problems("[[users]]\nname = \"a\"\n[users.settings]\nlistenPort = \"6000\"\n[[users]]\nname = \"b\"\n")
    #expect(typed.contains { $0.message.contains("listenPort of a") && $0.line == 4 })
  }

  @Test("Amounts of bytes, in the units people write")
  func amounts() {
    #expect(ServerSettings.bytes(.string("500 GB")) == 500_000_000_000)
    #expect(ServerSettings.bytes(.string("1.5TB")) == 1_500_000_000_000)
    #expect(ServerSettings.bytes(.string("800 MiB")) == 838_860_800)
    #expect(ServerSettings.bytes(.string("64k")) == 64_000)
    #expect(ServerSettings.bytes(.integer(4096)) == 4096)
    #expect(ServerSettings.bytes(.integer(-1)) == nil)
    #expect(ServerSettings.bytes(.string("12 parsecs")) == nil)
    #expect(ServerSettings.bytes(.string("99999999999999 TB")) == nil)
    #expect(ServerSettings.bytes(.bool(true)) == nil)
  }

  @Test("Addresses with ports, and what reaches them from here")
  func addresses() {
    #expect(ServerSettings.address("0.0.0.0:8471")?.local == ServerSettings.Address(host: "127.0.0.1", port: 8471, isIPv6: false))
    #expect(ServerSettings.address("[::]:8471")?.local == ServerSettings.Address(host: "::1", port: 8471, isIPv6: true))
    #expect(ServerSettings.address("localhost:80") == ServerSettings.Address(host: "127.0.0.1", port: 80, isIPv6: false))
    #expect(ServerSettings.address("nas.local:80") == nil)
    #expect(ServerSettings.address("[fe80::1]:65536") == nil)
    #expect(ServerSettings.address("1.2.3.4:80:90") == nil)
  }

  @Test("The engine's kinds of values")
  func kinds() {
    #expect(ServerSettings.kindProblem(.bool(true), kind: "flag") == nil)
    #expect(ServerSettings.kindProblem(.integer(1), kind: "flag") != nil)
    #expect(ServerSettings.kindProblem(.integer(2), kind: "decimal") == nil)
    #expect(ServerSettings.kindProblem(.float(2.5), kind: "whole") != nil)
    #expect(ServerSettings.kindProblem(.string("x"), kind: "table") != nil)
  }

  @Test("A setting of the file applies when it's new or changed since, so the apps' own changes stay")
  func applied() {
    let first: [String: Any] = ["downloadLimit": 5000, "dhtEnabled": true]
    let record = FileSettings.record(first)
    #expect(FileSettings.changed(first, since: [:]) == ["dhtEnabled", "downloadLimit"])
    #expect(FileSettings.changed(first, since: record).isEmpty)
    let second: [String: Any] = ["downloadLimit": 6000, "dhtEnabled": true, "queue": ["maxActive": 3]]
    #expect(FileSettings.changed(second, since: record) == ["downloadLimit", "queue"])
  }
}
