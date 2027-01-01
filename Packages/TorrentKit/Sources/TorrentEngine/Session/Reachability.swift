import Foundation

/// The answer to "can others reach me?", for every app: one line each for the port, the router, IPv4, IPv6, the DHT,
/// uTP and a proxy or VPN, each good, limited or not working, with why and what to do.
///
/// It's judged again with every refresh from what this device can tell by itself (`ReachabilitySigns`), and from the
/// connection check's service when the person asks it to try (`ConnectionCheckStatus`): see TorrentSession+Reachability.swift.
/// Only what was seen counts as shown. A router that says the port is open makes it likely, not certain.
public struct Reachability: Sendable, Hashable {
  public enum Verdict: String, Sendable, Codable, Hashable, CaseIterable, Comparable {
    case good
    /// It works only in part, or it isn't shown yet.
    case limited
    case notWorking

    public static func < (lhs: Verdict, rhs: Verdict) -> Bool { lhs.rank < rhs.rank }

    private var rank: Int {
      switch self {
      case .good: 0
      case .limited: 1
      case .notWorking: 2
      }
    }

    /// In words, for those who don't see the symbol beside it.
    public var name: String {
      switch self {
      case .good: String(localized: "Good")
      case .limited: String(localized: "Limited")
      case .notWorking: String(localized: "Not working")
      }
    }
  }

  /// What a line is about, in the order the lines come.
  public enum Topic: String, Sendable, Codable, Hashable, CaseIterable {
    case port, router, ipv4, ipv6, dht, utp, route

    public var title: String {
      switch self {
      case .port: String(localized: "Port")
      case .router: String(localized: "Router")
      case .ipv4: "IPv4"
      case .ipv6: "IPv6"
      case .dht: "DHT"
      case .utp: "uTP"
      case .route: String(localized: "Proxy or VPN")
      }
    }
  }

  public struct Line: Sendable, Hashable, Identifiable {
    public var topic: Topic
    public var verdict: Verdict
    /// What it is now, short, such as the port or the outside address.
    public var value: String?
    /// Why it's good, limited or not working.
    public var reason: String
    /// What to do about it, if there's something.
    public var nextStep: String?

    public init(topic: Topic, verdict: Verdict, value: String? = nil, reason: String, nextStep: String? = nil) {
      self.topic = topic
      self.verdict = verdict
      self.value = value
      self.reason = reason
      self.nextStep = nextStep
    }

    public var id: Topic { topic }
    public var title: String { topic.title }
  }

  /// One for each topic, in their order. Empty until the session first looked.
  public var lines: [Line] = []
  /// The answer in one sentence, and how good it is.
  public var verdict: Verdict = .limited
  public var summary = ""
  /// Where others see this device, where independent sources agree on it.
  public var outsideIPv4: String?
  public var outsideIPv6: String?
  /// The check from outside, with its button.
  public var check = ConnectionCheckStatus()

  public init() {}

  public func line(_ topic: Topic) -> Line? { lines.first { $0.topic == topic } }
}

/// The connection check from outside: a service that the person asks to connect back, over IPv4 and IPv6 each. Without a
/// service in the build configuration it isn't offered.
public struct ConnectionCheckStatus: Sendable, Hashable {
  public enum Outcome: String, Sendable, Codable, Hashable {
    /// Swirl's own listener got the service's connection with this check's token.
    case reached
    case notReached
    /// Something else answered on the port, such as another device that the router forwards it to.
    case answeredElsewhere
    case notTested
  }

  /// What the check found for one kind of address.
  public struct Result: Sendable, Hashable {
    public var family: AddressFamily
    /// The address the service saw, which is where it tried to reach this device.
    public var address: String?
    /// The TCP port it tried there: the one others over this kind of address are told, which over IPv4 can be the router's.
    public var port: UInt16?
    public var tcp: Outcome = .notTested
    public var utp: Outcome = .notTested
    public var dht: Outcome = .notTested
    /// Why this kind of address couldn't be checked, if it couldn't.
    public var problem: String?
    public var date: Date

    public init(family: AddressFamily, date: Date) {
      self.family = family
      self.date = date
    }
  }

  /// A service is configured, so the button is shown.
  public var isAvailable = false
  public var isRunning = false
  /// Why it can't run now, such as through a proxy.
  public var unavailableReason: String?
  /// The last check's results, IPv4 first.
  public var results: [Result] = []
  public var finishedAt: Date?
  /// It runs again at the earliest then, so that nobody asks the service again and again.
  public var nextAllowed: Date?

