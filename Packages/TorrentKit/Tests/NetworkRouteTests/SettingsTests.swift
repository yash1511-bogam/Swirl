import Foundation
import Testing
@testable import NetworkRoute

/// What the privacy settings' switches do to the rules, and that settings saved before there were any, or by this version,
/// read back as they were, without a password anywhere.
@Suite("Settings")
struct SettingsTests {
  static let wifi = DeviceInterface(name: "en0", index: 4, medium: .wifi, addresses: [NumericAddress("192.168.1.20")!], isDefault: true)
  static let tunnel = DeviceInterface(name: "utun4", index: 20, medium: .tunnel, isPointToPoint: true, addresses: [NumericAddress("10.8.0.2")!])
  static let proxy = ProxyServer(kind: .socks5, host: "proxy.example", port: 1080, username: "me")

  @Test func onlyVPNIsOneSwitch() {
    var rules = RouteRules()
    #expect(!rules.isOnlyVPN)
    rules.isOnlyVPN = true
    #expect(rules.everything == .vpn)
    #expect(rules.isOnlyVPN)
    rules.isOnlyVPN = false
    #expect(rules.everything == .direct)

    // Off stays off when the switch goes off, and goes through the VPN when it goes on.
    rules.everything = .off
    rules.isOnlyVPN = false
    #expect(rules.everything == .off)
    rules.isOnlyVPN = true
    #expect(rules.everything == .vpn)
  }

  @Test func onlyVPNReachesTheProxyThroughIt() {
    var rules = RouteRules(everything: .proxy, proxy: Self.proxy)
    rules.isOnlyVPN = true
    #expect(rules.everything == .proxy)
    #expect(rules.proxy?.network == .vpn)
    #expect(rules.isOnlyVPN)
    rules.isOnlyVPN = false
    #expect(rules.proxy?.network == .automatic)

    // Without a proxy to reach, the switch still means only the VPN.
    var empty = RouteRules(everything: .proxy)
    empty.isOnlyVPN = true
    #expect(empty.everything == .vpn)
  }

  @Test func pointsOutWhatGoesAroundTheVPN() {
    var rules = RouteRules(everything: .vpn)
    #expect(rules.kindsOutsideVPN.isEmpty)
    rules.kinds[.appUpdates] = .direct
    rules.kinds[.cloud] = .off
    rules.kinds[.trackers] = .interface(InterfaceIdentity(Self.wifi))
    rules.kinds[.dht] = .interface(InterfaceIdentity(Self.tunnel))
    #expect(rules.kindsOutsideVPN == [.trackers, .appUpdates])
    rules.everything = .direct
    #expect(rules.kindsOutsideVPN.isEmpty)
  }

  @Test func groupsShowOneChoiceOrNone() {
    var rules = RouteRules()
    #expect(rules.choice(of: .cloud) == .some(nil))
    rules.set(.proxy, for: .cloud)
    #expect(rules.choice(of: .cloud) == .some(.proxy))
    rules.kinds[.ftp] = .off
    #expect(rules.choice(of: .cloud) == nil)
  }

  @Test func exceptionsAreReadAndKeptWithinLimits() {
    var rules = RouteRules()
    #expect(rules.addException(" nas.local ") == nil)
    #expect(rules.addException("*.home.arpa") == nil)
    #expect(rules.addException("192.168.1.0/24") == nil)
    #expect(rules.addException("nas.local") == nil)
    #expect(rules.exceptions == [.host("nas.local"), .domain("home.arpa"), .network(IPNetwork("192.168.1.0/24")!)])
    #expect(rules.addException("not a name") == .unreadable)
    #expect(rules.addException(String(repeating: "a", count: 400)) == .unreadable)
    #expect(rules.addException("0.0.0.0/0") == .everything)
    #expect(rules.addException("::/0") == .everything)
    #expect(rules.exceptions.count == 3)

    rules.allowsLocalNetwork = true
    #expect(rules.exceptions.first == .localNetwork)
    rules.allowsLocalNetwork = true
    #expect(rules.exceptions.filter { $0 == .localNetwork }.count == 1)
    rules.allowsLocalNetwork = false
    #expect(!rules.exceptions.contains(.localNetwork))

    for index in 0..<RouteRules.exceptionLimit { rules.addException("10.\(index).0.0/16") }
    #expect(rules.exceptions.count == RouteRules.exceptionLimit)
    #expect(rules.addException("nas2.local") == .tooMany)
  }

