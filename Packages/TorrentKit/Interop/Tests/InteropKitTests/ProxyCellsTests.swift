import Foundation
import Testing
@testable import InteropKit

/// Swirl through three proxy programs: the cells that go through each, where they run, and the network's files that make
/// the proxies, which have to agree with the driver. Nothing here starts a container.
@Suite("Proxy cells", .timeLimit(.minutes(1)))
struct ProxyCellsTests {
  static let network = NetworkFilesTests.network

  /// Every proxy in both directions, and the stopped one once, at night; the SOCKS5 one with every change.
  @Test func cellsGoThroughEachProxy() {
    let nightly = Matrix.cells(.nightly).filter { $0.proxy != nil }
    for proxy in [ProxyChoice.socks5, .http, .https] {
      for direction in Direction.allCases {
        #expect(nightly.contains(Cell(client: .qbittorrent, direction: direction, proxy: proxy)), "\(proxy) \(direction)")
      }
    }
    #expect(nightly.contains(Cell(client: .qbittorrent, direction: .swirlReceives, proxy: .stopped)))
    #expect(nightly.count == 7)
    // Connections out by TCP to an address the driver gives, with nothing else that would need a way in or UDP.
    for cell in nightly {
      #expect(cell.discovery == .direct && cell.transport == .tcp && cell.corruption == .none && cell.layout == .one, "\(cell.id)")
    }
    #expect(Matrix.cells(.quick).filter { $0.proxy != nil } == [Cell(client: .qbittorrent, direction: .swirlReceives, proxy: .socks5)])
    #expect(Matrix.cells(.nightly, clients: [.transmission]).allSatisfy { $0.proxy == nil })
  }

