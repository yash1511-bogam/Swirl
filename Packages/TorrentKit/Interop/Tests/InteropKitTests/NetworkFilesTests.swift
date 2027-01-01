import Foundation
import Testing
@testable import InteropKit

/// The network's files and the driver have to agree, and nothing that's downloaded may change unnoticed.
@Suite("Network files")
struct NetworkFilesTests {
  static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  static let network = root.appending(path: "Network")
  static let workflow = root.appending(path: "../../../.github/workflows/interop.yml").standardizedFileURL

  func text(_ path: String) throws -> String { try String(contentsOf: Self.network.appending(path: path), encoding: .utf8) }

  @Test func composeHasTheDriversAddresses() throws {
    let compose = try text("compose.yaml")
    for kind in ClientKind.allCases {
      let address = Addresses.client(kind)
      #expect(compose.contains("ipv4_address: \(address.v4)"), "\(kind)")
      #expect(compose.contains("ipv6_address: \(address.v6)"), "\(kind)")
      #expect(compose.contains("\n  \(Addresses.service(kind)):\n"), "\(kind)")
      #expect(compose.contains("\n  \(Addresses.linkService(kind)):\n"), "\(kind)")
    }
    #expect(compose.contains("ipv4_address: \(Addresses.helper.v4)") && compose.contains("ipv6_address: \(Addresses.helper.v6)"))
    #expect(compose.contains("ipv4_address: \(Addresses.gatewayV4)"))
    #expect(compose.contains("ipv6_address: \(Addresses.gatewayV6)"))
    #expect(compose.contains("\"-i\", \"\(Addresses.trackerV4)\""))
    #expect(compose.contains("\"-i\", \"\(Addresses.trackerV6)\""))
    #expect(compose.contains("ipv4_address: \(Addresses.webSeedV4)"))
    #expect(compose.contains("127.0.0.1:\(Addresses.controlPort)-\(Addresses.lastDoorPort):\(Addresses.controlPort)-\(Addresses.lastDoorPort)/tcp"))
    // The network has no way out; only the gateway's door has one.
    #expect(compose.contains("  interop:\n    internal: true"))
    // And the clients' name lookups go nowhere either.
    #expect(compose.contains("dns: [\(Addresses.nowhereV4)]"))
  }

