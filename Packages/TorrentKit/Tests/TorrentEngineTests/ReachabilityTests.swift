import Foundation
import Testing
@testable import TorrentEngine

/// The connection check: its verdicts from recorded signs, for the networks people have, and the service's protocol,
/// whose answers come from a stranger.
@Suite("Connection check", .timeLimit(.minutes(1)))
struct ReachabilityTests {
  static let start = Date(timeIntervalSince1970: 1_700_000_000)
  /// Twenty minutes after the start: transfers ran long enough that nobody reaching this device means something.
  static let now = start.addingTimeInterval(20 * 60)

  /// A device behind a home router, listening on TCP and UDP, with transfers running since the start and nothing seen yet.
  static func signs(ipv4: String? = "192.168.1.20", ipv6: String? = nil) -> ReachabilitySigns {
    var signs = ReachabilitySigns(now: now, since: start, runningSince: start, port: 51413, isListening: true, hasUDP: true)
    signs.ipv4 = ipv4
    signs.ipv6 = ipv6
    signs.dhtNodes = 240
    signs.utp.isOn = true
    return signs
  }

  static func contact(_ signs: inout ReachabilitySigns, _ way: NetworkSignals.Contact.Way, _ family: AddressFamily, minutesAgo: Double = 3) {
    signs.contacts.lastContact[NetworkSignals.Contact(way: way, family: family, isLocal: false)] = now.addingTimeInterval(-minutesAgo * 60)
  }

  static func openMapping(outside: String = "203.0.113.7", port: UInt16 = 51413) -> PortMappingStatus {
    var mapping = PortMappingStatus()
    mapping.phase = .open
    mapping.method = .upnp
    mapping.upnpVersion = 2
    mapping.outsideAddress = outside
    mapping.outsidePort = port
    mapping.outsideUDPPort = port
    mapping.localPort = 51413
    mapping.hasTCP = true
    mapping.hasUDP = true
    return mapping
  }

  static func verdicts(_ result: Reachability) -> [Reachability.Topic: Reachability.Verdict] {
    Dictionary(uniqueKeysWithValues: result.lines.map { ($0.topic, $0.verdict) })
  }

  // MARK: Networks

  @Test func anOpenNetworkIsGoodOnEveryLine() {
    var signs = Self.signs(ipv4: "203.0.113.50", ipv6: "2001:db8:1::50")
    for family in AddressFamily.allCases {
      Self.contact(&signs, .tcp, family)
      Self.contact(&signs, .utp, family)
      Self.contact(&signs, .dht, family)
    }
    let result = Reachability.judge(signs)
    #expect(result.lines.map(\.topic) == Reachability.Topic.allCases)
    #expect(result.lines.allSatisfy { $0.verdict == .good }, "\(result.lines)")
    #expect(result.verdict == .good)
    #expect(result.summary == String(localized: "Others can reach Swirl over IPv4 and IPv6."))
    #expect(result.line(.port)?.value == "51413")
  }

