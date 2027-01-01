import Foundation
import Network
import OSLog
import Synchronization

/// Where routers are asked, and how long for. The real values are those of RFC 6886, RFC 6887 and UPnP; tests point them at
/// simulated routers on this device.
struct PortMappingEnvironment: Sendable {
  struct Timing: Sendable {
    /// What's asked for: two hours.
    var lifetime: UInt32 = 7200
    /// PCP and NAT-PMP: the first wait for an answer, which doubles with each try (RFC 6886 starts at 250 ms).
    var firstWait: Duration = .milliseconds(250)
    var attempts = 4
    /// How long a UPnP search waits for answers.
    var searchTime: Duration = .seconds(3)
    var httpTimeout: Duration = .seconds(6)
    /// How often the router is asked between renewals whether it still has what it had.
    var check: Duration = .seconds(300)
    /// After a failure it's tried again after these, the last one from then on.
    var retries: [Duration] = [.seconds(120), .seconds(300), .seconds(900), .seconds(1800), .seconds(3600)]
    /// A renewal without an answer is tried again this soon, until the lease runs out.
    var renewalRetry: Duration = .seconds(30)
    var shortestRenewal: Duration = .seconds(2)
    /// How long mappings stay after the last transfer stopped, so that a short pause doesn't remove them.
    var idleGrace: Duration = .seconds(120)
    /// Announcements of a restart count at most this often, whoever sends them.
    var announcementGap: Duration = .seconds(10)
  }

  /// PCP's and NAT-PMP's servers listen here, and announce a restart there (RFC 6886, RFC 6887).
  var serverPort: UInt16 = 5351
  var announcePort: UInt16 = 5350
  /// The group announcements go to. Nil hears only what's sent to this device, as in tests.
  var announceGroup: String? = "224.0.0.1"
  /// SSDP, UPnP's search.
  var ssdpPort: UInt16 = 1900
  var ssdpGroup = "239.255.255.250"
  var knownDescriptions = UPnPDiscovery.knownDescriptions
  var timing = Timing()
  /// Finds the router, and the VPN's server inside a tunnel: the network's own, or a simulated one in tests.
  var findRouter: @Sendable (NetworkState, NetworkInterface?, NWInterface?) -> RouterChoice? = Gateways.router
  var findTunnelServer: @Sendable (NetworkState, NetworkInterface, NWInterface?) -> RouterChoice? = Gateways.tunnelServer
  /// Whether the kind of network in use counts: none on mobile data, and only the VPN's server while the system sends everything
  /// through a VPN. Tests run on any network, so they leave it out.
  var readsDeviceInterfaces = true
}

/// What's remembered between runs for each network: the outside port that worked, and PCP's nonces, without which Swirl
/// couldn't renew or remove its own mappings after a restart.
struct PortMappingMemory: Sendable, Codable, Hashable {
  struct Network: Sendable, Codable, Hashable {
    var key: String
    var port: UInt16?
    var nonces: [String: Data] = [:]
    var used: Date
  }

  var networks: [Network] = []
  static let networkLimit = 16, nonceLimit = 8

  func port(for key: String) -> UInt16? { networks.first { $0.key == key }?.port.flatMap { $0 == 0 ? nil : $0 } }

  func nonce(for key: String, _ label: String) -> Data? {
    networks.first { $0.key == key }?.nonces[label].flatMap { $0.count == 12 ? $0 : nil }
  }

  mutating func update(_ key: String, _ change: (inout Network) -> Void) {
    var network = networks.first { $0.key == key } ?? Network(key: key, used: .now)
    let before = network.nonces
    change(&network)
    network.used = .now
    if network.nonces.count > Self.nonceLimit {
      // What was just set is for what's open now, and stays. Of the others, as many go as it takes.
      let older = network.nonces.keys.filter { before[$0] == network.nonces[$0] }.sorted()
      for label in older.prefix(network.nonces.count - Self.nonceLimit) { network.nonces[label] = nil }
    }
    networks.removeAll { $0.key == key }
    networks.insert(network, at: 0)
    if networks.count > Self.networkLimit { networks.removeLast(networks.count - Self.networkLimit) }
  }

  static func label(_ transport: NetworkRequest.Transport, _ family: AddressFamily, _ port: UInt16) -> String {
    "\(transport.rawValue)\(family == .ipv4 ? 4 : 6)-\(port)"
  }
}

