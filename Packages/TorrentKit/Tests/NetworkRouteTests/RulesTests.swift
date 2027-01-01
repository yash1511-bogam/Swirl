import Foundation
import Testing
@testable import NetworkRoute

/// What the person chose, applied to what the device has. Nothing here waits or connects.
@Suite("Rules")
struct RulesTests {
  static let wifi = DeviceInterface(name: "en0", index: 4, medium: .wifi, addresses: [NumericAddress("192.168.1.20")!], isDefault: true)
  static let tunnel = DeviceInterface(name: "utun4", index: 20, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("10.8.0.2")!])
  static let proxy = ProxyServer(kind: .socks5, host: "proxy.example", port: 1080, username: "me", password: "secret")

  static func decide(_ rules: RouteRules, _ kind: TrafficKind, host: String? = nil, transport: Transport = .tcp, interfaces: [DeviceInterface]? = nil,
    udp: [UUID: UDPSupport] = [:]) -> RouteDecision {
    var networks = NetworkState()
    if let interfaces {
      networks.hasReported = true
      networks.interfaces = interfaces
    }
    return RouteEvaluator(rules: rules, networks: networks, udp: udp).decide(kind, host: host.flatMap(RouteHost.init), transport: transport)
  }

  @Test func everythingIsDirectAtFirst() {
    for kind in TrafficKind.allCases { #expect(Self.decide(RouteRules(), kind, host: "example.com") == .direct) }
    #expect(RouteRules().isDirect)
    #expect(!RouteRules().needsInterfaces)
  }

  @Test func offIsOff() {
    let rules = RouteRules(everything: .off)
    #expect(Self.decide(rules, .cloud, host: "example.com") == .off(.chosen))
    // This device itself is never the network.
    #expect(Self.decide(rules, .playback, host: "127.0.0.1") == .direct)
    #expect(Self.decide(rules, .playback, host: "localhost") == .direct)
  }

  @Test func kindsGoTheirOwnWay() {
    var rules = RouteRules(everything: .vpn)
    rules.kinds[.cloud] = .direct
    rules.set(.off, for: .video)
    #expect(Self.decide(rules, .cloud, host: "example.com", interfaces: [Self.wifi]) == .direct)
    #expect(Self.decide(rules, .mediaTools, host: "example.com", interfaces: [Self.wifi]) == .off(.chosen))
    #expect(Self.decide(rules, .dht, interfaces: [Self.wifi]) == .waiting(.noVPN))
  }

  @Test func exceptionsGoDirectUnlessOff() {
    var rules = RouteRules(everything: .vpn, exceptions: [.network(IPNetwork("192.168.1.0/24")!), .domain("home.arpa")])
    #expect(Self.decide(rules, .sftp, host: "192.168.1.9", interfaces: []) == .direct)
    #expect(Self.decide(rules, .sftp, host: "nas.home.arpa", interfaces: []) == .direct)
    #expect(Self.decide(rules, .sftp, host: "example.com", interfaces: []) == .waiting(.noVPN))
    rules.kinds[.sftp] = .off
    #expect(Self.decide(rules, .sftp, host: "192.168.1.9", interfaces: []) == .off(.chosen))
  }

  @Test func waitsUntilTheNetworksAreKnown() {
    #expect(Self.decide(RouteRules(everything: .vpn), .outgoingPeers) == .waiting(.lookingForNetworks))
  }

  @Test func onlyThroughTheVPN() throws {
    let rules = RouteRules(everything: .vpn)
    let decision = Self.decide(rules, .outgoingPeers, host: "198.51.100.7", interfaces: [Self.wifi, Self.tunnel])
    #expect(decision.binding?.name == "utun4")
    // Nearby peers would see Swirl on the Wi-Fi.
    #expect(Self.decide(rules, .localDiscovery, interfaces: [Self.wifi, Self.tunnel]) == .off(.onlyThroughVPN))
    // Apple's own tunnels only have link-local addresses, and don't count.
    let system = DeviceInterface(name: "utun0", index: 15, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("fe80::1")!])
    #expect(Self.decide(rules, .outgoingPeers, interfaces: [Self.wifi, system]) == .waiting(.noVPN))
  }

  @Test func asksWhichVPNWhenItIsUnclear() {
    let rules = RouteRules(everything: .vpn)
    let other = DeviceInterface(name: "utun7", index: 22, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("100.101.1.2")!])
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi, Self.tunnel, other]) == .waiting(.unclearVPN(["utun4", "utun7"])))
    // The one everything goes through is the one in use.
    var used = other
    used.isDefault = true
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi, Self.tunnel, used]).binding?.name == "utun7")
    // Or the person says which.
    var picked = rules
    picked.vpn = InterfaceIdentity(Self.tunnel)
    #expect(Self.decide(picked, .web, interfaces: [Self.wifi, Self.tunnel, other]).binding?.name == "utun4")
  }

  @Test func remembersTheVPNUnderAnotherNumber() {
    let rules = RouteRules(everything: .vpn, vpn: InterfaceIdentity(Self.tunnel))
    let again = DeviceInterface(name: "utun9", index: 31, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("10.8.0.6")!])
    let stranger = DeviceInterface(name: "utun5", index: 25, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("172.20.0.2")!])
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi, stranger, again]).binding?.name == "utun9")
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi]) == .waiting(.pickedVPNMissing("utun4")))
  }

  @Test func androidSaysWhichIsTheVPN() {
    let vpn = DeviceInterface(name: "tun0", index: 30, medium: .tunnel, isVPN: true, addresses: [NumericAddress("10.2.0.2")!], networkHandle: 432_101)
    let hotspot = DeviceInterface(name: "tun1", index: 31, medium: .tunnel, addresses: [NumericAddress("10.3.0.2")!])
    let decision = Self.decide(RouteRules(everything: .vpn), .cloud, host: "example.com", interfaces: [Self.wifi, hotspot, vpn])
    #expect(decision.binding?.name == "tun0")
    #expect(decision.binding?.interface.networkHandle == 432_101)
  }

  @Test func throughTheProxy() {
    var rules = RouteRules(everything: .proxy)
    #expect(Self.decide(rules, .web, host: "example.com") == .waiting(.noProxy))
    rules.proxy = Self.proxy
    #expect(Self.decide(rules, .web, host: "example.com") == .proxy(ProxyRoute(server: Self.proxy, binding: nil)))
    // Nobody reaches Swirl through a proxy, and the local network isn't behind it.
    #expect(Self.decide(rules, .incomingPeers) == .off(.notThroughProxy))
    #expect(Self.decide(rules, .portMapping) == .off(.notThroughProxy))
    #expect(Self.decide(rules, .localDiscovery) == .off(.notThroughProxy))
    // UDP only goes through SOCKS5, and only if it agrees.
    #expect(Self.decide(rules, .dht, transport: .udp).isReady)
    #expect(Self.decide(rules, .dht, transport: .udp, udp: [Self.proxy.id: .refused]) == .off(.proxyRefusedUDP))
    rules.proxy?.kind = .http
    #expect(Self.decide(rules, .dht, transport: .udp) == .off(.proxyWithoutUDP))
    #expect(Self.decide(rules, .trackers, transport: .tcp).isReady)
  }

  @Test func reachesTheProxyThroughTheVPN() {
    var proxy = Self.proxy
    proxy.network = .vpn
    let rules = RouteRules(everything: .proxy, proxy: proxy)
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi]) == .waiting(.noVPN))
    #expect(Self.decide(rules, .web, interfaces: [Self.wifi, Self.tunnel]).binding?.name == "utun4")
    #expect(rules.needsInterfaces)
  }

  @Test func aProxyThatCantBeUsedWaits() {
    let rules = RouteRules(everything: .proxy, proxy: ProxyServer(kind: .http, host: "with space", port: 0, username: "a:b"))
    #expect(Self.decide(rules, .web) == .waiting(.noProxy))
    #expect(rules.proxy?.problems == [.noHost, .noPort, .colonInName])
  }

  @Test func savesWithoutThePassword() throws {
    var rules = RouteRules(everything: .proxy, proxy: Self.proxy, exceptions: [.localNetwork, .host("nas.local")])
    rules.kinds[.cloud] = .interface(InterfaceIdentity(Self.tunnel))
    let data = try JSONEncoder().encode(rules)
    #expect(!String(decoding: data, as: UTF8.self).contains("secret"))
    let read = try JSONDecoder().decode(RouteRules.self, from: data)
    #expect(read.proxy?.password == "")
    #expect(read.proxy?.withPassword("secret") == Self.proxy)
    #expect(read.kinds == rules.kinds)
    #expect(read.exceptions == rules.exceptions)
    #expect(read.everything == .proxy)
  }

  /// What another version wrote, or what got damaged, never goes a less careful way.
  @Test func readsCarefully() throws {
    let text = """
      {"everything": {"type": "teleport"}, "kinds": {"dht": {"type": "direct"}, "warpDrive": {"type": "off"}, "cloud": {"type": "??"}},
       "proxy": {"kind": "quantum", "host": "x", "port": 1}, "exceptions": [{"type": "host", "value": "nas.local"}, {"type": "wormhole"},
       {"type": "network", "value": "999.1.1.1/8"}]}
      """
    let rules = try JSONDecoder().decode(RouteRules.self, from: Data(text.utf8))
    #expect(rules.everything == .off)
    #expect(rules.kinds == [.dht: .direct, .cloud: .off])
    #expect(rules.proxy == nil)
    #expect(rules.exceptions == [.host("nas.local")])
    #expect(try JSONDecoder().decode(RouteRules.self, from: Data("{}".utf8)) == RouteRules())
  }

  @Test func describesProxiesWithoutPasswords() {
    #expect(Self.proxy.description == "socks5://me@proxy.example:1080")
    #expect(!String(describing: Self.proxy).contains("secret"))
    #expect(!String(reflecting: Self.proxy).contains("secret"))
    #expect(!"\(Mirror(reflecting: Self.proxy).children.map { "\($0.value)" })".contains("secret"))
  }
}