  @Test func gatewayRelaysWhatTheDriverUses() throws {
    let data = try Data(contentsOf: Self.network.appending(path: "gateway.json"))
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["controlPort"] as? Int == Int(Addresses.controlPort))
    #expect(object["inside"] as? [String] == [Addresses.gatewayV4, Addresses.gatewayV6])
    let relays = try #require(object["relays"] as? [[String: Any]])
    func target(_ port: UInt16, _ udp: Bool = false) -> String? {
      relays.first { ($0["port"] as? Int) == Int(port) && (($0["protocol"] as? String) == "udp") == udp }?["target"] as? String
    }
    for kind in ClientKind.allCases {
      let address = Addresses.client(kind)
      #expect(target(address.doorAPIPort) == "\(address.v4):\(address.apiPort)", "\(kind)")
    }
    #expect(target(Addresses.helper.doorAPIPort) == "\(Addresses.helper.v4):\(Addresses.helper.apiPort)")
    let home = try #require(Addresses.home(.qbittorrent))
    #expect(target(home.doorAPIPort) == "\(home.v4):\(home.apiPort)")
    #expect(target(Addresses.doorTrackerV4) == "\(Addresses.trackerV4):\(Addresses.trackerPort)")
    #expect(target(Addresses.doorTrackerV4, true) == "\(Addresses.trackerV4):\(Addresses.trackerPort)")
    #expect(target(Addresses.doorTrackerV6) == "[\(Addresses.trackerV6)]:\(Addresses.trackerPort)")
    #expect(target(Addresses.doorWebSeed) == "\(Addresses.webSeedV4):80")
    // Lanes' ports are free and inside the published range.
    let used = Set(relays.compactMap { $0["port"] as? Int })
    for lane in ClientKind.allCases.indices {
      let ports = Addresses.lanePorts(lane)
      #expect(!used.contains(Int(ports.v4)) && !used.contains(Int(ports.v6)))
      #expect(ports.v6 <= Addresses.lastDoorPort)
    }
  }

  @Test func everythingDownloadedIsPinned() throws {
    let compose = try text("compose.yaml")
    for line in compose.split(separator: "\n") where line.trimmingCharacters(in: .whitespaces).hasPrefix("image:") {
      let image = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
      // Images made here are named swirl-interop/…:local and built from the pinned files below.
      #expect(image.hasPrefix("swirl-interop/") || image.contains("@sha256:"), "\(image)")
    }
    let images = try FileManager.default.contentsOfDirectory(atPath: Self.network.appending(path: "images").path).filter { !$0.hasPrefix(".") }
    #expect(images.count >= 8)
    for image in images {
      let dockerfile = try text("images/\(image)/Dockerfile")
      for line in dockerfile.split(separator: "\n") {
        let words = line.split(separator: " ")
        if words.first == "FROM" { #expect(words.count > 1 && words[1].contains("@sha256:"), "\(image): \(line)") }
        if words.first == "ADD" { #expect(line.contains("--checksum=sha256:"), "\(image): \(line)") }
        if line.contains("apk add") {
          for word in words.drop(while: { $0 != "--no-cache" }).dropFirst() {
            guard !word.hasPrefix("&") else { break }
            #expect(word.contains("="), "\(image): \(word) has no version")
          }
        }
      }
    }
  }

  // The image that tests the driver on Linux holds this package alone, without the repository's workflows.
  @Test(.enabled(if: FileManager.default.fileExists(atPath: NetworkFilesTests.workflow.path)))
  func workflowActionsArePinnedByCommit() throws {
    let workflow = try String(contentsOf: Self.workflow, encoding: .utf8)
    var actions = 0
    for line in workflow.split(separator: "\n") where line.contains("uses:") {
      let reference = line.split(separator: "@").last.map { String($0.prefix { !$0.isWhitespace }) } ?? ""
      #expect(reference.count == 40 && reference.allSatisfy(\.isHexDigit), "\(line)")
      actions += 1
    }
    #expect(actions > 0)
    #expect(workflow.contains("permissions:\n  contents: read"))
    #expect(workflow.contains("timeout-minutes:"))
  }

  @Test func routersAndTheCopyBehindThemAreWhereTheDriverLooks() throws {
    let compose = try text("compose.yaml")
    for address in [Addresses.router1WAN, Addresses.router1LAN, Addresses.router2WAN, Addresses.router2LAN] {
      #expect(compose.contains("ipv4_address: \(address)"), "\(address)")
    }
    let home = try #require(Addresses.home(.qbittorrent))
    #expect(compose.contains("ipv4_address: \(home.v4)"))
    #expect(compose.contains("\n  \(Addresses.homeService(.qbittorrent)):\n"))
    #expect(compose.contains("\n  link-\(Addresses.homeService(.qbittorrent)):\n"))
    #expect(ClientKind.allCases.filter { Addresses.home($0) != nil } == [.qbittorrent])
    // The clients' way out leads nowhere, except behind a router, where it's the router, and nobody has that address.
    #expect(compose.contains("DEFAULT_ROUTE: \(Addresses.nowhereV4)") && compose.contains("DEFAULT_ROUTE6: \(Addresses.nowhereV6)"))
    #expect(compose.contains("DEFAULT_ROUTE: \(Addresses.router2LAN)"))
    #expect(!compose.contains("_address: \(Addresses.nowhereV4)\n") && !compose.contains("_address: \(Addresses.nowhereV6)\n"))
    // Docker's own address on the home networks isn't the routers'.
    #expect(compose.contains("gateway: 10.67.1.254") && compose.contains("gateway: 10.67.2.254"))
    for lane in ClientKind.allCases.indices {
      #expect(Addresses.swirlBehindRouter(lane).hasPrefix("10.67.1.") && Addresses.swirlBehindRouter(lane) != Addresses.router1LAN)
    }
    #expect(NodeSite.behindRouter.arrangement == "ip route replace default via \(Addresses.router1LAN)")
    #expect(NodeSite.open.arrangement == nil)
    // What comes unasked from outside is dropped without an answer, so that a punch keeps its port.
    #expect(try text("images/router/start.sh").contains("iifname \"$wan\" ct state new drop"))
  }

  @Test func linesAreShapedOnTheClientsInterface() {
    #expect(Lines.commands(for: .clean).allSatisfy { $0.contains("del") })
    #expect(Lines.commands(for: .loss).last == ["tc", "qdisc", "replace", "dev", "eth0", "root", "netem", "loss", "3%"])
    #expect(Lines.commands(for: .slow).contains { $0.contains("police") })
    #expect(Lines.cut.first?.contains("100%") == true)
    #expect(Lines.reset("[fd66::30]") == ["ss", "--no-header", "--kill", "--tcp", "dst", "[fd66::30]"])
  }
}