  public init() {}

  public var canRun: Bool { isAvailable && !isRunning && unavailableReason == nil }

  /// Why the last check didn't get an answer for some kind of address, in words people can read.
  public var problem: String? {
    var problems: [String] = []
    for problem in results.compactMap(\.problem) where !problems.contains(problem) { problems.append(problem) }
    return problems.isEmpty ? nil : problems.joined(separator: " ")
  }
}

/// How many networks name each address as this device's, as one kind of source says: DHT nodes, peers or trackers.
struct AddressTally: Sendable, Hashable {
  var counts: [String: Int] = [:]
  /// Everyone who said something, also about other addresses.
  var total = 0

  /// The address most of them name, if enough do and they clearly agree.
  func leader(atLeast needed: Int) -> String? {
    guard let best = counts.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }), best.value >= needed,
      best.value * 3 >= total * 2
    else { return nil }
    return best.key
  }
}

/// Everything the connection check judges from, at one moment. The session gathers it (TorrentSession+Reachability.swift);
/// tests make it by hand.
struct ReachabilitySigns: Sendable, Hashable {
  /// The way connections from and to peers go now.
  enum Way: Sendable, Hashable {
    case direct
    /// Only through this interface, which isn't a VPN's.
    case interface(String)
    /// Only through this VPN.
    case vpn(String)
    case proxy
    /// Not at all, or not yet, and why.
    case off(String)
    case waiting(String)
  }

  var now: Date
  /// Since when the port, the network and the route are what they are now. What was seen before says nothing anymore.
  var since: Date
  /// Since when a transfer has run without a break, if one runs: only then do others have a reason to connect.
  var runningSince: Date?
  /// The listening port on this device.
  var port: UInt16
  var isListening: Bool
  /// The shared UDP socket is open on the port, for one kind of address at least.
  var hasUDP: Bool
  var way: Way = .direct
  /// The system sends everything through a VPN by itself.
  var systemVPN = false
  var mapping = PortMappingStatus()
  var contacts = NetworkSignals()
  var isNetworkAvailable = true
  /// This device's addresses toward the internet: `ipv6` only if it's a global one.
  var ipv4: String?
  var ipv6: String?
  var dhtIsOn = true
  /// Why the route doesn't let the DHT go now, if it doesn't.
  var dhtProblem: SessionRoute.Problem?
  var dhtNodes = 0
  var dhtReadOnly = false
  /// What DHT nodes, peers and trackers say this device's address is, for each kind of address.
  var dhtSays: [AddressFamily: AddressTally] = [:]
  var peersSay: [AddressFamily: AddressTally] = [:]
  var trackersSay: [AddressFamily: AddressTally] = [:]
  var usesUTP = true
  var utp = UTPStatus()
  var check = ConnectionCheckStatus()
}

extension Reachability {
  /// A stranger who reached this device within this long counts as a sign for now.
  static let recent: TimeInterval = 30 * 60
  /// After transfers ran this long without anyone reaching this device, that counts as a sign too.
  static let patience: TimeInterval = 10 * 60
  /// A check from outside counts this long, while the port, the network and the route stay the same.
  static let checkLifetime: TimeInterval = 30 * 60

  static func judge(_ signs: ReachabilitySigns) -> Reachability {
    let judge = ReachabilityJudge(signs: signs)
    var result = Reachability()
    result.lines = [judge.portLine, judge.routerLine, judge.ipv4Line, judge.ipv6Line, judge.dhtLine, judge.utpLine, judge.routeLine]
    (result.verdict, result.summary) = judge.summary(result.lines)
    result.outsideIPv4 = judge.outside(.ipv4).agreed
    result.outsideIPv6 = judge.outside(.ipv6).agreed
    result.check = signs.check
    result.check.unavailableReason = judge.whyNoCheck
    return result
  }
}

/// The rules, one line at a time.
private struct ReachabilityJudge {
  let signs: ReachabilitySigns

  // MARK: Signs

  /// The port as others over IPv4 are told it: the router's while it forwards one.
  var announcedPort: String { String(toldPort(over: .ipv4)) }
  var udpPort: String { String(signs.mapping.phase == .open ? signs.mapping.outsideUDPPort ?? signs.mapping.outsidePort ?? signs.port : signs.port) }

