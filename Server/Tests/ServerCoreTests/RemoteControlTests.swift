import Foundation
import Testing

@testable import ServerCore

private let defaults = ServerDefaults(data: "/srv/swirl", downloads: "/srv/swirl/downloads", cache: "/srv/cache")

private func problems(_ text: String) -> [SettingsProblem] {
  do {
    _ = try ServerSettings.read(Data(text.utf8), file: "server.toml", defaults: defaults)
    return []
  } catch let problems as SettingsProblems {
    return problems.problems
  } catch {
    return [SettingsProblem(line: nil, "\(error)")]
  }
}

@Suite("Remote control in the settings file")
struct RemoteSettingsTests {
  @Test func isOffUntilTurnedOn() throws {
    let settings = try ServerSettings.read(Data("[server]\nname = \"NAS\"\n".utf8), file: "server.toml", defaults: defaults)
    #expect(settings.remote.isEnabled == false)
    #expect(settings.remote.reach == "homeNetwork")
    #expect(settings.remote.listen == RemoteSettings.defaultListen)
    #expect(settings.remote.isListenGiven == false)
    #expect(settings.remote.rights == "control")
  }

  @Test func readsEverySetting() throws {
    let settings = try ServerSettings.read(
      Data(
        """
        [remote]
        enabled = true
        listen = ["192.168.1.5:7443", "[fd00::5]:7443", "192.168.1.5:7443"]
        reach = "homeAndVPN"
        announce = false
        addresses = ["NAS.tail1234.ts.net:7443", "[fd7a:115c:a1e0::1]:7443"]
        rights = "look"
        """.utf8), file: "server.toml", defaults: defaults)
    let remote = settings.remote
    #expect(remote.isEnabled)
    #expect(remote.listen.map(\.description) == ["192.168.1.5:7443", "[fd00::5]:7443"])
    #expect(remote.isListenGiven)
    #expect(remote.port == 7_443)
    #expect(remote.reach == "homeAndVPN")
    #expect(remote.announce == false)
    #expect(remote.addresses == ["nas.tail1234.ts.net:7443", "[fd7a:115c:a1e0::1]:7443"])
    #expect(remote.rights == "look")
  }

  @Test func saysWhatsWrongWithItsLine() {
    let found = problems(
      """
      [remote]
      enabled = "yes"
      reach = "everywhere"
      rights = "admin"
      listen = ["nas.local:7443"]
      addresses = ["https://nas:7443", "nas:0", 5]
      colour = "blue"
      """)
    #expect(found.contains { $0.line == 2 && $0.message.contains("enabled") })
    #expect(found.contains { $0.line == 3 && $0.message.contains("reach") })
    #expect(found.contains { $0.line == 4 && $0.message.contains("rights") })
    #expect(found.contains { $0.line == 5 && $0.message.contains("nas.local:7443") })
    #expect(found.filter { $0.line == 6 }.count == 3)
    #expect(found.contains { $0.line == 7 && $0.message.contains("colour") })
  }

  @Test func needsAPortOfItsOwn() {
    let clash = problems(
      """
      [status]
      listen = ["127.0.0.1:7443"]
      [remote]
      enabled = true
      """)
    #expect(clash.contains { $0.message.contains("7443") && $0.message.contains("port") })
    #expect(problems("[remote]\nenabled = true\nlisten = []\n").contains { $0.message.contains("empty") })
    // Off, it takes nothing.
    #expect(problems("[status]\nlisten = [\"127.0.0.1:7443\"]\n[remote]\nenabled = false\n").isEmpty)
  }
}

@Suite("The QR code in the terminal")
struct QRCodeTests {
  @Test func correctsErrorsAsTheStandardSays() {
    // "HELLO WORLD" as 1-M, from the standard's worked example.
    let data: [UInt8] = [32, 91, 11, 120, 209, 114, 220, 77, 67, 64, 236, 17, 236, 17, 236, 17]
    #expect(ReedSolomon.remainder(data, divisor: ReedSolomon.divisor(degree: 10)) == [196, 35, 39, 119, 235, 215, 231, 226, 93, 23])
    #expect(ReedSolomon.multiply(0x80, 0x02) == 0x1D)
    #expect(QRCode.formatBits(.medium, mask: 0) == 0b101010000010010)
    #expect(QRCode.formatBits(.low, mask: 0) == 0b111011111000100)
    #expect(QRCode.versionBits(7) == 0x07C94)
    #expect(QRCode.alignmentPositions(2) == [6, 18])
    #expect(QRCode.alignmentPositions(7) == [6, 22, 38])
    #expect(QRCode.alignmentPositions(32) == [6, 34, 60, 86, 112, 138])
  }

