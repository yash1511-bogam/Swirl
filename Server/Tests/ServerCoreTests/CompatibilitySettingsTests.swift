import Foundation
import Testing

@testable import ServerCore

@Suite("Settings of the interfaces for other programs")
struct CompatibilitySettingsTests {
  static let defaults = ServerDefaults(data: "/var/lib/swirl", downloads: "/var/lib/swirl/downloads", cache: "/var/cache/swirl")
  static let hash = "$scrypt$ln=17,r=8,p=1$" + String(repeating: "A", count: 22) + "$" + String(repeating: "A", count: 43)

  static func read(_ text: String) throws -> ServerSettings { try ServerSettings.read(Data(text.utf8), file: "server.toml", defaults: defaults) }

  static func problems(_ text: String) -> [String] {
    do {
      _ = try read(text)
      return []
    } catch let problems as SettingsProblems {
      return problems.problems.map(\.message)
    } catch {
      return ["\(error)"]
    }
  }

  @Test("Off without the sections, and the command line's socket in the data folder")
  func usual() throws {
    let settings = try Self.read("")
    #expect(settings.compatibility.interfaces.isEmpty)
    #expect(settings.compatibility.socket == "/var/lib/swirl/control.sock")
    let off = try Self.read("[control]\nsocket = \"\"\n")
    #expect(off.compatibility.socket == nil)
  }

  @Test("Both interfaces, with their addresses, rights and names")
  func both() throws {
    let settings = try Self.read(
      """
      [[users]]
      name = "anna"
      [[users]]
      name = "ben"

      [compatibility.transmission]
      enabled = true
      address = "192.168.1.5"
      user = "sonarr"
      password-hash = "\(Self.hash)"
      person = "ben"
      rights = ["look", "add", "control", "delete"]
      proxies = ["127.0.0.1"]
      hosts = ["nas.local", "*.example.org"]

      [compatibility.qbittorrent]
      enabled = true
      address = ["0.0.0.0", "::"]
      port = 8090
      password-hash = "\(Self.hash)"
      reach = "home-and-vpn"
      origins = ["chrome-extension://abcdefghijklmnop"]
      """)
    let transmission = try #require(settings.compatibility.interface(.transmission))
    #expect(transmission.addresses == [ServerSettings.Address(host: "192.168.1.5", port: 9091, isIPv6: false)])
    #expect(transmission.user == "sonarr")
    #expect(transmission.person == 2)
    #expect(transmission.rights == [.add, .control, .delete])
    #expect(transmission.hosts == ["nas.local", "*.example.org"])
    #expect(transmission.passwordHash.logCost == 17)
    let qbittorrent = try #require(settings.compatibility.interface(.qbittorrent))
    #expect(qbittorrent.addresses.count == 2)
    #expect(qbittorrent.addresses.allSatisfy { $0.port == 8090 })
    #expect(qbittorrent.user == "swirl")
    #expect(qbittorrent.person == 1)
    #expect(qbittorrent.rights == [.add, .control])
    #expect(qbittorrent.reach == .homeAndVPN)
  }

  @Test("Mistakes come with their lines: no password, managing, a bad hash, a taken port, an unknown setting")
  func mistakes() {
    #expect(Self.problems("[compatibility.transmission]\nenabled = true\n").contains { $0.contains("needs a password") })
    #expect(Self.problems("[compatibility.transmission]\npassword-hash = \"\(Self.hash)\"\nrights = [\"manage\"]\n").contains { $0.contains("never allowed to manage") })
    #expect(Self.problems("[compatibility.qbittorrent]\npassword-hash = \"plain text\"\n").contains { $0.contains("password-hash") })
    #expect(Self.problems("[status]\nlisten = [\"0.0.0.0:9091\"]\n[compatibility.transmission]\nenabled = true\npassword-hash = \"\(Self.hash)\"\n").contains { $0.contains("port 9091") })
    #expect(Self.problems("[compatibility.transmission]\ncolour = \"blue\"\n").contains { $0.contains("no setting colour") })
    #expect(Self.problems("[compatibility.transmission]\norigins = [\"x://y\"]\n").contains { $0.contains("no setting origins") })
    #expect(Self.problems("[compatibility.deluge]\nenabled = true\n").contains { $0.contains("no section deluge") })
    #expect(Self.problems("[compatibility.qbittorrent]\nuser = \"a:b\"\n").contains { $0.contains("user") })
    #expect(Self.problems("[compatibility.qbittorrent]\nperson = \"nobody\"\n").contains { $0.contains("person") })
    #expect(Self.problems("[compatibility.qbittorrent]\nrights = [\"delete\"]\n").contains { $0.contains("delete needs control") })
    #expect(Self.problems("[compatibility.qbittorrent]\nhosts = [\"bad host!\"]\n").contains { $0.contains("hosts") })
    #expect(Self.problems("[control]\nsocket = \"/" + String(repeating: "x", count: 120) + "\"\n").contains { $0.contains("socket") })
  }

  @Test("A section that's off takes no port, and an address may come in brackets")
  func offAndBrackets() throws {
    let off = try Self.read("[status]\nlisten = [\"0.0.0.0:9091\"]\n[compatibility.transmission]\nenabled = false\n")
    #expect(off.compatibility.interfaces.isEmpty)
    let bracketed = try Self.read("[compatibility.qbittorrent]\nenabled = true\naddress = \"[::1]\"\npassword-hash = \"\(Self.hash)\"\n")
    #expect(bracketed.compatibility.interface(.qbittorrent)?.addresses == [ServerSettings.Address(host: "::1", port: 8080, isIPv6: true)])
  }

  @Test("Password hashes read and write the PHC string format, with limits on what they may ask for")
  func hashes() throws {
    let hash = try #require(PasswordHash(Self.hash))
    #expect(hash.description == Self.hash)
    #expect(hash.salt.count == 16)
    #expect(hash.hash.count == 32)
    #expect(PasswordHash(Self.hash.replacing("ln=17", with: "ln=19")) == nil)
    #expect(PasswordHash(Self.hash.replacing("r=8", with: "r=4")) == nil)
    #expect(PasswordHash(Self.hash.replacing("$scrypt$", with: "$argon2id$")) == nil)
    #expect(PasswordHash("") == nil)
  }
}