  /// The TCP port as others over `family` are told it: over IPv4 the router's while it forwards one, over IPv6 the local one,
  /// which the router's firewall opens as it is.
  func toldPort(over family: AddressFamily) -> UInt16 {
    family == .ipv4 && signs.mapping.phase == .open ? signs.mapping.outsidePort ?? signs.port : signs.port
  }

  /// Nothing listens: through a proxy, or while connections from peers are off or wait.
  var isClosedByRoute: Bool {
    switch signs.way {
    case .proxy, .off, .waiting: true
    case .direct, .interface, .vpn: false
    }
  }

  /// The VPN that Swirl may only use, if it may only use one.
  var vpnName: String? {
    if case .vpn(let name) = signs.way { return name }
    return nil
  }

  /// Someone reached this device this way, from outside the local network, recently and since things are as they are.
  func contact(_ way: NetworkSignals.Contact.Way, _ family: AddressFamily?) -> Bool {
    guard let date = signs.contacts.latest(way, family: family) else { return false }
    return date >= signs.since && signs.now.timeIntervalSince(date) < Reachability.recent
  }

  /// The check's result for this kind of address, while it still counts.
  func checked(_ family: AddressFamily) -> ConnectionCheckStatus.Result? {
    signs.check.results.last {
      $0.family == family && $0.problem == nil && $0.date >= signs.since && signs.now.timeIntervalSince($0.date) < Reachability.checkLifetime
    }
  }

  func reachedByTCP(_ family: AddressFamily) -> Bool { checked(family)?.tcp == .reached || contact(.tcp, family) }

  func reachedByUDP(_ family: AddressFamily) -> Bool {
    let check = checked(family)
    return check?.utp == .reached || check?.dht == .reached || contact(.utp, family) || contact(.dht, family)
  }

  func reached(_ family: AddressFamily) -> Bool { reachedByTCP(family) || reachedByUDP(family) }

  /// Transfers ran long enough that nobody reaching this device means something.
  var hasWaited: Bool {
    guard let running = signs.runningSince else { return false }
    return signs.now.timeIntervalSince(max(running, signs.since)) >= Reachability.patience
  }

  var ipv4Kind: IPv4Kind { IPv4Kind(signs.ipv4) }