  @Test func holdsWhatEachSizeHolds() {
    #expect(QRCode.fits(14, version: 1, correction: .medium))
    #expect(!QRCode.fits(15, version: 1, correction: .medium))
    #expect(QRCode.fits(2_953, version: 40, correction: .low))
    #expect(!QRCode.fits(2_954, version: 40, correction: .low))
    #expect(QRCode([UInt8](repeating: 0x41, count: 2_954)) == nil)
    #expect(QRCode.dataCodewords(1, .low) == 19 && QRCode.dataCodewords(10, .medium) == 216 && QRCode.dataCodewords(40, .high) == 1_276)
  }

  @Test func drawsAPairingLink() throws {
    let link =
      "swirl://pair?v=1&k=aGVsbG8gd29ybGQgdGhpcyBpcyBhIHRlc3Qga2V5IGZvciB0aGU&s=c2VjcmV0IHNlY3JldCBzZWM&a=192.168.1.5%3A7443"
      + "&a=%5Bfd00%3A%3A5%5D%3A7443&b=Living%20room&n=Living%20room&e=1767225600"
    let code = try #require(QRCode(Array(link.utf8)))
    #expect(code.size == code.version * 4 + 17)
    #expect(code.version <= 10)
    let modules = code.modules, size = code.size
    // The finder patterns in three corners, the timing lines between them, and the module that's always dark.
    for (x, y) in [(0, 0), (size - 7, 0), (0, size - 7)] {
      #expect((0..<7).allSatisfy { modules[y][x + $0] && modules[y + 6][x + $0] && modules[y + $0][x] && modules[y + $0][x + 6] })
      #expect((1..<6).allSatisfy { !modules[y + 1][x + $0] })
      #expect((2..<5).allSatisfy { row in (2..<5).allSatisfy { modules[y + row][x + $0] } })
    }
    #expect((8..<(size - 8)).allSatisfy { modules[6][$0] == ($0 % 2 == 0) && modules[$0][6] == ($0 % 2 == 0) })
    #expect(modules[size - 8][8])
    // Both copies of the format say the same correction and mask.
    let bits = QRCode.formatBits(code.correction, mask: code.mask)
    let first = (0...5).map { modules[$0][8] } + [modules[7][8], modules[8][8], modules[8][7]] + (9..<15).map { modules[8][14 - $0] }
    let second = (0..<8).map { modules[8][size - 1 - $0] } + (8..<15).map { modules[size - 15 + $0][8] }
    let expected = (0..<15).map { (bits >> $0) & 1 == 1 }
    #expect(first == expected)
    #expect(second == expected)
  }

  @Test func fitsATerminal() throws {
    let code = try #require(QRCode(Array("swirl://pair?v=1".utf8)))
    let plain = code.lines(colors: false)
    #expect(plain.count == (code.size + 4 + 1) / 2)
    #expect(plain.allSatisfy { $0.count == code.size + 4 })
    // The border is light: blocks without colors.
    #expect(plain[0].allSatisfy { $0 == "█" })
    let colored = code.lines(colors: true)
    #expect(colored.count == plain.count)
    #expect(colored.allSatisfy { $0.hasPrefix("\u{1B}[") && $0.hasSuffix("\u{1B}[0m") })
  }
}

@Suite("swirl-server pair")
struct PairingPromptTests {
  private let link = "swirl://pair?v=1&k=a&s=b&a=192.168.1.5%3A7443&n=NAS&e=1000300"