  @Test func tidiesWhatComesFromElsewhere() {
    let all = IPNetwork("0.0.0.0/0")!
    let many = (0..<100).map { RouteException.host("nas\($0).local") }
    let rules = RouteRules(exceptions: [.network(all), .localNetwork, .localNetwork] + many).tidied
    #expect(!rules.exceptions.contains(.network(all)))
    #expect(rules.exceptions.filter { $0 == .localNetwork }.count == 1)
    #expect(rules.exceptions.count == RouteRules.exceptionLimit)
  }

  @Test func aProxyWaitsForItsPassword() {
    let rules = RouteRules(everything: .proxy, proxy: Self.proxy)
    let waiting = rules.withPassword(nil)
    #expect(waiting.proxy == nil)
    #expect(RouteEvaluator(rules: waiting, networks: NetworkState(), udp: [:]).decide(.cloud, host: RouteHost("example.com"), transport: .tcp) == .waiting(.noProxy))
    #expect(rules.withPassword("secret").proxy?.password == "secret")

    // One without a sign-in needs nothing from the store.
    let open = RouteRules(everything: .proxy, proxy: ProxyServer(kind: .http, host: "proxy.example", port: 8080))
    #expect(open.withPassword(nil).proxy == open.proxy)
  }

  @Test func settingsFromBeforeAreDirect() throws {
    let rules = try JSONDecoder().decode(RouteRules.self, from: Data("{}".utf8))
    #expect(rules == RouteRules())
    #expect(rules.isDirect)
  }

  @Test func savedSettingsReadBackWithoutThePassword() throws {
    var rules = RouteRules(everything: .vpn, proxy: Self.proxy.withPassword("secret"))
    rules.kinds[.cloud] = .proxy
    rules.kinds[.localDiscovery] = .off
    rules.vpn = InterfaceIdentity(Self.tunnel)
    rules.addException("nas.local")
    rules.allowsLocalNetwork = true
    let data = try JSONEncoder().encode(rules)
    #expect(!String(decoding: data, as: UTF8.self).contains("secret"))
    let read = try JSONDecoder().decode(RouteRules.self, from: data)
    #expect(read == rules.withPassword(""))
    #expect(read.proxy?.password == "")
    #expect(read.isOnlyVPN)
  }

  @Test func overviewNamesTheVPNAndWhatWaits() {
    let router = NetworkRouter(rules: RouteRules(everything: .vpn, kinds: [.cloud: .direct, .appUpdates: .off]), watchesNetworks: false)
    var overview = RouteOverview(router: router)
    #expect(overview.vpn == .failure(.lookingForNetworks))
    #expect(!overview.isReady)

    router.updateInterfaces([Self.wifi])
    overview = RouteOverview(router: router)
    #expect(overview.vpn == .failure(.noVPN))
    #expect(overview.waitingMessage == RouteWait.noVPN.description)
    #expect(overview.lines.first { $0.group == .cloud }?.decision == .direct)

    router.updateInterfaces([Self.wifi, Self.tunnel])
    overview = RouteOverview(router: router)
    #expect((try? overview.vpn.get())?.name == "utun4")
    #expect(overview.candidates.map(\.name) == ["utun4"])
    #expect(overview.interfaces.map(\.name) == ["en0", "utun4"])
    #expect(overview.isReady)
    #expect(overview.decisions[.appUpdates] == .off(.chosen))
    let torrents = overview.lines.first { $0.group == .torrents }
    #expect(torrents?.decision.binding?.name == "utun4")
    #expect(torrents?.summary == RouteOverview.summary(of: torrents!.decision))
  }

  @Test func probeResultsInWords() {
    let report = RouteProbe.Report(delay: .milliseconds(41.6), address: nil, udp: .works(nil), problem: nil)
    #expect(report.milliseconds == 42)
    #expect(report.udp.works)
    #expect(!RouteProbe.UDPResult.noAnswer.works)
  }
}
