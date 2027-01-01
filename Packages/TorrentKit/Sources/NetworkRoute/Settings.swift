import Foundation

/// The ways the privacy settings offer for a kind of traffic, without what each one needs: which interface, which proxy.
public enum RouteWay: String, Sendable, Hashable, CaseIterable, Identifiable {
  case direct, vpn, interface, proxy, off

  public var id: String { rawValue }

  public var name: String {
    switch self {
    case .direct: String(localized: "Direct")
    case .vpn: String(localized: "Only through the VPN")
    case .interface: String(localized: "Only through one network")
    case .proxy: String(localized: "Through the proxy")
    case .off: String(localized: "Off")
    }
  }
}

extension RouteChoice {
  public var way: RouteWay {
    switch self {
    case .direct: .direct
    case .vpn: .vpn
    case .interface: .interface
    case .proxy: .proxy
    case .off: .off
    }
  }

  /// In words, with the interface's name where there is one.
  public var title: String {
    if case .interface(let identity) = self { return String(localized: "Only through “\(identity.name)”") }
    return way.name
  }
}

extension NetworkChoice {
  /// How Swirl reaches a proxy, in words.
  public var title: String {
    switch self {
    case .automatic: String(localized: "Automatically")
    case .vpn: String(localized: "Only through the VPN")
    case .interface(let identity): String(localized: "Only through “\(identity.name)”")
    }
  }
}

extension ProxyServer.Kind {
  /// The names are the protocols' own, the same in every language.
  public var name: String {
    switch self {
    case .socks5: "SOCKS5"
    case .http: "HTTP"
    case .https: "HTTPS"
    }
  }

  /// The port that proxies of this kind usually have.
  public var usualPort: UInt16 {
    switch self {
    case .socks5: 1080
    case .http: 8080
    case .https: 443
    }
  }
}

extension DeviceInterface {
  /// What it is, in words, for picking one.
  public var mediumName: String {
    if vpnEvidence == .system { return String(localized: "VPN") }
    switch medium {
    case .wifi: return String(localized: "Wi-Fi")
    case .wired: return String(localized: "Ethernet")
    case .cellular: return String(localized: "Mobile data")
    case .tunnel: return String(localized: "Tunnel")
    case .loopback, .other: return String(localized: "Other network")
    }
  }

  /// "Wi-Fi (en0)": the system's own name stays, because it's what other apps and the system's settings show.
  public var title: String { "\(mediumName) (\(name))" }
}

/// Why an exception wasn't added.
public enum RouteExceptionProblem: Sendable, Hashable, CustomStringConvertible {
  case unreadable, tooMany, everything

  public var description: String {
    switch self {
    case .unreadable: String(localized: "Enter a name such as nas.local, a domain such as *.home.arpa, an address, or a network such as 192.168.1.0/24.")
    case .tooMany: String(localized: "There can be at most \(RouteRules.exceptionLimit) exceptions.")
    case .everything: String(localized: "That would let all traffic go directly. Choose Direct for everything instead.")
    }
  }
}

/// What the privacy settings change, in the words of their switches. What they set is what `RouteRules` keeps, so the apps save
/// nothing else, and Android changes the same values through the bridge.
extension RouteRules {
  /// How many exceptions there may be: each one is compared with every connection's destination.
  public static let exceptionLimit = 64

  /// "Only through the VPN", the simple switch: everything goes only through the VPN, or reaches its proxy only that way.
  public var isOnlyVPN: Bool {
    get {
      switch everything {
      case .vpn: true
      case .proxy: proxy?.network == .vpn
      default: false
      }
    }
    set {
      if case .proxy = everything, proxy != nil {
        if newValue { proxy?.network = .vpn } else if proxy?.network == .vpn { proxy?.network = .automatic }
      } else if newValue {
        everything = .vpn
      } else if everything == .vpn {
        everything = .direct
      }
    }
  }

  /// Kinds that Advanced sends another way while the simple switch says only the VPN. The pages point them out, because
  /// they're what leaves outside the VPN.
  public var kindsOutsideVPN: [TrafficKind] {
    guard isOnlyVPN else { return [] }
    return TrafficKind.allCases.filter { kind in
      switch kinds[kind] {
      case .direct?: true
      case .interface(let identity)?: !identity.isVPN
      case .proxy?: proxy?.network != .vpn
      case .vpn?, .off?, nil: false
      }
    }
  }

  /// One way for every kind of a group, or nil when they go different ways, as Advanced shows it. Nil inside means "like
  /// everything".
  public func choice(of group: TrafficGroup) -> RouteChoice?? {
    let choices = group.kinds.map { kinds[$0] }
    guard let first = choices.first, choices.allSatisfy({ $0 == first }) else { return nil }
    return .some(first)
  }

  /// Whether devices on the local network, such as a NAS at home, may always be reached directly.
  public var allowsLocalNetwork: Bool {
    get { exceptions.contains(.localNetwork) }
    set {
      exceptions.removeAll { $0 == .localNetwork }
      if newValue { exceptions.insert(.localNetwork, at: 0) }
    }
  }