  @Test func showsTheCodeCountsDownAndEndsPaired() {
    var prompt = PairingPrompt(person: "anna", colors: false)
    #expect(prompt.handle(.tick, now: 1_000_000).isEmpty)
    let opened = prompt.handle(.opened(link: link, code: "12345678", expires: 1_000_300, key: "ABCD 1234"), now: 1_000_000)
    guard case .lines(let lines)? = opened.first else {
      Issue.record("No lines: \(opened)")
      return
    }
    #expect(lines.contains("    1234 5678"))
    #expect(lines.contains { $0.contains("ABCD 1234") })
    #expect(lines.contains { $0.contains("anna") })
    #expect(opened.last == .status("The code works once, for 5:00 more. Ctrl-C closes it."))
    // Each second once.
    #expect(prompt.handle(.tick, now: 1_000_000.4).isEmpty)
    #expect(prompt.handle(.tick, now: 1_000_001) == [.status("The code works once, for 4:59 more. Ctrl-C closes it.")])
    #expect(prompt.handle(.tick, now: 1_000_291) == [.status("The code works once, for 0:09 more. Ctrl-C closes it.")])
    let paired = prompt.handle(.paired(name: "Anna’s iPhone", system: "iOS 26.1", rights: "control"), now: 1_000_100)
    #expect(paired.last == .exit(0))
    guard case .lines(let done)? = paired.first else {
      Issue.record("No lines")
      return
    }
    #expect(done.first == "Paired Anna’s iPhone (iOS 26.1). It may look, add and control downloads from now on.")
    #expect(prompt.phase == .done)
    #expect(prompt.handle(.tick, now: 1_000_200).isEmpty)
  }

  @Test func endsWithWhatHappened() {
    func end(_ event: PairingPrompt.Event, now: Double = 1_000_010) -> [PairingPrompt.Output] {
      var prompt = PairingPrompt(person: "anna", colors: true)
      _ = prompt.handle(.opened(link: link, code: "12345678", expires: 1_000_300, key: "ABCD"), now: 1_000_000)
      return prompt.handle(event, now: now)
    }
    #expect(end(.ended("expired")).last == .exit(1))
    #expect(end(.ended("closed")) == [.lines(["Pairing was closed: after three wrong codes, or because another pairing began."]), .exit(1)])
    #expect(end(.ended("stopping")).last == .exit(1))
    #expect(end(.interrupted).last == .exit(130))
    #expect(end(.lost).last == .exit(69))
    // A server that never says the code ended doesn't keep the prompt.
    #expect(end(.tick, now: 1_000_300 + PairingPrompt.grace).last == .exit(1))
    var refused = PairingPrompt(person: "zoe", colors: false)
    #expect(refused.handle(.refused("There's no user zoe."), now: 0) == [.lines(["There's no user zoe."]), .exit(1)])
  }
}

@Suite("Which person a connection is for")
struct RemoteRoutesTests {
  @Test func goesToTheDevicesOwnerOrToWhoPairs() {
    var routes = RemoteRoutes()
    let anna = Data(repeating: 1, count: 32), ben = Data(repeating: 2, count: 32), stranger = Data(repeating: 3, count: 32)
    routes.update(person: 1, keys: [anna])
    routes.update(person: 2, keys: [ben])
    #expect(routes.person(for: anna) == 1)
    #expect(routes.person(for: ben) == 2)
    #expect(routes.person(for: stranger) == nil)
    routes.opened(person: 2)
    #expect(routes.person(for: stranger) == 2)
    // A device that's someone's stays theirs while another person pairs.
    #expect(routes.person(for: anna) == 1)
    // Removed, it's nobody's.
    routes.update(person: 1, keys: [])
    #expect(routes.owner(of: anna) == nil)
    #expect(routes.counts == [2: 1])
  }

  @Test func movesAKeyToWhoeverHasItNow() {
    var routes = RemoteRoutes()
    let key = Data(repeating: 7, count: 32)
    #expect(routes.update(person: 1, keys: [key]).isEmpty)
    #expect(routes.update(person: 2, keys: [key]) == [key: 1])
    #expect(routes.person(for: key) == 2)
    // When the earlier owner lets go of it, it stays the new one's.
    routes.update(person: 1, keys: [])
    #expect(routes.owner(of: key) == 2)
  }
}
