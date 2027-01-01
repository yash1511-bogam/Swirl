import Foundation
import Testing

@testable import ServerCore

@Suite("The web page in the settings file")
struct WebSettingsTests {
  static let defaults = ServerDefaults(data: "/srv/swirl", downloads: "/srv/swirl/downloads", cache: "/srv/cache")

  static func read(_ text: String) throws -> ServerSettings { try ServerSettings.read(Data(text.utf8), file: "server.toml", defaults: defaults) }

  static func problems(_ text: String) -> [SettingsProblem] {
    do {
      _ = try read(text)
      return []
    } catch let problems as SettingsProblems {
      return problems.problems
    } catch {
      return [SettingsProblem(line: nil, "\(error)")]
    }
  }

  @Test("Off until the file turns it on, on port 7444 of both kinds of address")
  func isOffAtFirst() throws {
    let web = try Self.read("[server]\nname = \"NAS\"\n").web
    #expect(web.isEnabled == false)
    #expect(web.listen == WebSettings.defaultListen)
    #expect(web.port == 7_444)
    #expect(web.names.isEmpty)
    #expect(web.certificate == nil && web.key == nil && web.files == nil)
  }

  @Test("Every setting, with names and addresses as browsers send them")
  func everySetting() throws {
    let web = try Self.read(
      """
      [web]
      enabled = true
      listen = ["192.168.1.5:8444", "[fd00::5]:8444", "192.168.1.5:8444"]
      names = ["NAS.tail1234.ts.net.", "nas.local", "192.168.1.5", "[fd00::5]", "nas.local"]
      certificate = "/var/lib/swirl/keys/web.crt"
      key = "/var/lib/swirl/keys/./web.key"
      files = "/opt/swirl/web"
      """
    ).web
    #expect(web.isEnabled)
    #expect(web.listen.map(\.description) == ["192.168.1.5:8444", "[fd00::5]:8444"])
    #expect(web.isListenGiven)
    #expect(web.port == 8_444)
    #expect(web.names == ["nas.tail1234.ts.net", "nas.local", "192.168.1.5", "fd00::5"])
    #expect(web.certificate == "/var/lib/swirl/keys/web.crt")
    #expect(web.key == "/var/lib/swirl/keys/web.key")
    #expect(web.files == "/opt/swirl/web")
  }

  @Test("What's wrong is said with its line")
  func saysWhatsWrong() {
    let found = Self.problems(
      """
      [web]
      enabled = true
      names = ["nas.local:7444", "-bad-.local", "under_score.local"]
      certificate = "/var/lib/swirl/keys/web.crt"
      files = "relative/web"
      colour = "blue"
      """)
    #expect(found.contains { $0.line == 3 && $0.message.contains("nas.local:7444") })
    #expect(found.contains { $0.line == 3 && $0.message.contains("-bad-.local") })
    #expect(found.contains { $0.line == 3 && $0.message.contains("under_score.local") })
    #expect(found.contains { $0.line == 4 && $0.message.contains("certificate and key go together") })
    #expect(found.contains { $0.line == 5 && $0.message.contains("files") })
    #expect(found.contains { $0.line == 6 && $0.message.contains("colour") })
    #expect(Self.problems("[web]\nenabled = 1\n").contains { $0.line == 2 })
    #expect(Self.problems("[web]\nenabled = true\nlisten = []\n").contains { $0.line == 3 })
    #expect(Self.problems("[web]\nlisten = [\"nas.local:7444\"]\n").contains { $0.line == 2 })
  }

  @Test("The page can't share a port with remote control or the status")
  func ports() {
    let clash = Self.problems(
      """
      [remote]
      enabled = true
      listen = ["0.0.0.0:7444"]

      [web]
      enabled = true
      listen = ["192.168.1.5:7444"]
      """)
    #expect(clash.contains { $0.line == 7 && $0.message.contains("7444") })
    #expect(Self.problems("[status]\nlisten = [\"127.0.0.1:7444\"]\n\n[web]\nenabled = true\nlisten = [\"0.0.0.0:7444\"]\n").contains { $0.line == 6 })
    // Turned off, it takes no port.
    #expect(Self.problems("[status]\nlisten = [\"127.0.0.1:7444\"]\n\n[web]\nlisten = [\"0.0.0.0:7444\"]\n").isEmpty)
  }

  @Test("Names and addresses")
  func names() {
    #expect(WebSettings.isName("nas.local"))
    #expect(WebSettings.isName("a-b.example"))
    #expect(!WebSettings.isName("192.168.1.5"))
    #expect(!WebSettings.isName("nas..local"))
    #expect(!WebSettings.isName(String(repeating: "a", count: 64) + ".local"))
    #expect(WebSettings.isAddress("192.168.1.5"))
    #expect(WebSettings.isAddress("fd00::5"))
    #expect(!WebSettings.isAddress("localhost"))
    #expect(!WebSettings.isAddress("nas.local"))
    #expect(!WebSettings.isAddress("999.1.1.1"))
  }
}