  /// The cells without a proxy keep the names of earlier runs, so results stay comparable; those with one say which.
  @Test func namesSayTheProxy() {
    #expect(Cell(client: .qbittorrent, direction: .swirlReceives).id == "qbittorrent.receives.hybrid.file.preferred.v4.tcp.direct.none.256k.one.clean.none")
    #expect(Cell(client: .qbittorrent, direction: .swirlReceives, proxy: .https).id.hasSuffix(".none.proxy-https"))
    #expect(Cell(client: .qbittorrent, direction: .swirlSends, proxy: .http).variation == "http proxy")
    #expect(Cell(client: .qbittorrent, direction: .swirlReceives, proxy: .stopped).variation == "proxy stopped")
    for cell in Matrix.cells(.nightly) where cell.proxy == nil { #expect(!cell.id.contains(".proxy-"), "\(cell.id)") }
  }

  /// A run's results from before there were proxies still read, as cells without one.
  @Test func oldResultsStillRead() throws {
    let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Cell(client: .aria2, direction: .swirlSends))) as? [String: Any])
    #expect(object["proxy"] == nil)
    let cell = try JSONDecoder().decode(Cell.self, from: try JSONSerialization.data(withJSONObject: object))
    #expect(cell.proxy == nil && cell == Cell(client: .aria2, direction: .swirlSends))
    let proxied = Cell(client: .qbittorrent, direction: .swirlSends, proxy: .socks5)
    #expect(try JSONDecoder().decode(Cell.self, from: JSONEncoder().encode(proxied)) == proxied)
  }

  /// On the Mac, the stopped proxy proves nothing and the system wouldn't take the HTTPS proxy's authority; inside the network,
  /// every proxy cell runs.
  @Test func runsWhereItProvesSomething() {
    for cell in Matrix.cells(.nightly) where cell.proxy != nil {
      #expect(Capabilities.skip(cell, placement: .network) == nil, "\(cell.id)")
      let onTheMac = Capabilities.skip(cell, placement: .host)
      switch cell.proxy {
      case .stopped, .https: #expect(onTheMac?.kind == .placement, "\(cell.id)")
      default: #expect(onTheMac == nil, "\(cell.id)")
      }
    }
  }

  /// The node takes a proxy in its start, and a driver without one still starts a node as before.
  @Test func nodeMessagesCarryTheProxy() throws {
    var configuration = NodeConfiguration(listenPort: 46000, encryption: .preferred, dht: false, pex: false, lpd: false, directory: "/work/a")
    let plain = try NodeProtocol.encode(configuration)
    #expect(!plain.contains("proxy"))
    #expect(try NodeProtocol.decode(NodeConfiguration.self, from: plain)?.proxy == nil)
    configuration.proxy = NodeProxy(kind: "https", host: "10.66.0.29", port: 3129, authorities: "/work/\(Addresses.proxyAuthority)")
    let decoded = try #require(try NodeProtocol.decode(NodeConfiguration.self, from: try NodeProtocol.encode(configuration)))
    #expect(decoded == configuration && decoded.proxy?.username == nil)
    var download = NodeRequest(id: 7, command: .download)
    download.url = "http://\(Addresses.webSeedV4)/work/cell/seed/Interop%201.bin"
    download.savePath = "/work/cell/web"
    let request = try #require(try NodeProtocol.decode(NodeRequest.self, from: try NodeProtocol.encode(download)))
    #expect(request.command == .download && request.url == download.url && request.savePath == download.savePath)
  }

  /// compose.yaml, gateway.json and the driver agree on each proxy: its service, its addresses and the gateway's port to it.
  @Test func networkFilesHaveTheProxies() throws {
    let compose = try String(contentsOf: Self.network.appending(path: "compose.yaml"), encoding: .utf8)
    let data = try Data(contentsOf: Self.network.appending(path: "gateway.json"))
    let relays = try #require((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["relays"] as? [[String: Any]])
    for choice in [ProxyChoice.socks5, .http, .https] {
      let proxy = Addresses.proxy(choice)
      #expect(compose.contains("\n  \(proxy.service):\n    profiles: [proxy]\n"), "\(choice)")
      #expect(compose.contains("ipv4_address: \(proxy.v4)") && compose.contains("ipv6_address: \(proxy.v6)"), "\(choice)")
      let target = relays.first { ($0["port"] as? Int) == Int(proxy.doorPort) && $0["protocol"] == nil }?["target"] as? String
      #expect(target == "\(proxy.v4):\(proxy.port)", "\(choice)")
      #expect(proxy.doorPort <= Addresses.lastDoorPort)
      // Swirl's own addresses inside the network, and the lanes' ports on the gateway, are others.
      for lane in ClientKind.allCases.indices {
        #expect(Addresses.swirlInside(lane).v4 != proxy.v4)
        #expect(![Addresses.lanePorts(lane).v4, Addresses.lanePorts(lane).v6].contains(proxy.doorPort))
      }
    }
    #expect(compose.contains("../build/work/proxy-authority:/authority"))
    // The HTTPS proxy's certificate is for the addresses Swirl reaches it at, inside the network and through the gateway.
    let start = try String(contentsOf: Self.network.appending(path: "images/httpsproxy/start.sh"), encoding: .utf8)
    let https = Addresses.proxy(.https)
    #expect(start.contains("IP:\(https.v4),IP:\(https.v6),IP:127.0.0.1"))
    let squid = try String(contentsOf: Self.network.appending(path: "images/httpsproxy/squid.conf"), encoding: .utf8)
    #expect(squid.contains("https_port \(https.port) "))
    let tinyproxy = try String(contentsOf: Self.network.appending(path: "images/webproxy/tinyproxy.conf"), encoding: .utf8)
    #expect(tinyproxy.contains("Port \(Addresses.proxy(.http).port)\n") && tinyproxy.contains("BasicAuth \(Addresses.proxyLogin.username) \(Addresses.proxyLogin.password)"))
    #expect(!tinyproxy.split(separator: "\n").contains { $0.hasPrefix("ConnectPort") })
  }
}