/// Opens the listening port on the router: PCP first, then NAT-PMP, then UPnP IGD 2 and 1, for TCP and UDP, and the
/// router's IPv6 firewall where there is one. It asks for two hours, renews at half of what it got, and at once when the
/// router's epoch shows that it restarted. Everything is removed again when the port changes, the last transfer stops, the
/// feature is turned off, the network changes, or Swirl quits. It opens nothing while only a VPN or a proxy may be used,
/// except inside the VPN by NAT-PMP when the person allows that.
actor PortMapper {
  /// What the session wants, each time it looks.
  struct Wish: Sendable, Equatable {
    var settings: PortMappingSettings
    var localPort: UInt16
    var isListening: Bool
    /// A transfer runs that peers could connect to.
    var isRunning: Bool
  }

  /// What's read at once from anywhere: the status, and the ports to announce.
  struct Published: Sendable {
    var status = PortMappingStatus()
    /// The local port that the outside ports forward to.
    var localPort: UInt16 = 0
    /// The router's outside ports for IPv4, while they're open. IPv6 has none of its own: its firewall opens the local port.
    var tcp: UInt16?
    var udp: UInt16?
  }

  struct Plan: Sendable, Hashable {
    var localPort: UInt16
    var router: RouterChoice
  }

  /// A mapping the router keeps for Swirl now.
  struct Held: Sendable, Hashable {
    enum Way: Sendable, Hashable {
      case pcp(server: PeerAddress, nonce: Data)
      case natPMP(server: PeerAddress)
      case upnp(IGDService, isPermanent: Bool)
      case pinhole(IGDService, id: String)
    }

    var way: Way
    var transport: NetworkRequest.Transport
    var family: AddressFamily
    var routerKey: String
    /// The address of this device that it forwards to.
    var client: String
    var localPort: UInt16
    var outsidePort: UInt16
    /// When it's renewed, and when the router lets it go without that. Nil for one the router keeps for good.
    var renewAt: ContinuousClock.Instant?
    var expiresAt: ContinuousClock.Instant?

    var method: PortMappingProtocol {
      switch way {
      case .pcp: .pcp
      case .natPMP: .natPMP
      case .upnp, .pinhole: .upnp
      }
    }

    /// Two that the router counts as the same mapping.
    func isSame(as other: Held) -> Bool {
      method == other.method && transport == other.transport && family == other.family && routerKey == other.routerKey && client == other.client
        && localPort == other.localPort
    }
  }

  /// What's known about the router of the plan, for the status.
  private struct Seen: Sendable {
    var routerKey: String?
    var outsideAddress: String?
    var upnp: UPnPDiscovery.Found?
    var hasSearched = false
    var ipv6: PortMappingIPv6?
  }

  private enum Decision {
    case map(Plan)
    case none(PortMappingStatus.Phase, PortMappingProblem?)
  }

  private enum Attempt {
    case opened
    /// Nothing answered.
    case silent
    /// The server only speaks NAT-PMP.
    case onlyNATPMP
    case failed(PortMappingProblem, Duration?)
  }

  private enum Renewal {
    case renewed(Held)
    case noAnswer
    case lost
  }

  static let memoryKey = "portMapping.memory"

  nonisolated let published = Locked(Published())
  private let factory: NetworkFactory
  private var environment = PortMappingEnvironment()
  private let logger = Logger(subsystem: "Swirl", category: "PortMapping")
  private var memory = PortMappingMemory()
  private var portChanged: (@Sendable () -> Void)?
  private var follow: (@Sendable (UInt16?) -> Void)?
  private var save: (@Sendable (Data) -> Void)?

  private var plan: Plan?
  private var generation = 0
  private var worker: Task<Void, Never>?
  private var held: [Held] = []
  /// Asked for, but stopped before the answer came: the router may have opened them all the same, so they're removed too.
  private var unanswered: [Held] = []
  private var seen = Seen()
  private var epochs: [PeerAddress: EpochWatch] = [:]
  /// An epoch showed that the router lost what it had.
  private var forgotten = false
  /// A renewal lost one mapping, or one ran out: it's asked for again, and the others stay as they are.
  private var isIncomplete = false
  private var idleSince: ContinuousClock.Instant?
  private var isStopped = false
  private var announcements: UDPSocket?
  /// Woken by a router's announcement.
  private let wakeups = ChangeSignal()
  private var routerCache: (state: NetworkState, binding: NetworkInterface?, at: ContinuousClock.Instant, choice: RouterChoice?)?
  private var follows: [ContinuousClock.Instant] = []
  private var hasFollowed = false
  private var lastWish: Wish?

  init(factory: NetworkFactory) { self.factory = factory }

  // MARK: Reading from anywhere

  nonisolated var status: PortMappingStatus { published.withLock { $0.status } }

  /// The port to announce for `transport` to others over `family`. Over IPv4 it's the router's while it forwards one to
  /// `local`, which can be another number when the local one was taken there. Over IPv6 it's always `local`: the router only
  /// opens its firewall for that port and changes nothing. Trackers, the DHT, the extension handshake, the DHT's PORT message
  /// and the connection check each say the one of the kind of address they go over; Local Peer Discovery the local one.
  nonisolated func announcedPort(_ transport: NetworkRequest.Transport, over family: AddressFamily, local: UInt16) -> UInt16 {
    guard family == .ipv4 else { return local }
    return published.withLock { published in
      guard published.localPort == local, local != 0 else { return local }
      return (transport == .tcp ? published.tcp : published.udp) ?? local
    }
  }

  /// Whether the router says it forwards a port to `local` over IPv4, for either transport, so that it's announced as it is.
  nonisolated func isForwarding(local: UInt16) -> Bool {
    published.withLock { $0.localPort == local && local != 0 && ($0.tcp != nil || $0.udp != nil) }
  }

  // MARK: The session

  func use(_ environment: PortMappingEnvironment) { self.environment = environment }

  /// What was remembered from earlier runs. Something that can't be read is left out.
  func load(_ data: Data?) {
    guard let data, data.count < 64 * 1024, let saved = try? JSONDecoder().decode(PortMappingMemory.self, from: data) else { return }
    memory = saved
  }

  /// - Parameters:
  ///   - portChanged: The ports to announce changed.
  ///   - follow: The VPN opened another port, which Swirl should listen on, or nil to go back to the port of the settings.
  ///   - save: What to remember for the next run.
  func setHandlers(
    portChanged: @escaping @Sendable () -> Void, follow: @escaping @Sendable (UInt16?) -> Void, save: @escaping @Sendable (Data) -> Void
  ) {
    self.portChanged = portChanged
    self.follow = follow
    self.save = save
  }

  /// Brings what's open on the router to what the session wants now. Cheap when nothing changed, so it's called often.
  func want(_ wish: Wish) {
    guard !isStopped else { return }
    lastWish = wish
    if hasFollowed, !wish.settings.isEnabled || !wish.settings.allowsInsideVPN {
      hasFollowed = false
      follow?(nil)
    }
    switch decide(wish) {
    case .map(let new):
      idleSince = nil
      if new != plan { begin(new) }
    case .none(let phase, let problem):
      if phase == .idle, plan != nil {
        // A short pause between transfers keeps what's open.
        let now = ContinuousClock.now
        let since = idleSince ?? now
        idleSince = since
        if now - since < environment.timing.idleGrace { return }
      }
      idleSince = nil
      if plan != nil || !held.isEmpty { end() }
      publish(phase, problem: problem)
    }
  }

  /// "Try again": asks the router at once, from the start.
  func retry() {
    guard !isStopped else { return }
    seen = Seen()
    routerCache = nil
    idleSince = nil
    if let plan {
      begin(plan)
    } else if let lastWish {
      want(lastWish)
    }
  }

  /// Removes everything from the router. Nothing is opened afterwards.
  func shutdown() async {
    guard !isStopped else { return }
    isStopped = true
    let previous = worker
    previous?.cancel()
    generation += 1
    worker = nil
    plan = nil
    closeAnnouncements()
    // What's open goes at once, while the worker stops. Whatever it still got from the router before it stopped goes after it.
    let entries = held
    held = []
    await removing(entries, quickly: true)
    await previous?.value
    let late = held + unanswered
    held = []
    unanswered = []
    await removing(late, quickly: true)
    publish(.off, problem: nil)
  }

  // MARK: Deciding

  private func decide(_ wish: Wish) -> Decision {
    guard wish.settings.isEnabled else { return .none(.off, nil) }
    guard wish.isRunning, wish.isListening, wish.localPort != 0 else { return .none(.idle, nil) }
    let state = factory.monitor.current
    guard state.isAvailable else { return .none(.blocked, .noRouter) }
    // Others reach Swirl the way its listener is allowed to go. A port on the router that it can't take connections from, or
    // that would show where this device is while everything else hides it, isn't opened.
    var binding: NetworkInterface?
    switch factory.portMappingPermission() {
    case .notAllowed(let why): return .none(.blocked, .notAllowed(why))
    case .allowed(let interface): binding = interface
    }
    // Only through the VPN: its own server is the only one that may be asked.
    let isRequired = binding?.kind == .other
    var tunnel = isRequired ? binding : nil
    if isRequired { binding = nil }
    let used = binding ?? state.interfaces.first
    // The system can send everything through a VPN of its own accord. Its server is then the only one that could open a port.
    if environment.readsDeviceInterfaces, tunnel == nil, binding == nil, let used, used.kind == .other { tunnel = used }
    if let tunnel {
      guard wish.settings.allowsInsideVPN else { return .none(.blocked, isRequired ? .onlyThroughVPN : .vpnInUse) }
      guard let server = environment.findTunnelServer(state, tunnel, factory.systemInterface(for: tunnel)) else {
        return .none(.failed, .vpnNoAnswer)
      }
      return .map(Plan(localPort: wish.localPort, router: server))
    }
    if environment.readsDeviceInterfaces, used?.kind == .cellular { return .none(.blocked, .mobileData) }
    guard let router = router(in: state, through: binding) else { return .none(.failed, .noRouter) }
    return .map(Plan(localPort: wish.localPort, router: router))
  }

  /// The router of the network in use, read again when the network changed and otherwise every 15 seconds.
  private func router(in state: NetworkState, through binding: NetworkInterface?) -> RouterChoice? {
    let now = ContinuousClock.now
    if let cache = routerCache, cache.state == state, cache.binding == binding, now - cache.at < .seconds(15) { return cache.choice }
    let choice = environment.findRouter(state, binding, binding.flatMap { factory.systemInterface(for: $0) })
    routerCache = (state, binding, now, choice)
    return choice
  }

  // MARK: Working

  private func begin(_ new: Plan) {
    let previous = worker
    previous?.cancel()
    generation += 1
    let generation = self.generation
    if seen.routerKey != new.router.key { seen = Seen(routerKey: new.router.key) }
    plan = new
    publish(.working, problem: nil)
    worker = Task { [weak self] in
      await previous?.value
      await self?.work(new, generation: generation)
    }
  }

  private func end() {
    let previous = worker
    previous?.cancel()
    generation += 1
    plan = nil
    closeAnnouncements()
    worker = Task { [weak self] in
      await previous?.value
      await self?.removeEverything()
    }
  }

  private func removeEverything() async {
    let entries = held + unanswered
    held = []
    unanswered = []
    await removing(entries, quickly: false)
  }

  private func work(_ plan: Plan, generation: Int) async {
    // What was opened for something else, such as another port or another network, goes first. Inside a VPN, the port the VPN
    // opened is the one Swirl moved to, and stays.
    var kept: [Held] = [], stale: [Held] = []
    for var entry in held {
      if entry.routerKey == plan.router.key, entry.client == clientAddress(of: plan, entry.family), entry.localPort == plan.localPort {
        kept.append(entry)
      } else if plan.router.isInsideVPN, entry.routerKey == plan.router.key, entry.outsidePort == plan.localPort {
        entry.localPort = plan.localPort
        kept.append(entry)
      } else {
        stale.append(entry)
      }
    }
    held = kept
    stale += unanswered
    unanswered = []
    await removing(stale, quickly: false)
    guard self.generation == generation, !Task.isCancelled else { return }
    openAnnouncements(for: plan)
    var failures = 0
    while self.generation == generation, !Task.isCancelled {
      switch await establish(plan, generation: generation) {
      case .opened:
        failures = 0
        await keep(plan, generation: generation)
      case .silent, .onlyNATPMP:
        // Only when another plan took over.
        return
      case .failed(let problem, let hint):
        guard self.generation == generation, !Task.isCancelled else { return }
        let retries = environment.timing.retries
        let wait = hint ?? (retries.isEmpty ? .seconds(300) : retries[min(failures, retries.count - 1)])
        failures += 1
        logger.notice("Port forwarding failed: \(problem.description, privacy: .private)")
        publish(.failed, problem: problem, nextTry: Date.now.addingTimeInterval(Self.seconds(wait)))
        // An announcement of the router, such as after a restart, is a reason to try again sooner.
        let mark = wakeups.generation
        await wakeups.wait(after: mark, atMost: wait)
      }
    }
  }

  /// Asks the router for everything the plan needs, by the first way that works.
  private func establish(_ plan: Plan, generation: Int) async -> Attempt {
    // While something stays open, so does the status: the ports that others were told are still right.
    if !held.contains(where: { $0.routerKey == plan.router.key && $0.family == .ipv4 }) { publish(.working, problem: nil) }
    forgotten = false
    isIncomplete = false
    var problems: [PortMappingProblem] = []
    var hint: Duration?
    var isOpen = false
    func note(_ attempt: Attempt) {
      switch attempt {
      case .opened: isOpen = true
      case .silent, .onlyNATPMP: break
      case .failed(let problem, let wait):
        problems.append(problem)
        hint = hint ?? wait
      }
    }
    if plan.router.isInsideVPN {
      // Only NAT-PMP, as the person allowed, to the VPN's server.
      let attempt = await viaNATPMP(plan, attempts: environment.timing.attempts, generation: generation)
      if case .silent = attempt { problems.append(.vpnNoAnswer) }
      note(attempt)
    } else {
      let pcp = await viaPCP(plan, family: .ipv4, generation: generation)
      note(pcp)
      guard self.generation == generation else { return .silent }
      if !isOpen {
        // A server that said nothing to PCP is hardly there at all, so NAT-PMP gets less time then.
        var attempts = environment.timing.attempts
        if case .silent = pcp { attempts = min(2, attempts) }
        note(await viaNATPMP(plan, attempts: attempts, generation: generation))
      }
      guard self.generation == generation else { return .silent }
      if !isOpen { note(await viaUPnP(plan, generation: generation)) }
      guard self.generation == generation else { return .silent }
      if plan.router.ipv6Router != nil { seen.ipv6 = await openIPv6(plan, generation: generation) }
    }
    guard self.generation == generation, !Task.isCancelled else { return .silent }
    guard isOpen else { return .failed(Self.mostTelling(problems), hint) }
    remember(plan)
    publish(.open, problem: nil)
    if plan.router.isInsideVPN { followIfNeeded(plan) }
    return .opened
  }

  /// The problem that says most, of several ways that failed.
  private static func mostTelling(_ problems: [PortMappingProblem]) -> PortMappingProblem {
    func rank(_ problem: PortMappingProblem) -> Int {
      switch problem {
      case .refused: 9
      case .routerFull: 8
      case .routerOffline: 7
      case .portsTaken: 6
      case .notAllowed: 5
      case .broken: 4
      case .vpnNoAnswer: 3
      default: 1
      }
    }
    return problems.max { rank($0) < rank($1) } ?? .noAnswer
  }

  // MARK: PCP

  private func viaPCP(_ plan: Plan, family: AddressFamily, generation: Int) async -> Attempt {
    let router = plan.router
    let client = clientAddress(of: plan, family)
    guard let host = family == .ipv4 ? router.address : router.ipv6Router, !client.isEmpty else { return .silent }
    let server = PeerAddress(host: host, port: environment.serverPort)
    let socket: RouterSocket
    do {
      // PCP checks that a request comes from the address it names, so over IPv6 it has to leave from the one others see.
      socket = try RouterSocket(server: server, source: family == .ipv6 ? client : nil, factory: factory)
    } catch {
      return .failed(Self.problem(for: error), nil)
    }
    defer { socket.close() }
    var suggested = family == .ipv4 ? memory.port(for: router.key) ?? plan.localPort : plan.localPort
    var count = 0
    for transport in [NetworkRequest.Transport.tcp, .udp] {
      let label = PortMappingMemory.label(transport, family, plan.localPort)
      let nonce = memory.nonce(for: router.key, label) ?? Data.random(count: 12)
      let answer = await Self.pcpMap(
        socket, nonce: nonce, transport: transport, internalPort: plan.localPort, suggested: suggested, lifetime: environment.timing.lifetime,
        client: client, family: family, timing: environment.timing)
      switch answer {
      case nil:
        if Task.isCancelled {
          unanswered.append(
            Held(
              way: .pcp(server: server, nonce: nonce), transport: transport, family: family, routerKey: router.key, client: client,
              localPort: plan.localPort, outsidePort: suggested, lease: environment.timing.lifetime, timing: environment.timing))
        }
        return count > 0 ? .opened : .silent
      case .onlyNATPMP?: return count > 0 ? .opened : .onlyNATPMP
      case .pcp(let response)?:
        checkEpoch(server, response.epoch)
        guard response.isSuccess, let map = response.map, response.lifetime > 0, map.externalPort != 0 else {
          if count > 0 { return .opened }
          return Self.failure(pcp: response)
        }
        memory.update(router.key) { $0.nonces[label] = nonce }
        add(
          Held(
            way: .pcp(server: server, nonce: nonce), transport: transport, family: family, routerKey: router.key, client: client,
            localPort: plan.localPort, outsidePort: map.externalPort, lease: response.lifetime, timing: environment.timing))
        if family == .ipv4 { seen.outsideAddress = map.externalAddress }
        if transport == .tcp { suggested = map.externalPort }
        count += 1
      }
      guard self.generation == generation else { return .opened }
    }
    return .opened
  }

  private static func pcpMap(
    _ socket: RouterSocket, nonce: Data, transport: NetworkRequest.Transport, internalPort: UInt16, suggested: UInt16, lifetime: UInt32, client: String,
    family: AddressFamily, timing: PortMappingEnvironment.Timing, attempts: Int? = nil
  ) async -> PCP.Answer? {
    guard
      let request = PCP.mapRequest(
        nonce: nonce, transport: transport, internalPort: internalPort, suggestedPort: suggested, lifetime: lifetime, client: client, family: family)
    else { return nil }
    let number = PCP.protocolNumber(transport)
    return try? await socket.exchange(request, attempts: attempts ?? timing.attempts, firstWait: timing.firstWait) { data -> PCP.Answer? in
      guard let answer = PCP.parse(data) else { return nil }
      guard case .pcp(let response) = answer else { return answer }
      guard response.opcode == PCP.Opcode.map.rawValue else { return nil }
      // An answer is only for this request if it repeats its nonce, protocol and port. One without them can only be a refusal.
      if let map = response.map {
        guard map.nonce == nonce, map.protocolNumber == number, map.internalPort == internalPort else { return nil }
      } else if response.isSuccess {
        return nil
      }
      return answer
    }
  }

  private static func failure(pcp response: PCP.Response) -> Attempt {
    // How long the server expects the error to last, within reason.
    let wait: Duration? = response.lifetime > 0 ? .seconds(Int(min(max(response.lifetime, 30), 3600))) : nil
    switch PCP.Result(rawValue: response.result) {
    case .notAuthorized?: return .failed(.refused(.pcp), wait)
    case .networkFailure?: return .failed(.routerOffline, wait)
    case .noResources?, .userExceededQuota?: return .failed(.routerFull, wait)
    case .cannotProvideExternal?: return .failed(.portsTaken, wait)
    case .unsupportedVersion?: return .onlyNATPMP
    default: return .failed(.broken(.pcp, Int(response.result)), nil)
    }
  }

  // MARK: NAT-PMP

  private func viaNATPMP(_ plan: Plan, attempts: Int, generation: Int) async -> Attempt {
    let router = plan.router
    let server = PeerAddress(host: router.address, port: environment.serverPort)
    let socket: RouterSocket
    do { socket = try RouterSocket(server: server, factory: factory) } catch { return .failed(Self.problem(for: error), nil) }
    defer { socket.close() }
    let timing = environment.timing
    // The outside address first: it also says whether a NAT-PMP server is there at all.
    guard let address = await Self.natPMP(socket, NATPMP.addressRequest(), opcode: 0, internalPort: nil, attempts: attempts, timing: timing) else {
      return .silent
    }
    checkEpoch(server, address.epoch)
    guard address.isSuccess else { return Self.failure(natPMP: address) }
    seen.outsideAddress = address.externalAddress
    var suggested = router.isInsideVPN ? plan.localPort : memory.port(for: router.key) ?? plan.localPort
    var count = 0
    for transport in [NetworkRequest.Transport.tcp, .udp] {
      let request = NATPMP.mapRequest(transport: transport, internalPort: plan.localPort, suggestedPort: suggested, lifetime: timing.lifetime)
      guard
        let answer = await Self.natPMP(
          socket, request, opcode: transport == .udp ? 1 : 2, internalPort: plan.localPort, attempts: timing.attempts, timing: timing)
      else {
        if Task.isCancelled {
          unanswered.append(
            Held(
              way: .natPMP(server: server), transport: transport, family: .ipv4, routerKey: router.key, client: router.localAddress,
              localPort: plan.localPort, outsidePort: suggested, lease: timing.lifetime, timing: timing))
        }
        return count > 0 ? .opened : .silent
      }
      checkEpoch(server, answer.epoch)
      guard answer.isSuccess, let external = answer.externalPort, external != 0, let lease = answer.lifetime, lease > 0 else {
        return count > 0 ? .opened : Self.failure(natPMP: answer)
      }
      add(
        Held(
          way: .natPMP(server: server), transport: transport, family: .ipv4, routerKey: router.key, client: router.localAddress,
          localPort: plan.localPort, outsidePort: external, lease: lease, timing: timing))
      if transport == .tcp { suggested = external }
      count += 1
      guard self.generation == generation else { return .opened }
    }
    return .opened
  }

  private static func natPMP(
    _ socket: RouterSocket, _ request: Data, opcode: UInt8, internalPort: UInt16?, attempts: Int, timing: PortMappingEnvironment.Timing
  ) async -> NATPMP.Response? {
    try? await socket.exchange(request, attempts: attempts, firstWait: timing.firstWait) { data -> NATPMP.Response? in
      guard let response = NATPMP.parse(data), response.opcode == opcode else { return nil }
      // Some VPN services don't repeat the internal port, and say 0.
      if let internalPort, response.isSuccess, let port = response.internalPort, port != internalPort, port != 0 { return nil }
      return response
    }
  }

  private static func failure(natPMP response: NATPMP.Response) -> Attempt {
    switch NATPMP.Result(rawValue: response.result) {
    case .notAuthorized?: return .failed(.refused(.natPMP), nil)
    case .networkFailure?: return .failed(.routerOffline, nil)
    case .outOfResources?: return .failed(.routerFull, nil)
    case .unsupportedVersion?: return .silent
    default: return .failed(.broken(.natPMP, Int(response.result)), nil)
    }
  }

  // MARK: UPnP

  private func upnpDevice(_ plan: Plan, generation: Int) async -> UPnPDiscovery.Found? {
    if seen.hasSearched, seen.routerKey == plan.router.key { return seen.upnp }
    let found = await UPnPDiscovery.find(router: plan.router.address, environment: environment, factory: factory)
    guard self.generation == generation else { return found }
    seen.hasSearched = true
    seen.upnp = found
    return found
  }

  private func viaUPnP(_ plan: Plan, generation: Int) async -> Attempt {
    guard let found = await upnpDevice(plan, generation: generation) else { return .silent }
    let timing = environment.timing
    var problem: PortMappingProblem?
    for service in found.device.connections {
      guard self.generation == generation else { return .silent }
      let client = IGDClient(service: service, factory: factory, timeout: timing.httpTimeout)
      // A router can describe connections that aren't in use, such as PPP beside IP. The one with an outside address is.
      do {
        let outside = try await client.externalAddress()?.trimmingCharacters(in: .whitespaces)
        if let outside, IPv4Bytes(outside) != nil, outside != "0.0.0.0" {
          seen.outsideAddress = outside
        } else if found.device.connections.count > 1 {
          problem = problem ?? .routerOffline
          continue
        }
      } catch let fault as IGDClient.Fault {
        if fault.code == IGDClient.Code.notAuthorized {
          problem = .refused(.upnp)
        } else if problem == nil {
          problem = .broken(.upnp, fault.code)
        }
        continue
      } catch {
        problem = problem ?? .broken(.upnp, 0)
        // Its control may have moved, such as after a restart: the next try searches again.
        seen.hasSearched = false
        continue
      }
      await removeLeftovers(client, plan: plan)
      var candidates = [memory.port(for: plan.router.key) ?? plan.localPort, plan.localPort]
      while candidates.count < 8 { candidates.append(UInt16.random(in: 49152...65535)) }
      candidates = candidates.reduce(into: [UInt16]()) { if !$0.contains($1) { $0.append($1) } }
      var count = 0
      for transport in [NetworkRequest.Transport.tcp, .udp] {
        switch await upnpMap(client, transport: transport, plan: plan, candidates: candidates) {
        case .success(let result):
          var entry = Held(
            way: .upnp(service, isPermanent: result.isPermanent), transport: transport, family: .ipv4, routerKey: plan.router.key,
            client: plan.router.localAddress, localPort: plan.localPort, outsidePort: result.port, lease: timing.lifetime, timing: timing)
          if result.isPermanent {
            entry.renewAt = nil
            entry.expiresAt = nil
          }
          add(entry)
          // UDP on the same outside port, if it's free.
          if transport == .tcp { candidates = [result.port] + candidates.filter { $0 != result.port } }
          count += 1
        case .failure(let failure):
          problem = failure
        }
        guard self.generation == generation else { return count > 0 ? .opened : .silent }
      }
      if count > 0 { return .opened }
    }
    return .failed(problem ?? .noAnswer, nil)
  }

  private struct Mapped: Sendable {
    var port: UInt16
    var isPermanent: Bool
  }

  /// What asking for one port came to. Not `Result`: a problem isn't an `Error`.
  private enum MapOutcome: Sendable {
    case success(Mapped)
    case failure(PortMappingProblem)
  }

  /// Opens one of `candidates` for `transport`, the first that's free or Swirl's own. Another device's mapping is never replaced.
  private func upnpMap(_ client: IGDClient, transport: NetworkRequest.Transport, plan: Plan, candidates: [UInt16]) async
    -> MapOutcome
  {
    let local = plan.router.localAddress, lease = environment.timing.lifetime
    var problem = PortMappingProblem.portsTaken
    var usesAddAny = client.service.hasAddAny
    for port in candidates {
      // Many routers of IGD 1 would replace it without asking, so this asks first. Only Swirl's own is replaced: another of this
      // device's, such as a forwarding made by hand, would be gone once Swirl removes its own when it quits.
      do {
        if let entry = try await client.entry(port: port, transport: transport), !entry.isSwirls(on: local) { continue }
      } catch let fault as IGDClient.Fault where fault.code == IGDClient.Code.notAuthorized {
        return .failure(.refused(.upnp))
      } catch {
        // Some routers don't answer this for ports without a mapping. Adding it still can't take another device's port.
      }
      do {
        if usesAddAny {
          do {
            let reserved = try await client.addAny(external: port, internalPort: plan.localPort, client: local, transport: transport, lease: lease)
            return .success(Mapped(port: reserved, isPermanent: false))
          } catch let fault as IGDClient.Fault where fault.code == IGDClient.Code.invalidAction || fault.code == IGDClient.Code.optionalNotImplemented {
            usesAddAny = false
          }
        }
        try await client.add(external: port, internalPort: plan.localPort, client: local, transport: transport, lease: lease)
        return .success(Mapped(port: port, isPermanent: false))
      } catch let fault as IGDClient.Fault {
        switch fault.code {
        case IGDClient.Code.conflict, IGDClient.Code.conflictWithOtherMechanisms:
          problem = .portsTaken
        case IGDClient.Code.samePortValuesRequired:
          // Only the local port can work then. It's among the candidates.
          problem = .portsTaken
        case IGDClient.Code.onlyPermanentLeases:
          // Routers of IGD 1 that keep mappings only for good get one, which Swirl removes when it quits.
          do {
            try await client.add(external: port, internalPort: plan.localPort, client: local, transport: transport, lease: 0)
            return .success(Mapped(port: port, isPermanent: true))
          } catch {
            problem = .broken(.upnp, IGDClient.Code.onlyPermanentLeases)
          }
        case IGDClient.Code.notAuthorized: return .failure(.refused(.upnp))
        case IGDClient.Code.noPortMapsAvailable: return .failure(.routerFull)
        default: return .failure(.broken(.upnp, fault.code))
        }
      } catch {
        return .failure(.broken(.upnp, 0))
      }
    }
    return .failure(problem)
  }

  /// Removes Swirl's own mappings from an earlier run on this router: those with its name and this device's address that aren't
  /// for what's wanted now.
  private func removeLeftovers(_ client: IGDClient, plan: Plan) async {
    let local = plan.router.localAddress
    let preferred = memory.port(for: plan.router.key) ?? plan.localPort
    var index = 0
    for _ in 0..<48 {
      guard let entry = try? await client.entry(at: index) else { return }
      let isCurrent = held.contains { $0.routerKey == plan.router.key && $0.outsidePort == entry.externalPort && $0.transport == entry.transport }
      let isWanted = entry.internalPort == plan.localPort && entry.externalPort == preferred
      if entry.isSwirls(on: local), !isCurrent, !isWanted, let port = entry.externalPort, let transport = entry.transport {
        logger.info("Removing a port forwarding Swirl left on the router: \(Int(port), privacy: .public)")
        // The list moves up by one, so the same place is asked again.
        if (try? await client.delete(external: port, transport: transport)) != nil { continue }
      }
      index += 1
    }
  }

  // MARK: IPv6

  /// Opens the router's IPv6 firewall for the listening port: PCP, or else IGD 2's pinholes.
  private func openIPv6(_ plan: Plan, generation: Int) async -> PortMappingIPv6 {
    guard let address = plan.router.ipv6Address else { return .closed }
    let now = ContinuousClock.now
    let open = held.filter { $0.family == .ipv6 && $0.routerKey == plan.router.key && $0.client == address && ($0.expiresAt ?? now) >= now }
    if Set(open.map(\.transport)).count == 2 { return seen.ipv6 ?? .open }
    if case .opened = await viaPCP(plan, family: .ipv6, generation: generation) { return .open }
    guard self.generation == generation, let found = await upnpDevice(plan, generation: generation), let service = found.device.firewall else {
      return open.isEmpty ? .closed : .open
    }
    let client = IGDClient(service: service, factory: factory, timeout: environment.timing.httpTimeout)
    guard let status = try? await client.firewallStatus() else { return open.isEmpty ? .closed : .open }
    guard status.isEnabled else { return .unfiltered }
    guard status.allowsPinholes else { return .closed }
    var count = open.count
    // Only what isn't open yet: another pinhole for the same port would stay on the router, unknown, until its lease ends.
    for transport in [NetworkRequest.Transport.tcp, .udp] where !open.contains(where: { $0.transport == transport }) {
      guard self.generation == generation,
        let id = try? await client.addPinhole(client: address, port: plan.localPort, transport: transport, lease: environment.timing.lifetime)
      else { continue }
      add(
        Held(
          way: .pinhole(service, id: id), transport: transport, family: .ipv6, routerKey: plan.router.key, client: address, localPort: plan.localPort,
          outsidePort: plan.localPort, lease: environment.timing.lifetime, timing: environment.timing))
      count += 1
    }
    return count > 0 ? .open : .closed
  }

  // MARK: Keeping

  /// Renews what's open, and asks the router now and then whether it still has it. Returns when something was lost for good,
  /// so that it's opened again.
  private func keep(_ plan: Plan, generation: Int) async {
    let timing = environment.timing
    var lastCheck = ContinuousClock.now
    while self.generation == generation, !Task.isCancelled {
      let now = ContinuousClock.now
      let mine = held.filter { $0.routerKey == plan.router.key }
      guard mine.contains(where: { $0.family == .ipv4 }), !forgotten else { return lostEverything(plan) }
      var until = lastCheck + timing.check
      if let renewal = mine.compactMap(\.renewAt).min(), renewal < until { until = renewal }
      let mark = wakeups.generation
      if until > now { await wakeups.wait(after: mark, atMost: until - now) }
      guard self.generation == generation, !Task.isCancelled else { return }
      if wakeups.generation != mark || ContinuousClock.now >= lastCheck + timing.check {
        lastCheck = .now
        if await routerForgot(plan) { return lostEverything(plan) }
        guard self.generation == generation else { return }
      }
      await renewDue(plan, generation: generation)
      guard self.generation == generation else { return }
      if forgotten { return lostEverything(plan) }
      // Asked for again by the way that opened it: PCP's nonce, NAT-PMP's port and UPnP's own entry only renew what's still there.
      if isIncomplete {
        isIncomplete = false
        return
      }
      publish(.open, problem: nil)
    }
  }

  /// The router doesn't have Swirl's mappings anymore, such as after a restart. They're opened again at once.
  private func lostEverything(_ plan: Plan) {
    logger.notice("The router lost Swirl's port forwarding, so it's asked again")
    held.removeAll { $0.routerKey == plan.router.key }
    epochs = [:]
    forgotten = false
    isIncomplete = false
  }

  /// Whether the router lost what it had: its epoch says so, or the mapping isn't there or isn't Swirl's anymore.
  private func routerForgot(_ plan: Plan) async -> Bool {
    guard let first = held.first(where: { $0.routerKey == plan.router.key && $0.family == .ipv4 }) else { return true }
    let timing = environment.timing
    switch first.way {
    case .pcp(let server, _):
      guard let socket = try? RouterSocket(server: server, factory: factory) else { return false }
      defer { socket.close() }
      guard let request = PCP.announceRequest(client: first.client),
        let answer = try? await socket.exchange(request, attempts: 2, firstWait: timing.firstWait, accept: { data -> PCP.Response? in
          guard case .pcp(let response)? = PCP.parse(data), response.opcode == PCP.Opcode.announce.rawValue else { return nil }
          return response
        })
      else { return false }
      return checkEpoch(server, answer.epoch)
    case .natPMP(let server):
      guard let socket = try? RouterSocket(server: server, factory: factory) else { return false }
      defer { socket.close() }
      guard let answer = await Self.natPMP(socket, NATPMP.addressRequest(), opcode: 0, internalPort: nil, attempts: 2, timing: timing) else { return false }
      if answer.isSuccess, let address = answer.externalAddress { seen.outsideAddress = address }
      return checkEpoch(server, answer.epoch)
    case .upnp(let service, _):
      let client = IGDClient(service: service, factory: factory, timeout: timing.httpTimeout)
      do {
        guard let entry = try await client.entry(port: first.outsidePort, transport: first.transport) else { return true }
        if let outside = try? await client.externalAddress(), IPv4Bytes(outside) != nil { seen.outsideAddress = outside }
        return !RouterSocket.isSame(entry.internalClient, first.client) || entry.internalPort != first.localPort
      } catch is IGDClient.Fault {
        // A refusal says nothing about the mapping. The renewal will tell.
        return false
      } catch {
        // No answer at all: the router may have started again with its control on another port, as miniupnpd does. A new
        // search tells, and finding it elsewhere means its mappings went with the restart.
        seen.hasSearched = false
        guard let found = await upnpDevice(plan, generation: generation) else { return false }
        return !found.device.connections.contains(service)
      }
    case .pinhole:
      return false
    }
  }

  private func renewDue(_ plan: Plan, generation: Int) async {
    let timing = environment.timing
    for entry in held where entry.routerKey == plan.router.key {
      guard let renewAt = entry.renewAt, renewAt <= .now else { continue }
      let outcome = await renew(entry)
      guard self.generation == generation else { return }
      switch outcome {
      case .renewed(let updated):
        replace(entry, with: updated)
      case .noAnswer:
        if let expires = entry.expiresAt, expires <= .now {
          held.removeAll { $0 == entry }
          // What ran out is asked for again, rather than left closed while the rest stays open.
          isIncomplete = true
        } else {
          var later = entry
          later.renewAt = .now + timing.renewalRetry
          replace(entry, with: later)
        }
      case .lost:
        held.removeAll { $0 == entry }
        isIncomplete = true
      }
    }
  }

  private func renew(_ entry: Held) async -> Renewal {
    let timing = environment.timing
    switch entry.way {
    case .pcp(let server, let nonce):
      guard let socket = try? RouterSocket(server: server, source: entry.family == .ipv6 ? entry.client : nil, factory: factory) else { return .noAnswer }
      defer { socket.close() }
      let answer = await Self.pcpMap(
        socket, nonce: nonce, transport: entry.transport, internalPort: entry.localPort, suggested: entry.outsidePort, lifetime: timing.lifetime,
        client: entry.client, family: entry.family, timing: timing)
      guard case .pcp(let response)? = answer else { return answer == nil ? .noAnswer : .lost }
      checkEpoch(server, response.epoch)
      guard response.isSuccess, let map = response.map, response.lifetime > 0, map.externalPort != 0 else { return .lost }
      if entry.family == .ipv4 { seen.outsideAddress = map.externalAddress }
      return .renewed(entry.renewed(outsidePort: map.externalPort, lease: response.lifetime, timing: timing))
    case .natPMP(let server):
      guard let socket = try? RouterSocket(server: server, factory: factory) else { return .noAnswer }
      defer { socket.close() }
      let request = NATPMP.mapRequest(transport: entry.transport, internalPort: entry.localPort, suggestedPort: entry.outsidePort, lifetime: timing.lifetime)
      guard
        let answer = await Self.natPMP(
          socket, request, opcode: entry.transport == .udp ? 1 : 2, internalPort: entry.localPort, attempts: timing.attempts, timing: timing)
      else { return .noAnswer }
      checkEpoch(server, answer.epoch)
      guard answer.isSuccess, let external = answer.externalPort, external != 0, let lease = answer.lifetime, lease > 0 else { return .lost }
      return .renewed(entry.renewed(outsidePort: external, lease: lease, timing: timing))
    case .upnp(let service, let isPermanent):
      guard !isPermanent else { return .renewed(entry) }
      let client = IGDClient(service: service, factory: factory, timeout: timing.httpTimeout)
      do {
        // Adding Swirl's own mapping again only extends it.
        if service.hasAddAny {
          let port = try await client.addAny(
            external: entry.outsidePort, internalPort: entry.localPort, client: entry.client, transport: entry.transport, lease: timing.lifetime)
          return .renewed(entry.renewed(outsidePort: port, lease: timing.lifetime, timing: timing))
        }
        try await client.add(external: entry.outsidePort, internalPort: entry.localPort, client: entry.client, transport: entry.transport, lease: timing.lifetime)
        return .renewed(entry.renewed(outsidePort: entry.outsidePort, lease: timing.lifetime, timing: timing))
      } catch is IGDClient.Fault {
        return .lost
      } catch {
        return .noAnswer
      }
    case .pinhole(let service, let id):
      let client = IGDClient(service: service, factory: factory, timeout: timing.httpTimeout)
      do {
        try await client.updatePinhole(id, lease: timing.lifetime)
        return .renewed(entry.renewed(outsidePort: entry.outsidePort, lease: timing.lifetime, timing: timing))
      } catch is IGDClient.Fault {
        return .lost
      } catch {
        return .noAnswer
      }
    }
  }

  // MARK: Removing

  /// Removes mappings from the router, all at once. They're removed to the end even when whoever waits stops waiting.
  private func removing(_ entries: [Held], quickly: Bool) async {
    guard !entries.isEmpty else { return }
    let factory = self.factory, environment = self.environment
    let removal = Task {
      await withTaskGroup(of: Void.self) { group in
        for entry in entries { group.addTask { await PortMapper.remove(entry, factory: factory, environment: environment, quickly: quickly) } }
      }
    }
    await removal.value
  }

  private static func remove(_ entry: Held, factory: NetworkFactory, environment: PortMappingEnvironment, quickly: Bool) async {
    let timing = environment.timing
    let attempts = quickly ? 2 : 3
    let timeout = quickly ? min(timing.httpTimeout, .seconds(1)) : timing.httpTimeout
    switch entry.way {
    case .pcp(let server, let nonce):
      // A lifetime of zero removes it (RFC 6887 section 15).
      guard let socket = try? RouterSocket(server: server, source: entry.family == .ipv6 ? entry.client : nil, factory: factory),
        let request = PCP.mapRequest(
          nonce: nonce, transport: entry.transport, internalPort: entry.localPort, suggestedPort: entry.outsidePort, lifetime: 0, client: entry.client,
          family: entry.family)
      else { return }
      defer { socket.close() }
      _ = try? await socket.exchange(request, attempts: attempts, firstWait: timing.firstWait) { data -> PCP.Answer? in PCP.parse(data) }
    case .natPMP(let server):
      // A lifetime and an outside port of zero remove it (RFC 6886 section 3.4).
      guard let socket = try? RouterSocket(server: server, factory: factory) else { return }
      defer { socket.close() }
      let request = NATPMP.mapRequest(transport: entry.transport, internalPort: entry.localPort, suggestedPort: 0, lifetime: 0)
      _ = try? await socket.exchange(request, attempts: attempts, firstWait: timing.firstWait) { data -> NATPMP.Response? in NATPMP.parse(data) }
    case .upnp(let service, _):
      try? await IGDClient(service: service, factory: factory, timeout: timeout).delete(external: entry.outsidePort, transport: entry.transport)
    case .pinhole(let service, let id):
      try? await IGDClient(service: service, factory: factory, timeout: timeout).deletePinhole(id)
    }
  }

  // MARK: Announcements

  /// Listens for the router's announcements of a restart (RFC 6886 section 3.2.1, RFC 6887 section 14.1), which wake the
  /// mappings at once instead of at the next check.
  private func openAnnouncements(for plan: Plan) {
    closeAnnouncements()
    guard !plan.router.isInsideVPN else { return }
    let router = plan.router.address, wakeups = self.wakeups, gap = environment.timing.announcementGap
    let last = Locked<ContinuousClock.Instant?>(nil)
    announcements = try? factory.announcementSocket(port: environment.announcePort, group: environment.announceGroup) { data, from in
      // Only the router's, and not more often than the gap, whoever pretends to be it.
      guard RouterSocket.isSame(from.host, router), data.count >= 8, data.first == 0 || data.first == PCP.version else { return }
      let now = ContinuousClock.now
      let isDue = last.withLock { last -> Bool in
        if let previous = last, now - previous < gap { return false }
        last = now
        return true
      }
      if isDue { wakeups.signal() }
    }
  }

  private func closeAnnouncements() {
    announcements?.close()
    announcements = nil
  }

  // MARK: Keeping track

  private func clientAddress(of plan: Plan, _ family: AddressFamily) -> String {
    family == .ipv4 ? plan.router.localAddress : plan.router.ipv6Address ?? ""
  }

  private func add(_ entry: Held) {
    held.removeAll { $0.isSame(as: entry) }
    held.append(entry)
  }

  private func replace(_ entry: Held, with new: Held) {
    if let index = held.firstIndex(of: entry) { held[index] = new } else { add(new) }
  }

  /// Notes a server's epoch. True if it lost its mappings since its last answer.
  @discardableResult
  private func checkEpoch(_ server: PeerAddress, _ epoch: UInt32) -> Bool {
    var watch = epochs[server] ?? EpochWatch()
    let isLost = watch.lostState(epoch: epoch)
    epochs[server] = watch
    if isLost { forgotten = true }
    return isLost
  }

  private func remember(_ plan: Plan) {
    guard let tcp = held.first(where: { $0.routerKey == plan.router.key && $0.family == .ipv4 && $0.transport == .tcp }) else { return }
    memory.update(plan.router.key) { $0.port = tcp.outsidePort }
    if let data = try? JSONEncoder().encode(memory) { save?(data) }
  }

  /// Inside a VPN that opened another port than Swirl's, Swirl moves to that port: the VPN forwards to the same one.
  private func followIfNeeded(_ plan: Plan) {
    let mine = held.filter { $0.routerKey == plan.router.key }
    guard let port = (mine.first { $0.transport == .tcp } ?? mine.first)?.outsidePort, port != plan.localPort, port >= 1024 else { return }
    let now = ContinuousClock.now
    follows = follows.filter { now - $0 < .seconds(3600) }
    // A VPN that hands out another port each time would otherwise move Swirl again and again.
    guard follows.count < 4 else { return logger.error("The VPN keeps opening other ports, so Swirl stays on its own") }
    follows.append(now)
    hasFollowed = true
    logger.info("Listening on the port the VPN opened: \(Int(port), privacy: .public)")
    follow?(port)
  }

  private static func problem(for error: any Error) -> PortMappingProblem {
    if let refusal = error as? NetworkRefusal { return .notAllowed(refusal.localizedDescription) }
    return .noAnswer
  }

  static func seconds(_ duration: Duration) -> TimeInterval {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
  }

  // MARK: Status

  private func publish(_ phase: PortMappingStatus.Phase, problem: PortMappingProblem?, nextTry: Date? = nil) {
    var status = PortMappingStatus()
    status.phase = phase
    status.problem = problem
    status.nextTry = nextTry
    status.localPort = plan?.localPort ?? lastWish?.localPort ?? 0
    if let plan {
      status.routerAddress = plan.router.address
      status.isInsideVPN = plan.router.isInsideVPN
      let mine = held.filter { $0.routerKey == plan.router.key && $0.localPort == plan.localPort }
      let tcp = mine.first { $0.family == .ipv4 && $0.transport == .tcp }, udp = mine.first { $0.family == .ipv4 && $0.transport == .udp }
      status.hasTCP = tcp != nil
      status.hasUDP = udp != nil
      if let way = (tcp ?? udp)?.way {
        status.method = (tcp ?? udp)?.method
        status.outsidePort = tcp?.outsidePort ?? udp?.outsidePort
        status.outsideUDPPort = udp?.outsidePort
        status.outsideAddress = seen.outsideAddress
        status.notice = Gateways.notice(forOutside: seen.outsideAddress, ipv6: seen.ipv6)
        if case .upnp(let service, _) = way {
          status.upnpVersion = service.igdVersion
          status.foundBy = seen.upnp?.foundBy
        }
      }
      status.isPermanent = mine.contains { entry in
        if case .upnp(_, let isPermanent) = entry.way { return isPermanent }
        return false
      }
      if phase == .open, let renewal = mine.compactMap(\.renewAt).min() {
        status.renewsAt = Date.now.addingTimeInterval(max(Self.seconds(renewal - .now), 0))
      }
      status.routerName = seen.upnp?.device.name
      status.ipv6 = seen.ipv6
    }
    let isOpen = phase == .open
    let moved = published.withLock { published -> Bool in
      let before = (published.localPort, published.tcp, published.udp)
      published.status = status
      published.localPort = status.localPort
      published.tcp = isOpen && status.hasTCP ? status.outsidePort : nil
      published.udp = isOpen && status.hasUDP ? status.outsideUDPPort : nil
      let after = (published.localPort, published.tcp, published.udp)
      return before.1 != after.1 || before.2 != after.2 || (before.0 != after.0 && (after.1 != nil || before.1 != nil))
    }
    if moved { portChanged?() }
  }
}

extension PortMapper.Held {
  init(
    way: Way, transport: NetworkRequest.Transport, family: AddressFamily, routerKey: String, client: String, localPort: UInt16, outsidePort: UInt16,
    lease: UInt32, timing: PortMappingEnvironment.Timing
  ) {
    self.init(
      way: way, transport: transport, family: family, routerKey: routerKey, client: client, localPort: localPort, outsidePort: outsidePort, renewAt: nil,
      expiresAt: nil)
    self = renewed(outsidePort: outsidePort, lease: lease, timing: timing)
  }

  /// The same mapping after the router granted `lease` seconds: renewed at half of that.
  func renewed(outsidePort: UInt16, lease: UInt32, timing: PortMappingEnvironment.Timing) -> PortMapper.Held {
    var copy = self
    let now = ContinuousClock.now
    let granted = Duration.seconds(Int(min(lease, 7 * 24 * 3600)))
    copy.outsidePort = outsidePort
    copy.renewAt = now + max(granted / 2, timing.shortestRenewal)
    copy.expiresAt = now + granted
    return copy
  }
}