  /// Where others see this device, as independent sources say: the check, the router, DHT nodes, peers, trackers, and for
  /// IPv6 or a public IPv4 the device's own address. One source alone isn't enough, except the check, which tried it.
  func outside(_ family: AddressFamily) -> (agreed: String?, router: String?) {
    var router: String?
    if family == .ipv4, let said = signs.mapping.outsideAddress, IPv4Kind(said) == .public { router = said }
    if let checked = checked(family)?.address { return (checked, router) }
    var named: [String: Int] = [:]
    if let router { named[router, default: 0] += 1 }
    if let own = family == .ipv4 ? (ipv4Kind == .public ? signs.ipv4 : nil) : signs.ipv6 { named[own, default: 0] += 1 }
    if let dht = signs.dhtSays[family]?.leader(atLeast: 3) { named[dht, default: 0] += 1 }
    if let peers = signs.peersSay[family]?.leader(atLeast: 2) { named[peers, default: 0] += 1 }
    if let trackers = signs.trackersSay[family]?.leader(atLeast: 1) { named[trackers, default: 0] += 1 }
    let best = named.filter { $0.value >= 2 }.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }
    return (best?.key, router)
  }

  /// The router says one public address and others agree on another: something between them changes it.
  var addressChangedBeyondRouter: (router: String, seen: String)? {
    let found = outside(.ipv4)
    guard let router = found.router, signs.mapping.phase == .open, !signs.mapping.isInsideVPN else { return nil }
    // Others than the router itself have to agree: the check, or two of DHT nodes, peers and trackers.
    var others: [String: Int] = [:]
    if let checked = checked(.ipv4)?.address { others[checked, default: 0] += 2 }
    if let dht = signs.dhtSays[.ipv4]?.leader(atLeast: 3) { others[dht, default: 0] += 1 }
    if let peers = signs.peersSay[.ipv4]?.leader(atLeast: 2) { others[peers, default: 0] += 1 }
    if let trackers = signs.trackersSay[.ipv4]?.leader(atLeast: 1) { others[trackers, default: 0] += 1 }
    guard let seen = others.filter({ $0.value >= 2 }).max(by: { $0.value < $1.value })?.key, seen != router, IPv4Kind(seen) == .public else {
      return nil
    }
    return (router, seen)
  }

  // MARK: Lines

  var portLine: Reachability.Line {
    let port = String(signs.port)
    let value = signs.port == 0 ? nil : port
    switch signs.way {
    case .proxy:
      return line(
        .port, .notWorking, value, String(localized: "Nobody can reach Swirl through a proxy, so no port is opened."),
        String(localized: "If others should reach Swirl, let peers go directly or through the VPN on the Privacy page."))
    case .off(let why): return line(.port, .notWorking, value, why)
    case .waiting(let why): return line(.port, .limited, value, why)
    case .direct, .interface, .vpn: break
    }
    guard signs.isListening else {
      return line(
        .port, .notWorking, value, String(localized: "Swirl couldn’t open port \(port). Another app may use it."),
        String(localized: "Choose another port, or press Random."))
    }
    guard signs.hasUDP else {
      return line(
        .port, .limited, value, String(localized: "Swirl listens on port \(port) for TCP, but couldn’t open UDP there, so the DHT and uTP can’t be reached."),
        String(localized: "Choose another port, or press Random."))
    }
    return line(.port, .good, value, String(localized: "Swirl listens on port \(port) for TCP and UDP."))
  }

  var routerLine: Reachability.Line {
    let mapping = signs.mapping
    let wayIn = String(localized: "Others reached Swirl over IPv4, so the way in is open.")
    switch ipv4Kind {
    case .missing:
      let why = String(localized: "This network has no IPv4, so there’s no port to forward. Over IPv6, the router’s firewall decides.")
      switch mapping.ipv6 {
      case .open, .unfiltered: return line(.router, .good, nil, why)
      case .closed: return line(.router, .notWorking, nil, why, ipv6FirewallAdvice)
      case nil: return line(.router, .limited, nil, why)
      }
    case .public:
      return line(.router, .good, nil, String(localized: "This device has a public address of its own, so no router has to forward the port."))
    case .translated: return line(.router, .notWorking, nil, translatedReason)
    case .shared:
      if reached(.ipv4) { return line(.router, .good, nil, wayIn) }
      return line(.router, .notWorking, nil, sharedAddressReason, sharedAddressAdvice)
    case .behindRouter: break
    }
    switch mapping.phase {
    case .open:
      if mapping.isInsideVPN { return line(.router, .good, mapping.outsideEndpoint, String(localized: "The VPN forwards port \(announcedPort) to Swirl.")) }
      if let notice = mapping.notice, !reached(.ipv4) { return line(.router, .limited, mapping.outsideEndpoint, notice.description) }
      if let changed = addressChangedBeyondRouter, !reached(.ipv4) {
        return line(
          .router, .limited, mapping.outsideEndpoint,
          String(localized: "The router says its outside address is \(changed.router), but others see \(changed.seen), so another device between them changes the address."),
          bridgeAdvice)
      }
      return line(.router, .good, mapping.outsideEndpoint, mapping.summary)
    case .failed:
      if reached(.ipv4) { return line(.router, .good, nil, wayIn) }
      return line(.router, .notWorking, nil, mapping.problem?.description ?? mapping.summary, mapping.problem?.advice)
    case .blocked:
      if reached(.ipv4) { return line(.router, .good, nil, wayIn) }
      return line(.router, .limited, nil, mapping.problem?.description ?? mapping.summary, mapping.problem?.advice)
    case .working: return line(.router, .limited, nil, mapping.summary)
    case .idle:
      if reached(.ipv4) { return line(.router, .good, nil, wayIn) }
      return line(.router, .limited, nil, mapping.summary)
    case .off:
      if reached(.ipv4) { return line(.router, .good, nil, wayIn) }
      return line(
        .router, .limited, nil, String(localized: "Port forwarding is off. Unless the port is forwarded in the router’s settings, others can’t reach Swirl over IPv4."),
        forwardByHand)
    }
  }

  var ipv4Line: Reachability.Line {
    let found = outside(.ipv4)
    let value = found.agreed ?? found.router ?? (ipv4Kind == .public ? signs.ipv4 : nil)
    switch ipv4Kind {
    case .missing: return line(.ipv4, .notWorking, nil, String(localized: "This network has no IPv4, so peers that only have IPv4 can’t reach Swirl."))
    case .translated: return line(.ipv4, .notWorking, nil, translatedReason)
    case .public, .behindRouter, .shared: break
    }
    if isClosedByRoute || !signs.isListening { return line(.ipv4, .notWorking, value, String(localized: "Nothing listens now, so nobody can reach Swirl.")) }
    if let result = checked(.ipv4), let verdict = checkedLine(.ipv4, result, value: value) { return verdict }
    if reachedByTCP(.ipv4) { return line(.ipv4, .good, value, cameIn("IPv4")) }
    if reachedByUDP(.ipv4) { return line(.ipv4, .limited, value, onlyUDP("IPv4"), tcpAdvice) }
    switch signs.mapping.notice {
    case .anotherRouter:
      return line(
        .ipv4, .notWorking, value, String(localized: "Another router sits in front of yours, so others can’t reach Swirl over IPv4."), bridgeAdvice)
    case .sharedAddress: return line(.ipv4, .notWorking, value, sharedAddressReason, sharedAddressAdvice)
    case nil: break
    }
    if ipv4Kind == .shared { return line(.ipv4, .notWorking, value, sharedAddressReason, sharedAddressAdvice) }
    if addressChangedBeyondRouter != nil {
      // Some routers say an address that's out of date, so this only makes it likely.
      return line(
        .ipv4, .limited, value, String(localized: "Another device between the router and the internet seems to keep others out over IPv4."), bridgeAdvice)
    }
    // Through a VPN, others only come in where the VPN forwards a port.
    if vpnName != nil || signs.systemVPN, !(signs.mapping.isInsideVPN && signs.mapping.phase == .open) {
      if hasWaited {
        return line(
          .ipv4, .notWorking, value,
          String(localized: "Nobody has reached Swirl through the VPN while transfers ran, so it probably doesn’t forward a port."),
          PortMappingProblem.vpnInUse.advice)
      }
      return line(.ipv4, .limited, value, String(localized: "Nobody has reached Swirl over IPv4 yet."), PortMappingProblem.vpnInUse.advice)
    }
    let isOpen = (signs.mapping.phase == .open) || ipv4Kind == .public
    if isOpen {
      return line(.ipv4, .limited, value, String(localized: "The port is open, but nobody has reached Swirl over IPv4 yet."), checkAdvice ?? waitAdvice)
    }
    if hasWaited {
      return line(
        .ipv4, .notWorking, value, String(localized: "Nobody has reached Swirl over IPv4 while transfers ran, so the router probably keeps others out."),
        routerLine.nextStep ?? forwardByHand)
    }
    return line(.ipv4, .limited, value, String(localized: "Nobody has reached Swirl over IPv4 yet."), checkAdvice ?? waitAdvice)
  }

  var ipv6Line: Reachability.Line {
    let found = outside(.ipv6)
    let value = found.agreed ?? signs.ipv6
    guard signs.ipv6 != nil else { return line(.ipv6, .notWorking, nil, String(localized: "This network has no IPv6 address for this device.")) }
    if isClosedByRoute || !signs.isListening { return line(.ipv6, .notWorking, value, String(localized: "Nothing listens now, so nobody can reach Swirl.")) }
    if let result = checked(.ipv6), let verdict = checkedLine(.ipv6, result, value: value) { return verdict }
    if reachedByTCP(.ipv6) { return line(.ipv6, .good, value, cameIn("IPv6")) }
    if reachedByUDP(.ipv6) { return line(.ipv6, .limited, value, onlyUDP("IPv6"), ipv6FirewallAdvice) }
    // Another of this device's own addresses, such as a temporary one, is in the same /64. Another network is translation.
    if let own = signs.ipv6, let seen = found.agreed, NetworkKey(seen) != NetworkKey(own) {
      return line(
        .ipv6, .limited, value, String(localized: "Others see this device at \(seen), not at its own address, so the network translates IPv6 addresses."),
        ipv6FirewallAdvice)
    }
    switch signs.mapping.ipv6 {
    case .open, .unfiltered:
      return line(
        .ipv6, .limited, value, String(localized: "The router’s firewall lets others in over IPv6, but nobody has reached Swirl that way yet."),
        checkAdvice ?? waitAdvice)
    case .closed: return line(.ipv6, .notWorking, value, String(localized: "The router’s IPv6 firewall keeps others out."), ipv6FirewallAdvice)
    case nil:
      if hasWaited {
        return line(
          .ipv6, .limited, value,
          String(localized: "This device has an IPv6 address, but nobody has reached it while transfers ran. The router’s firewall may keep others out."),
          signs.mapping.phase == .off ? String(localized: "Turn on port forwarding, which opens the router’s IPv6 firewall where it can.") : ipv6FirewallAdvice)
      }
      return line(.ipv6, .limited, value, String(localized: "This device has an IPv6 address, but nobody has reached Swirl over it yet."), checkAdvice ?? waitAdvice)
    }
  }

  var dhtLine: Reachability.Line {
    let value = signs.dhtIsOn ? String(localized: "Nodes: \(signs.dhtNodes)") : nil
    guard signs.dhtIsOn else {
      return line(
        .dht, .limited, nil, String(localized: "The DHT is off, so others find Swirl only through trackers and peer exchange."),
        String(localized: "Turn it on on the Privacy page if you like."))
    }
    if let problem = signs.dhtProblem { return line(.dht, problem.isWaiting ? .limited : .notWorking, value, problem.message) }
    guard signs.hasUDP else {
      return line(
        .dht, .notWorking, value, String(localized: "The DHT needs UDP on the listening port, which Swirl couldn’t open."),
        String(localized: "Choose another port, or press Random."))
    }
    guard signs.dhtNodes > 0 else {
      guard signs.now.timeIntervalSince(signs.since) >= 120 else { return line(.dht, .limited, value, String(localized: "The DHT is looking for nodes.")) }
      return line(
        .dht, .notWorking, value, String(localized: "The DHT hasn’t found any nodes, so UDP may not get through on this network."),
        String(localized: "Check that no firewall blocks UDP for Swirl."))
    }
    if signs.dhtReadOnly {
      return line(
        .dht, .limited, value, String(localized: "On mobile data or while saving power, the DHT only asks and answers no one, so others don’t find Swirl through it."))
    }
    if contact(.dht, nil) { return line(.dht, .good, value, String(localized: "Other nodes reached Swirl by themselves, so UDP gets in.")) }
    return line(.dht, .limited, value, String(localized: "The DHT knows nodes, but none has reached Swirl by itself yet."), udpForwardAdvice)
  }

  var utpLine: Reachability.Line {
    let value = signs.utp.connections > 0 ? String(localized: "Connections: \(signs.utp.connections)") : nil
    guard signs.usesUTP else {
      return line(
        .utp, .limited, nil, String(localized: "Only TCP is used, so peers that only speak uTP can’t connect."),
        String(localized: "Choose “TCP and uTP” on the Advanced page."))
    }
    if let problem = signs.utp.problem { return line(.utp, signs.utp.isWaiting ? .limited : .notWorking, value, problem) }
    if isClosedByRoute || !signs.isListening { return line(.utp, .notWorking, value, String(localized: "Nothing listens now, so nobody can reach Swirl.")) }
    let results = AddressFamily.allCases.compactMap(checked)
    if results.contains(where: { $0.utp == .reached }) {
      return line(.utp, .good, value, String(localized: "The connection check reached Swirl over uTP from outside."))
    }
    if contact(.utp, nil) { return line(.utp, .good, value, String(localized: "Others connected to Swirl over uTP in the last half hour.")) }
    if results.contains(where: { $0.utp == .notReached || $0.utp == .answeredElsewhere }) {
      return line(
        .utp, .notWorking, value, String(localized: "The connection check couldn’t reach Swirl over uTP, so UDP doesn’t get in."),
        String(localized: "Forward UDP port \(udpPort) too, not only TCP."))
    }
    if signs.mapping.phase == .open, signs.mapping.hasTCP, !signs.mapping.hasUDP {
      return line(
        .utp, .limited, value, String(localized: "The router only forwards TCP, so others can’t reach Swirl over uTP."),
        String(localized: "Forward UDP port \(udpPort) too, not only TCP."))
    }
    return line(.utp, .limited, value, String(localized: "Nobody has connected to Swirl over uTP yet."))
  }

  var routeLine: Reachability.Line {
    switch signs.way {
    case .proxy:
      return line(
        .route, .notWorking, nil, String(localized: "Connections go through a proxy, which nobody can reach Swirl through."),
        String(localized: "If others should reach Swirl, let peers go directly or through the VPN on the Privacy page."))
    case .off(let why): return line(.route, .notWorking, nil, why)
    case .waiting(let why): return line(.route, .limited, nil, why)
    case .interface(let name): return line(.route, .good, name, String(localized: "Connections only go through \(name), with nothing in between."))
    case .direct where !signs.systemVPN: return line(.route, .good, nil, String(localized: "Nothing in between: no proxy and no VPN."))
    case .direct, .vpn: break
    }
    let name = vpnName
    if signs.mapping.isInsideVPN, signs.mapping.phase == .open {
      return line(.route, .good, name, String(localized: "The VPN forwards port \(announcedPort) to Swirl."))
    }
    if reached(.ipv4) || reached(.ipv6) { return line(.route, .good, name, String(localized: "Others reached Swirl through the VPN.")) }
    let why =
      name == nil
      ? String(localized: "Everything goes through a VPN, so others reach Swirl only if the VPN forwards a port to it.")
      : String(localized: "Swirl only uses the VPN, so others reach it only if the VPN forwards a port to it.")
    return line(.route, .limited, name, why, PortMappingProblem.vpnInUse.advice)
  }

  /// A line from the check's result, or nil when it didn't test TCP, so that the signs decide.
  func checkedLine(_ family: AddressFamily, _ result: ConnectionCheckStatus.Result, value: String?) -> Reachability.Line? {
    let topic: Reachability.Topic = family == .ipv4 ? .ipv4 : .ipv6
    // The port it tried, which over IPv4 can be the router's and over IPv6 is the local one.
    let port = result.port ?? toldPort(over: family)
    let address = result.address.map { PeerAddress(host: $0, port: port).description } ?? String(port)
    // Someone who reached this device after the check shows more than the check did.
    if result.tcp != .reached, let date = signs.contacts.latest(.tcp, family: family), date > result.date { return nil }
    switch result.tcp {
    case .reached: return line(topic, .good, value, String(localized: "The connection check reached Swirl at \(address) from outside."))
    case .notReached:
      let advice: String =
        if family == .ipv6 {
          ipv6FirewallAdvice
        } else if signs.mapping.phase == .open {
          String(localized: "Look for a second router or a firewall in front of this one.")
        } else {
          routerLine.nextStep ?? forwardByHand
        }
      return line(topic, .notWorking, value, String(localized: "The connection check couldn’t reach Swirl at \(address) from outside."), advice)
    case .answeredElsewhere:
      return line(
        topic, .notWorking, value, String(localized: "Something else answers at \(address): the router may forward the port to another device."),
        String(localized: "Check the port forwarding in the router’s settings, or choose another port."))
    case .notTested: return nil
    }
  }

  // MARK: Next steps

  var forwardByHand: String {
    String(localized: "Turn on “Open the port on my router automatically”, or forward port \(String(signs.port)) for TCP and UDP in the router’s settings.")
  }

  var ipv6FirewallAdvice: String { String(localized: "Let others in on port \(String(signs.port)) in the router’s IPv6 firewall settings.") }

  var tcpAdvice: String { String(localized: "Forward TCP port \(announcedPort) too, not only UDP.") }

  var bridgeAdvice: String { String(localized: "Open the port on the other router too, or put one of them in bridge mode.") }

  var translatedReason: String { String(localized: "This network reaches IPv4 only through a translator, so nobody can reach Swirl over IPv4.") }

  func cameIn(_ family: String) -> String { String(localized: "Others reached Swirl over \(family) in the last half hour.") }

  func onlyUDP(_ family: String) -> String { String(localized: "Others reach Swirl over \(family) by UDP, but nobody has connected by TCP yet.") }

  var sharedAddressReason: String {
    String(localized: "Your provider shares one IPv4 address between customers, so others can’t reach Swirl over IPv4.")
  }

  var sharedAddressAdvice: String { String(localized: "Ask your provider for a public IPv4 address. Swirl still connects to others.") }

  var udpForwardAdvice: String? {
    guard signs.mapping.phase == .open, signs.mapping.hasTCP, !signs.mapping.hasUDP else { return nil }
    return String(localized: "Forward UDP port \(udpPort) too, not only TCP.")
  }

  /// While nothing is shown yet: the check from outside settles it, where it's offered.
  var checkAdvice: String? {
    guard signs.check.isAvailable, !signs.check.isRunning, whyNoCheck == nil else { return nil }
    return String(localized: "Check from outside to be sure.")
  }

  var waitAdvice: String? {
    signs.runningSince == nil
      ? String(localized: "Swirl can tell once a transfer runs.") : String(localized: "Swirl can tell more once transfers have run for a few minutes.")
  }

  var whyNoCheck: String? {
    guard signs.check.isAvailable else { return nil }
    switch signs.way {
    case .proxy: return String(localized: "Nobody can reach Swirl through a proxy, so there’s nothing to check.")
    case .off(let why), .waiting(let why): return why
    case .direct, .interface, .vpn: break
    }
    // IPv4 through a translator can't be reached from outside, so only IPv6 is left there.
    let canAsk = signs.ipv6 != nil || (signs.ipv4 != nil && ipv4Kind != .translated)
    guard signs.isNetworkAvailable, canAsk else { return String(localized: "There’s no network to check from.") }
    guard signs.isListening else { return String(localized: "Swirl isn’t listening, so there’s nothing to check.") }
    if let next = signs.check.nextAllowed, next > signs.now, !signs.check.isRunning { return String(localized: "Wait a moment before checking again.") }
    return nil
  }

  // MARK: The answer

  func summary(_ lines: [Reachability.Line]) -> (Reachability.Verdict, String) {
    let unreachable = String(localized: "Others can’t reach Swirl, but Swirl still connects to them.")
    if isClosedByRoute || !signs.isListening { return (.notWorking, unreachable) }
    let v4 = reached(.ipv4), v6 = reached(.ipv6)
    if v4, v6 { return (.good, String(localized: "Others can reach Swirl over IPv4 and IPv6.")) }
    if v4 || v6 {
      let family = v4 ? "IPv4" : "IPv6"
      return (.good, String(localized: "Others can reach Swirl over \(family)."))
    }
    let families = lines.filter { $0.topic == .ipv4 || $0.topic == .ipv6 }
    if families.allSatisfy({ $0.verdict == .notWorking }) { return (.notWorking, unreachable) }
    // The router opened the way in for a kind of address that nothing speaks against.
    let v4Likely = (signs.mapping.phase == .open || ipv4Kind == .public) && lines.first { $0.topic == .ipv4 }?.verdict == .limited
    let v6Likely = (signs.mapping.ipv6 == .open || signs.mapping.ipv6 == .unfiltered) && lines.first { $0.topic == .ipv6 }?.verdict == .limited
    if v4Likely || v6Likely { return (.limited, String(localized: "Others can probably reach Swirl, but nobody has shown it yet.")) }
    return (.limited, String(localized: "It isn’t known yet whether others can reach Swirl."))
  }

  private func line(_ topic: Reachability.Topic, _ verdict: Reachability.Verdict, _ value: String?, _ reason: String, _ next: String? = nil)
    -> Reachability.Line
  {
    Reachability.Line(topic: topic, verdict: verdict, value: value, reason: reason, nextStep: next)
  }
}

/// What an IPv4 address of this device toward the internet says about the way in.
enum IPv4Kind: Sendable, Hashable {
  /// There's no IPv4 on this network.
  case missing
  /// Others can reach it as it is.
  case `public`
  /// A local network's (RFC 1918), behind a router that has to forward the port.
  case behindRouter
  /// From the range that providers share between customers (RFC 6598), as on many mobile networks.
  case shared
  /// IPv4 that a translator makes from IPv6 on this device (RFC 7335, 192.0.0.0/29), as on IPv6-only mobile networks.
  case translated

  init(_ host: String?) {
    guard let host, let bytes = IPv4Bytes(host), bytes.count == 4 else {
      self = .missing
      return
    }
    if bytes[0] == 192, bytes[1] == 0, bytes[2] == 0, bytes[3] < 8 {
      self = .translated
    } else if Gateways.isSharedIPv4(bytes) {
      self = .shared
    } else if Gateways.isPrivateIPv4(bytes) || (bytes[0] == 169 && bytes[1] == 254) || bytes[0] == 127 || bytes[0] == 0 {
      self = .behindRouter
    } else {
      self = .public
    }
  }
}