  @Test func aForwardedRouterIsGoodOnceSomeoneCameIn() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping()
    Self.contact(&signs, .tcp, .ipv4)
    Self.contact(&signs, .utp, .ipv4)
    Self.contact(&signs, .dht, .ipv4)
    let verdicts = Self.verdicts(Reachability.judge(signs))
    #expect(verdicts[.router] == .good)
    #expect(verdicts[.ipv4] == .good)
    #expect(verdicts[.utp] == .good)
    #expect(verdicts[.dht] == .good)
    #expect(verdicts[.ipv6] == .notWorking)
    #expect(Reachability.judge(signs).verdict == .good)
    #expect(Reachability.judge(signs).line(.router)?.value == "203.0.113.7:51413")
  }

  @Test func aForwardedRouterIsOnlyLikelyUntilSomeoneComes() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping()
    let result = Reachability.judge(signs)
    #expect(result.line(.router)?.verdict == .good)
    #expect(result.line(.ipv4)?.verdict == .limited)
    #expect(result.verdict == .limited)
    #expect(result.summary == String(localized: "Others can probably reach Swirl, but nobody has shown it yet."))
  }

  @Test func aClosedRouterIsNotWorkingAfterTransfersRan() {
    var signs = Self.signs()
    signs.mapping.phase = .failed
    signs.mapping.problem = .noAnswer
    let result = Reachability.judge(signs)
    #expect(result.line(.router)?.verdict == .notWorking)
    #expect(result.line(.router)?.reason == PortMappingProblem.noAnswer.description)
    #expect(result.line(.router)?.nextStep == PortMappingProblem.noAnswer.advice)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.verdict == .notWorking)
  }

  @Test func aClosedRouterIsOnlyUnknownRightAfterTheStart() {
    var signs = Self.signs()
    signs.mapping.phase = .failed
    signs.mapping.problem = .noAnswer
    signs.runningSince = Self.now.addingTimeInterval(-60)
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .limited)
  }

  @Test func someoneWhoCameInBeatsWhatTheRouterSaid() {
    var signs = Self.signs()
    signs.mapping.phase = .failed
    signs.mapping.problem = .noAnswer
    Self.contact(&signs, .tcp, .ipv4)
    let verdicts = Self.verdicts(Reachability.judge(signs))
    #expect(verdicts[.router] == .good)
    #expect(verdicts[.ipv4] == .good)
  }

  @Test func whatCameBeforeTheNetworkChangedDoesntCount() {
    var signs = Self.signs()
    Self.contact(&signs, .tcp, .ipv4, minutesAgo: 15)
    signs.since = Self.now.addingTimeInterval(-10 * 60)
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict != .good)
  }

  @Test func onlyUDPIsLimited() {
    var signs = Self.signs()
    Self.contact(&signs, .utp, .ipv4)
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .limited)
    #expect(Reachability.judge(signs).line(.utp)?.verdict == .good)
  }

  @Test func twoRoutersInARowAreNotWorkingOverIPv4() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping(outside: "192.168.0.10")
    signs.mapping.notice = .anotherRouter("192.168.0.10")
    let result = Reachability.judge(signs)
    #expect(result.line(.router)?.verdict == .limited)
    #expect(result.line(.router)?.reason == PortMappingNotice.anotherRouter("192.168.0.10").description)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.verdict == .notWorking)
  }

  @Test func aSharedAddressIsNotWorkingOverIPv4ButIPv6Can() {
    var signs = Self.signs(ipv6: "2001:db8:2::20")
    signs.mapping = Self.openMapping(outside: "100.64.1.2")
    signs.mapping.ipv6 = .open
    signs.mapping.notice = .sharedAddress("100.64.1.2", ipv6: .open)
    Self.contact(&signs, .tcp, .ipv6)
    let result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.line(.ipv6)?.verdict == .good)
    #expect(result.verdict == .good)
  }

  @Test func theSharedAddressNoticeSaysWhatIPv6Does() {
    let withIPv6 = PortMappingNotice.sharedAddress("100.64.1.2", ipv6: .open).description
    let without = PortMappingNotice.sharedAddress("100.64.1.2", ipv6: nil).description
    let closed = PortMappingNotice.sharedAddress("100.64.1.2", ipv6: .closed).description
    #expect(withIPv6.contains("IPv6"))
    #expect(withIPv6 != without && without != closed && closed != withIPv6)
    #expect(Gateways.notice(forOutside: "100.64.1.2", ipv6: .closed) == .sharedAddress("100.64.1.2", ipv6: .closed))
    #expect(Gateways.notice(forOutside: "100.64.1.2") == .sharedAddress("100.64.1.2", ipv6: nil))
  }

  @Test func anotherAddressBeyondTheRouterIsSaid() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping(outside: "198.51.100.7")
    signs.dhtSays[.ipv4] = AddressTally(counts: ["203.0.113.9": 6], total: 6)
    signs.peersSay[.ipv4] = AddressTally(counts: ["203.0.113.9": 3], total: 3)
    let result = Reachability.judge(signs)
    #expect(result.line(.router)?.verdict == .limited)
    #expect(result.line(.ipv4)?.verdict == .limited)
    #expect(result.outsideIPv4 == "203.0.113.9")
  }

  @Test func oneSourceAloneDoesntSettleTheAddress() {
    var signs = Self.signs()
    signs.trackersSay[.ipv4] = AddressTally(counts: ["203.0.113.9": 1], total: 1)
    #expect(Reachability.judge(signs).outsideIPv4 == nil)
    signs.peersSay[.ipv4] = AddressTally(counts: ["203.0.113.9": 2], total: 2)
    #expect(Reachability.judge(signs).outsideIPv4 == "203.0.113.9")
    // Networks that disagree settle nothing.
    signs.peersSay[.ipv4] = AddressTally(counts: ["203.0.113.9": 2, "198.51.100.1": 2], total: 4)
    #expect(Reachability.judge(signs).outsideIPv4 == nil)
  }

  @Test func ipv6OnlyIsGoodOverIPv6() {
    var signs = Self.signs(ipv4: nil, ipv6: "2001:db8:3::30")
    Self.contact(&signs, .tcp, .ipv6)
    let result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.line(.ipv6)?.verdict == .good)
    #expect(result.verdict == .good)
    #expect(result.summary == String(localized: "Others can reach Swirl over IPv6."))
  }

  @Test func ipv4ThroughATranslatorCantBeReached() {
    var signs = Self.signs(ipv4: "192.0.0.2", ipv6: "2001:db8:4::40")
    signs.check.isAvailable = true
    let result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.line(.router)?.verdict == .notWorking)
    #expect(result.check.unavailableReason == nil)
  }

  @Test func noIPv6IsSaid() {
    let result = Reachability.judge(Self.signs())
    #expect(result.line(.ipv6)?.verdict == .notWorking)
    #expect(result.line(.ipv6)?.value == nil)
  }

  @Test func theRoutersIPv6FirewallCounts() {
    var signs = Self.signs(ipv6: "2001:db8:5::50")
    signs.mapping = Self.openMapping()
    signs.mapping.ipv6 = .closed
    #expect(Reachability.judge(signs).line(.ipv6)?.verdict == .notWorking)
    signs.mapping.ipv6 = .open
    #expect(Reachability.judge(signs).line(.ipv6)?.verdict == .limited)
  }

  @Test func aVPNThatForwardsNothingIsLimited() {
    var signs = Self.signs(ipv4: "10.8.0.2")
    signs.way = .vpn("utun4")
    signs.mapping.phase = .blocked
    signs.mapping.problem = .onlyThroughVPN
    let result = Reachability.judge(signs)
    #expect(result.line(.route)?.verdict == .limited)
    #expect(result.line(.route)?.value == "utun4")
    #expect(result.line(.route)?.nextStep == PortMappingProblem.vpnInUse.advice)
    #expect(result.line(.router)?.verdict == .limited)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
  }

  @Test func aVPNThatForwardsAPortIsGood() {
    var signs = Self.signs(ipv4: "10.8.0.2")
    signs.way = .vpn("utun4")
    signs.mapping = Self.openMapping(outside: "185.0.2.10", port: 41234)
    signs.mapping.isInsideVPN = true
    let result = Reachability.judge(signs)
    #expect(result.line(.route)?.verdict == .good)
    #expect(result.line(.router)?.verdict == .good)
    #expect(result.line(.route)?.reason == String(localized: "The VPN forwards port 41234 to Swirl."))
  }

  @Test func aVPNOfTheSystemIsSaidToo() {
    var signs = Self.signs()
    signs.systemVPN = true
    #expect(Reachability.judge(signs).line(.route)?.verdict == .limited)
    Self.contact(&signs, .tcp, .ipv4)
    #expect(Reachability.judge(signs).line(.route)?.verdict == .good)
  }

  @Test func aProxyMeansNobodyCanReachSwirl() {
    var signs = Self.signs()
    signs.way = .proxy
    signs.isListening = false
    signs.check.isAvailable = true
    let result = Reachability.judge(signs)
    #expect(result.line(.port)?.verdict == .notWorking)
    #expect(result.line(.route)?.verdict == .notWorking)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.verdict == .notWorking)
    #expect(result.check.unavailableReason != nil)
    #expect(!result.check.canRun)
  }

  @Test func aPortThatCouldntBeOpenedIsSaid() {
    var signs = Self.signs()
    signs.isListening = false
    #expect(Reachability.judge(signs).line(.port)?.verdict == .notWorking)
    signs.isListening = true
    signs.hasUDP = false
    #expect(Reachability.judge(signs).line(.port)?.verdict == .limited)
    #expect(Reachability.judge(signs).line(.dht)?.verdict == .notWorking)
  }

  @Test func theDHTSaysWhyItCantHelp() {
    var signs = Self.signs()
    signs.dhtIsOn = false
    #expect(Reachability.judge(signs).line(.dht)?.verdict == .limited)
    signs.dhtIsOn = true
    signs.dhtReadOnly = true
    #expect(Reachability.judge(signs).line(.dht)?.verdict == .limited)
    signs.dhtReadOnly = false
    signs.dhtNodes = 0
    #expect(Reachability.judge(signs).line(.dht)?.verdict == .notWorking)
  }

  @Test func onlyTCPIsLimitedForUTP() {
    var signs = Self.signs()
    signs.usesUTP = false
    #expect(Reachability.judge(signs).line(.utp)?.verdict == .limited)
    signs.usesUTP = true
    signs.mapping = Self.openMapping()
    signs.mapping.hasUDP = false
    #expect(Reachability.judge(signs).line(.utp)?.verdict == .limited)
  }

  // MARK: The check from outside

  static func checked(_ tcp: ConnectionCheckStatus.Outcome, utp: ConnectionCheckStatus.Outcome = .notTested, minutesAgo: Double = 1)
    -> ConnectionCheckStatus.Result
  {
    var result = ConnectionCheckStatus.Result(family: .ipv4, date: now.addingTimeInterval(-minutesAgo * 60))
    result.address = "203.0.113.7"
    result.tcp = tcp
    result.utp = utp
    return result
  }

  @Test func theCheckSettlesIt() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping()
    signs.check.isAvailable = true
    signs.check.results = [Self.checked(.reached, utp: .reached)]
    var result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.verdict == .good)
    #expect(result.line(.utp)?.verdict == .good)
    #expect(result.verdict == .good)
    #expect(result.outsideIPv4 == "203.0.113.7")

    signs.check.results = [Self.checked(.notReached, utp: .notReached)]
    result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.verdict == .notWorking)
    #expect(result.line(.utp)?.verdict == .notWorking)

    signs.check.results = [Self.checked(.answeredElsewhere)]
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .notWorking)
  }

  @Test func anOldCheckDoesntCount() {
    var signs = Self.signs()
    signs.mapping = Self.openMapping()
    signs.check.results = [Self.checked(.reached, minutesAgo: 45)]
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .limited)
    signs.check.results = [Self.checked(.reached, minutesAgo: 1)]
    signs.since = Self.now
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .limited)
  }

  @Test func someoneWhoCameAfterTheCheckCountsMore() {
    var signs = Self.signs()
    signs.check.results = [Self.checked(.notReached, minutesAgo: 10)]
    Self.contact(&signs, .tcp, .ipv4, minutesAgo: 2)
    #expect(Reachability.judge(signs).line(.ipv4)?.verdict == .good)
  }

  /// The router forwards another port than the local one over IPv4, and over IPv6 only opens its firewall for the local one:
  /// each line says the port of its kind of address, or the one the check says it tried.
  @Test func theCheckSaysThePortOfEachKindOfAddress() {
    var signs = Self.signs(ipv6: "2001:db8:1::50")
    signs.mapping = Self.openMapping(port: 41031)
    var v6 = ConnectionCheckStatus.Result(family: .ipv6, date: Self.now.addingTimeInterval(-60))
    v6.address = "2001:db8:1::50"
    v6.tcp = .reached
    signs.check.results = [Self.checked(.reached), v6]
    var result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.reason.contains("203.0.113.7:41031") == true, "\(String(describing: result.line(.ipv4)))")
    #expect(result.line(.ipv6)?.reason.contains("[2001:db8:1::50]:51413") == true, "\(String(describing: result.line(.ipv6)))")
    #expect(result.line(.ipv6)?.reason.contains("41031") == false)

    var tried = Self.checked(.notReached)
    tried.port = 41999
    signs.check.results = [tried, v6]
    result = Reachability.judge(signs)
    #expect(result.line(.ipv4)?.reason.contains("203.0.113.7:41999") == true, "\(String(describing: result.line(.ipv4)))")
  }

  @Test func theButtonWaitsBetweenChecks() {
    var signs = Self.signs()
    signs.check.isAvailable = true
    #expect(Reachability.judge(signs).check.canRun)
    signs.check.nextAllowed = Self.now.addingTimeInterval(20)
    #expect(!Reachability.judge(signs).check.canRun)
    signs.check.isAvailable = false
    signs.check.nextAllowed = nil
    #expect(!Reachability.judge(signs).check.canRun)
  }

  @Test func onlyTheListenerSeeingItCountsAsReached() {
    #expect(TorrentSession.outcome(seen: true, said: .noAnswer, asked: true) == .reached)
    #expect(TorrentSession.outcome(seen: false, said: .reached, asked: true) == .notReached)
    #expect(TorrentSession.outcome(seen: false, said: .wrongAnswer, asked: true) == .answeredElsewhere)
    #expect(TorrentSession.outcome(seen: false, said: .notTested, asked: true) == .notTested)
    #expect(TorrentSession.outcome(seen: true, said: .reached, asked: false) == .notTested)
  }

  @Test func theListenerAnswersOnlyTheTokenOfARunningCheck() {
    let state = SessionReachability()
    let token = Data((0..<20).map { UInt8($0) })
    let service = PeerAddress(host: "198.51.100.40", port: 40000)
    #expect(state.answer(token, from: service, over: .tcp) == nil)
    state.expect(token, family: .ipv4)
    #expect(state.answer(Data(repeating: 7, count: 20), from: service, over: .tcp) == nil)
    #expect(state.answer(token, from: PeerAddress(host: "2001:db8::40", port: 40000), over: .tcp) == nil)
    #expect(state.answer(token, from: service, over: .proxied) == nil)
    let reply = state.answer(token, from: service, over: .tcp)
    #expect(reply?.count == Handshake.length)
    #expect(reply.flatMap { try? Handshake.decode($0) }?.infoHash == token)
    #expect(state.answer(token, from: service, over: .utp) != nil)
    let seen = state.takeSeen(token)
    #expect(seen.tcp == service && seen.utp == service)
    #expect(state.answer(token, from: service, over: .tcp) == nil)
  }

  @Test func aChangedNetworkForgetsTheCheck() {
    let state = SessionReachability()
    state.useService("http://check.example.org")
    let key = SessionReachability.Key(port: 51413, outgoing: [.ipv4: "192.168.1.20"], gateways: ["192.168.1.1"], interface: "en0", way: .direct)
    _ = state.observe(key, running: true, at: Self.start)
    #expect(state.begin(at: Self.start))
    #expect(!state.begin(at: Self.start))
    state.finish([Self.checked(.reached)], retryAfter: nil, at: Self.start)
    #expect(!state.begin(at: Self.start.addingTimeInterval(5)))
    var moved = key
    moved.outgoing = [.ipv4: "10.0.0.5"]
    let after = state.observe(moved, running: true, at: Self.now)
    #expect(after.since == Self.now)
    #expect(after.check.results.isEmpty)
    #expect(after.check.isAvailable)
  }

  // MARK: The service's protocol

  @Test func readsTheServicesAddress() throws {
    let plain = try #require(ConnectionCheckProtocol.Service("http://check.example.org"))
    #expect(plain.host == "check.example.org" && plain.port == 80 && plain.path == "/v1/check" && plain.authority == "check.example.org")
    let literal = try #require(ConnectionCheckProtocol.Service(" http://[2001:db8::1]:8080/swirl/ "))
    #expect(literal.host == "2001:db8::1" && literal.port == 8080 && literal.path == "/swirl/v1/check" && literal.authority == "[2001:db8::1]:8080")
    for refused in [
      nil, "", "https://check.example.org", "ftp://check.example.org", "http://user:secret@check.example.org", "http://check.example.org/?a=1",
      "http://check.example.org/#here", "http:///v1", "http://check example.org", "http://check.example.org:0", "check.example.org",
      "http://" + String(repeating: "a", count: 600) + ".org",
    ] {
      #expect(ConnectionCheckProtocol.Service(refused) == nil, "\(refused ?? "nil")")
    }
  }

  @Test func asksWithTheTokenAndThePorts() throws {
    let service = try #require(ConnectionCheckProtocol.Service("http://check.example.org:8080"))
    let token = Data(repeating: 0xAB, count: 20)
    let request = ConnectionCheckProtocol.request(service, token: token, tcpPort: 51413, udpPort: 51414, tests: ["tcp", "utp"])
    let text = String(decoding: request, as: UTF8.self)
    #expect(text.hasPrefix("POST /v1/check HTTP/1.1\r\nHost: check.example.org:8080\r\n"))
    let parts = text.components(separatedBy: "\r\n\r\n")
    #expect(parts.count == 2)
    let body = try #require(try JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any])
    #expect(body["token"] as? String == String(repeating: "ab", count: 20))
    #expect((body["tcp"] as? NSNumber)?.intValue == 51413 && (body["udp"] as? NSNumber)?.intValue == 51414)
    #expect(body["tests"] as? [String] == ["tcp", "utp"])
    #expect(text.contains("Content-Length: \(Data(parts[1].utf8).count)\r\n"))
  }

  static func answer(_ text: String) throws -> ConnectionCheckProtocol.Answer {
    let data = Data(text.utf8)
    let end = try #require(data.range(of: Data("\r\n\r\n".utf8)))
    let head = try ConnectionCheckProtocol.Head(data[data.startIndex..<end.lowerBound])
    return try ConnectionCheckProtocol.answer(head, body: Data(data[end.upperBound...]))
  }

  @Test func readsAnAnswer() throws {
    let body = #"{"version":1,"address":"203.0.113.7","tcp":"reached","utp":"noAnswer","dht":"maybe"}"#
    let answer = try Self.answer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body)
    #expect(answer == ConnectionCheckProtocol.Answer(address: "203.0.113.7", tcp: .reached, utp: .noAnswer, dht: .failed))
    let short = try Self.answer("HTTP/1.1 200 OK\r\n\r\n" + #"{"version":1,"address":"not an address"}"#)
    #expect(short == ConnectionCheckProtocol.Answer(address: nil, tcp: .notTested, utp: .notTested, dht: .notTested))
  }

  @Test func refusesBrokenAnswers() {
    let broken = [
      "HTTP/2 200 OK\r\n\r\n{}", "HTTP/1.1 2000 OK\r\n\r\n{}", "SMTP 200\r\n\r\n{}", "HTTP/1.1 200 OK\r\nNo colon here\r\n\r\n{}",
      "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{}", "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n{}",
      "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}", "HTTP/1.1 200 OK\r\n\r\n{\"version\":2}",
      "HTTP/1.1 200 OK\r\n\r\n[1,2,3]", "HTTP/1.1 200 OK\r\n\r\n{\"version\":\"1\"}", "HTTP/1.1 200 OK\r\n\r\n{\"version\":1,\"tcp\":5}",
      "HTTP/1.1 200 OK\r\n\r\n\u{0}\u{1}", "HTTP/1.1 200 OK\r\n\r\n" + "{\"version\":1,\"x\":\"" + String(repeating: "x", count: 5000) + "\"}",
    ]
    for text in broken {
      #expect(throws: ConnectionCheckProtocol.Failure.unusable, "\(text.prefix(60))") { try Self.answer(text) }
    }
    #expect(throws: ConnectionCheckProtocol.Failure.busy(retryAfter: 120)) { try Self.answer("HTTP/1.1 429 Too Many\r\nRetry-After: 120\r\n\r\n") }
    #expect(throws: ConnectionCheckProtocol.Failure.busy(retryAfter: 3600)) { try Self.answer("HTTP/1.1 503 Busy\r\nRetry-After: 99999\r\n\r\n") }
    #expect(throws: ConnectionCheckProtocol.Failure.status(500)) { try Self.answer("HTTP/1.1 500 Oops\r\n\r\n") }
  }

  @Test func readsWithinItsLimits() async throws {
    let line = StrangerLine()
    let body = #"{"version":1,"tcp":"refused"}"#
    line.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8))
    #expect(try await ConnectionCheckProtocol.read(from: line).tcp == .refused)

    // Without a length, the answer ends where the service closes.
    let closing = StrangerLine()
    closing.feed(Data("HTTP/1.1 200 OK\r\n\r\n{\"version\":1,\"utp\":\"reached\"}".utf8))
    closing.close()
    #expect(try await ConnectionCheckProtocol.read(from: closing).utp == .reached)

    let endless = StrangerLine()
    endless.feed(Data(repeating: 0x61, count: 20_000))
    await #expect(throws: ConnectionCheckProtocol.Failure.unusable) { try await ConnectionCheckProtocol.read(from: endless) }

    let huge = StrangerLine()
    huge.feed(Data("HTTP/1.1 200 OK\r\nContent-Length: 999999\r\n\r\n".utf8))
    await #expect(throws: ConnectionCheckProtocol.Failure.unusable) { try await ConnectionCheckProtocol.read(from: huge) }
  }

  @Test func countsNetworksNotVoices() {
    #expect(AddressTally(counts: ["203.0.113.9": 3], total: 3).leader(atLeast: 3) == "203.0.113.9")
    #expect(AddressTally(counts: ["203.0.113.9": 2], total: 2).leader(atLeast: 3) == nil)
    #expect(AddressTally(counts: ["203.0.113.9": 4, "198.51.100.1": 3], total: 7).leader(atLeast: 3) == nil)
    #expect(TorrentSession.isReachableAddress("203.0.113.9"))
    #expect(!TorrentSession.isReachableAddress("100.64.0.1") && !TorrentSession.isReachableAddress("10.0.0.1"))
    #expect(TorrentSession.isReachableAddress("2001:db8::1") && !TorrentSession.isReachableAddress("fd00::1"))
  }
}