  /// Adds what a person typed, such as `nas.local`, `*.home.arpa` or `192.168.1.0/24`, and says why not if it can't. One that's
  /// there already counts as added.
  @discardableResult
  public mutating func addException(_ text: String) -> RouteExceptionProblem? {
    guard text.utf8.count <= 300, let exception = RouteException(parsing: text) else { return .unreadable }
    if case .network(let network) = exception, network.prefix == 0 { return .everything }
    guard !exceptions.contains(exception) else { return nil }
    guard exceptions.count < Self.exceptionLimit else { return .tooMany }
    exceptions.append(exception)
    return nil
  }

  /// As the settings keep it: what the person typed, and what Android sends, within the limits. A network of every address
  /// would let everything go around the route, so it's left out, and so are exceptions twice or beyond the limit.
  public var tidied: RouteRules {
    var rules = self
    var seen: Set<RouteException> = []
    rules.exceptions = exceptions.filter { exception in
      if case .network(let network) = exception, network.prefix == 0 { return false }
      return seen.insert(exception).inserted
    }
    rules.exceptions = Array(rules.exceptions.prefix(Self.exceptionLimit))
    return rules
  }

  /// The rules with the proxy's password from the encrypted store. Without one, a proxy that asks for a sign-in isn't there yet,
  /// so what goes through it waits instead of trying without.
  public func withPassword(_ password: String?) -> RouteRules {
    var rules = self
    guard let proxy, !proxy.username.isEmpty else { return rules }
    rules.proxy = password.map(proxy.withPassword)
    return rules
  }

  /// Whether any kind goes through the proxy, so that its settings matter.
  public var usesProxy: Bool { everything == .proxy || kinds.values.contains(.proxy) }
}

/// What the privacy settings show about the route now: which way each group of traffic goes, which interface is the VPN, and
/// what waits or is off, with why. The apps make it again whenever the route changes.
public struct RouteOverview: Sendable, Hashable {
  public struct Line: Sendable, Hashable, Identifiable {
    public let group: TrafficGroup
    /// The way of the group's first kind, which the others follow unless Advanced says otherwise.
    public let decision: RouteDecision
    /// Some kind of the group waits, such as for the VPN.
    public let isWaiting: Bool

    public var id: String { group.rawValue }

    public var isOff: Bool { if case .off = decision { true } else { false } }

    /// "Through the VPN “utun4”", or why it waits or is off.
    public var summary: String { RouteOverview.summary(of: decision) }
  }

  public var lines: [Line] = []
  /// The way each kind goes now, for what can't ask the router itself, such as Kotlin's own connections on Android.
  public var decisions: [TrafficKind: RouteDecision] = [:]
  /// The interface the route takes as the VPN now, or why there's none.
  public var vpn: Result<DeviceInterface, RouteWait> = .failure(.lookingForNetworks)
  /// What could be the VPN, for the person to pick from when that isn't clear.
  public var candidates: [DeviceInterface] = []
  /// The interfaces that can carry traffic now, for "only through one network".
  public var interfaces: [DeviceInterface] = []

  public init() {}

  public init(router: NetworkRouter) {
    let known = router.interfaces
    for kind in TrafficKind.allCases { decisions[kind] = router.decide(for: kind) }
    lines = TrafficGroup.allCases.map { group in
      let decision = decisions[group.kinds[0]] ?? .direct
      let isWaiting = group.kinds.contains { if case .waiting = decisions[$0] { true } else { false } }
      return Line(group: group, decision: decision, isWaiting: isWaiting)
    }
    interfaces = known.filter(\.isUsable)
    candidates = interfaces.filter { $0.vpnEvidence != .none }
    // Once the system said there are no networks, that's no VPN, not still looking.
    vpn = router.vpn
  }

  /// Nothing waits.
  public var isReady: Bool { !lines.contains(where: \.isWaiting) }

  /// The first reason something waits, in words: what the pages and the notification say.
  public var waitingMessage: String? {
    for line in lines where line.isWaiting {
      for kind in line.group.kinds {
        if case .waiting(let why) = decisions[kind] { return why.description }
      }
    }
    return nil
  }

  /// The way in words.
  public static func summary(of decision: RouteDecision) -> String {
    switch decision {
    case .direct: return String(localized: "Direct")
    case .interface(let binding):
      let name = binding.name
      return binding.interface.vpnEvidence == .none ? String(localized: "Only through “\(name)”") : String(localized: "Through the VPN “\(name)”")
    case .proxy(let proxy):
      let server = proxy.server
      let address = RouteHost(server.host)?.authority(server.port) ?? "\(server.host):\(server.port)"
      return String(localized: "Through the proxy \(address)")
    case .off(let why): return why.description
    case .waiting(let why): return why.description
    }
  }
}

extension RouteProbe.Report {
  /// The time to connect, in whole milliseconds.
  public var milliseconds: Int? { delay.map { Int(($0 / .milliseconds(1)).rounded()) } }
}

extension RouteProbe.UDPResult {
  public var works: Bool { if case .works = self { true } else { false } }

  /// In words, for the Test's result.
  public var summary: String {
    switch self {
    case .works(let address?): String(localized: "Works, seen from \(address.description)")
    case .works(nil): String(localized: "Works")
    case .refused: ProxyError.udpRefused.errorDescription ?? ""
    case .off(let why): why.description
    case .noAnswer: String(localized: "No answer. UDP may not get through this way.")
    case .failed(let why): why
    }
  }
}
