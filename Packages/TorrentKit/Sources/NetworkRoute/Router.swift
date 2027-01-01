import Foundation
import Network
import OSLog
import Synchronization

/// The one place that everything asks before it connects: which way traffic of each kind takes, given what the person
/// chose and what this device has right now. It's closed by default: while a way that's required isn't there, everything
/// waits for it, and nothing goes out directly "just this once".
///
/// Every change of a kind's way is a new generation. What was made in an older one closes at once (`watch`), so that losing
/// the VPN stops every connection that used it within a moment (the emergency stop).
public final class NetworkRouter: Sendable {
  /// The one the apps configure. Tests make their own.
  public static let shared = NetworkRouter()

  struct Key: Hashable, Sendable {
    let kind: TrafficKind
    let transport: Transport
  }

  /// What a kind's way depends on. When it changes, so does the generation.
  private struct Context: Hashable, Sendable {
    let decision: RouteDecision
    let exceptions: [RouteException]
  }

  private struct Waiter: Sendable {
    let key: Key
    let host: RouteHost?
    let continuation: CheckedContinuation<Route, any Error>
  }

  private struct State: Sendable {
    var rules: RouteRules
    var networks = NetworkState()
    var udp: [UUID: UDPSupport] = [:]
    var generation: UInt64 = 1
    var contexts: [Key: Context] = [:]
    var generations: [Key: UInt64] = [:]
    var waiters: [UInt64: Waiter] = [:]
    var watchers: [Key: [UInt64: @Sendable () -> Void]] = [:]
    var streams: [UInt64: AsyncStream<RouteChange>.Continuation] = [:]
    var nextID: UInt64 = 0
    #if !os(Android)
    var watcher: InterfaceWatcher?
    #endif

    mutating func makeID() -> UInt64 {
      nextID += 1
      return nextID
    }

    var evaluator: RouteEvaluator { RouteEvaluator(rules: rules, networks: networks, udp: udp) }
  }

  /// What a change lets go of, outside the lock.
  private struct Outcome: Sendable {
    var change: RouteChange?
    var handlers: [@Sendable () -> Void] = []
    var resumes: [(CheckedContinuation<Route, any Error>, Result<Route, any Error>)] = []
    var streams: [AsyncStream<RouteChange>.Continuation] = []
  }

  private static let keys = TrafficKind.allCases.flatMap { kind in Transport.allCases.map { Key(kind: kind, transport: $0) } }

  private let state: Mutex<State>
  private let watchesNetworks: Bool
  private let logger = Logger(subsystem: "Swirl", category: "Route")

  /// - Parameter watchesNetworks: Whether it reads the interfaces itself, as on Apple's systems, once the rules need them. On
  ///   Android, and in tests, someone else tells it with `updateInterfaces`.
  public init(rules: RouteRules = RouteRules(), watchesNetworks: Bool = true) {
    #if os(Android)
    self.watchesNetworks = false
    #else
    self.watchesNetworks = watchesNetworks
    #endif
    var initial = State(rules: rules)
    let evaluator = initial.evaluator
    for key in Self.keys {
      initial.contexts[key] = Context(decision: evaluator.decide(key.kind, host: nil, transport: key.transport), exceptions: rules.exceptions)
      initial.generations[key] = initial.generation
    }
    state = Mutex(initial)
    startWatchingIfNeeded()
  }

  public var rules: RouteRules { state.withLock { $0.rules } }

  /// The interfaces it knows of.
  public var interfaces: [DeviceInterface] { state.withLock { $0.networks.interfaces } }

  /// What could be the VPN, for the person to pick from when that isn't clear.
  public var vpnCandidates: [DeviceInterface] { interfaces.filter { $0.isUsable && $0.vpnEvidence != .none } }

  /// The interface the route takes as the VPN now, or why there's none, from the same rules and networks as its decisions.
  var vpn: Result<DeviceInterface, RouteWait> { state.withLock { $0.evaluator.vpn() } }

  /// Takes what the person chose. Proxy passwords come with the rules: see `ProxyServer.withPassword`.
  public func configure(_ rules: RouteRules) {
    change(isNetwork: false) { state in
      // Whether a proxy carries UDP is only known for the proxy it was tried with.
      if let old = state.rules.proxy, old != rules.proxy { state.udp[old.id] = nil }
      state.rules = rules
    }
    startWatchingIfNeeded()
  }

  /// Which interfaces there are now. On Android, Kotlin says so through the bridge, with the system's word on which is a VPN.
  public func updateInterfaces(_ interfaces: [DeviceInterface]) {
    change(isNetwork: true) { state in
      state.networks.hasReported = true
      state.networks.interfaces = interfaces
    }
  }

  #if !os(Android)
  /// From the watcher, with what Network.framework binds with.
  func updateInterfaces(_ interfaces: [DeviceInterface], nwInterfaces: [String: NWInterface]) {
    change(isNetwork: true) { state in
      state.networks.hasReported = true
      state.networks.interfaces = interfaces
      state.networks.nwInterfaces = nwInterfaces
    }
  }
  #endif

  /// What trying UDP through a proxy showed. Refused turns what needs UDP off, and says why.
  public func note(_ support: UDPSupport, for proxy: ProxyServer) {
    change(isNetwork: false) { state in
      guard state.rules.proxy == proxy else { return }
      state.udp[proxy.id] = support
    }
  }

  public func udpSupport(of proxy: ProxyServer) -> UDPSupport { state.withLock { $0.udp[proxy.id] ?? .unknown } }

  /// Reads the interfaces from now on, also while the rules don't need them: the privacy settings show which one is the VPN
  /// before anyone chooses it. On Android, Kotlin reports them anyway.
  public func watchInterfaces() { startWatchingIfNeeded(always: true) }

  private func startWatchingIfNeeded(always: Bool = false) {
    #if !os(Android)
    guard watchesNetworks else { return }
    let watcher: InterfaceWatcher? = state.withLock { state in
      guard state.watcher == nil, always || state.rules.needsInterfaces else { return nil }
      let watcher = InterfaceWatcher { [weak self] interfaces, nwInterfaces in self?.updateInterfaces(interfaces, nwInterfaces: nwInterfaces) }
      state.watcher = watcher
      return watcher
    }
    watcher?.start()
    #endif
  }

  /// Applies a change, gives every kind whose way changed a new generation, and then, outside the lock: closes what was made
  /// under the old one first, wakes whoever waits, and tells whoever listens.
  private func change(isNetwork: Bool, _ edit: (inout State) -> Void) {
    let outcome: Outcome = state.withLock { state in
      edit(&state)
      let evaluator = state.evaluator
      var changed: [Key] = []
      var isEmergency = false
      for key in Self.keys {
        let context = Context(decision: evaluator.decide(key.kind, host: nil, transport: key.transport), exceptions: state.rules.exceptions)
        guard context != state.contexts[key] else { continue }
        // A way that was there went away by itself, not because someone chose so.
        if isNetwork, state.contexts[key]?.decision.isReady == true, !context.decision.isReady { isEmergency = true }
        state.contexts[key] = context
        changed.append(key)
      }
      guard !changed.isEmpty else { return Outcome() }
      state.generation += 1
      var result = Outcome()
      for key in changed {
        state.generations[key] = state.generation
        if let watchers = state.watchers.removeValue(forKey: key) { result.handlers += watchers.values }
      }
      for (id, waiter) in state.waiters {
        let decision = evaluator.decide(waiter.key.kind, host: waiter.host, transport: waiter.key.transport)
        switch decision {
        case .waiting: continue
        case .off(let why): result.resumes.append((waiter.continuation, .failure(RouteError.off(why))))
        default:
          let route = Route(kind: waiter.key.kind, transport: waiter.key.transport, decision: decision, generation: state.generations[waiter.key] ?? state.generation)
          result.resumes.append((waiter.continuation, .success(route)))
        }
        state.waiters[id] = nil
      }
      result.change = RouteChange(generation: state.generation, kinds: Set(changed.map(\.kind)), isEmergency: isEmergency)
      result.streams = Array(state.streams.values)
      return result
    }
    guard let change = outcome.change else { return }
    for handler in outcome.handlers { handler() }
    for (continuation, result) in outcome.resumes { continuation.resume(with: result) }
    for stream in outcome.streams { stream.yield(change) }
    let kinds = change.kinds.map(\.rawValue).sorted().joined(separator: " ")
    if change.isEmergency {
      logger.notice("A required way is gone. Closed \(outcome.handlers.count, privacy: .public) connections of: \(kinds, privacy: .public)")
    } else {
      logger.info("New way for: \(kinds, privacy: .public)")
    }
  }

  /// Which way traffic of this kind to `host` goes now. It's answered at once, and it's the same answer `route` gives.
  public func decide(for kind: TrafficKind, host: RouteHost? = nil, transport: Transport = .tcp) -> RouteDecision {
    state.withLock { $0.evaluator.decide(kind, host: host, transport: transport) }
  }

  /// The generation that a kind's way is in now.
  public func generation(of kind: TrafficKind, transport: Transport = .tcp) -> UInt64 {
    state.withLock { $0.generations[Key(kind: kind, transport: transport)] ?? 0 }
  }

  /// Whether a route is still the way: once it isn't, whatever was made with it has to close.
  public func isCurrent(_ route: Route) -> Bool { generation(of: route.kind, transport: route.transport) == route.generation }

  /// The way to go, once there is one. While what's required isn't there, this waits, until it is, until `limit` passes
  /// (`RouteError.notReady`) or until the task is cancelled. When the kind is off, it throws `RouteError.off`.
  public func route(
    for kind: TrafficKind, host: RouteHost? = nil, transport: Transport = .tcp, waitingAtMost limit: Duration? = nil
  ) async throws -> Route {
    let key = Key(kind: kind, transport: transport)
    let id: UInt64? = try state.withLock { state in
      switch state.evaluator.decide(kind, host: host, transport: transport) {
      case .off(let why): throw RouteError.off(why)
      case .waiting: return state.makeID()
      default: return nil
      }
    }
    // Ready at once, which is nearly always.
    guard let id else { return try await route(for: key, host: host, waitingAs: nil, until: nil) }
    let deadline = limit.map { ContinuousClock.now + $0 }
    let timer = limit.map { limit in
      Task { [weak self] in
        guard (try? await Task.sleep(for: limit)) != nil else { return }
        self?.expire(id)
      }
    }
    defer { timer?.cancel() }
    return try await route(for: key, host: host, waitingAs: id, until: deadline)
  }

  private func route(for key: Key, host: RouteHost?, waitingAs id: UInt64?, until deadline: ContinuousClock.Instant?) async throws -> Route {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Route, any Error>) in
        let now: Result<Route, any Error>? = state.withLock { state in
          let decision = state.evaluator.decide(key.kind, host: host, transport: key.transport)
          switch decision {
          case .off(let why): return .failure(RouteError.off(why))
          case .waiting(let why):
            guard let id else { return .failure(RouteError.notReady(why)) }
            // Cancelled or out of time before it could be noted: nobody would ever answer.
            if Task.isCancelled { return .failure(CancellationError()) }
            if let deadline, ContinuousClock.now >= deadline { return .failure(RouteError.notReady(why)) }
            state.waiters[id] = Waiter(key: key, host: host, continuation: continuation)
            return nil
          default:
            let generation = state.generations[key] ?? state.generation
            return .success(Route(kind: key.kind, transport: key.transport, decision: decision, generation: generation))
          }
        }
        if let now { continuation.resume(with: now) }
      }
    } onCancel: {
      if let id { answer(id) { _ in .failure(CancellationError()) } }
    }
  }

  /// Answers one who waits, if it still does.
  private func answer(_ id: UInt64, _ result: (RouteDecision) -> Result<Route, any Error>) {
    let found: (CheckedContinuation<Route, any Error>, Result<Route, any Error>)? = state.withLock { state in
      guard let waiter = state.waiters.removeValue(forKey: id) else { return nil }
      return (waiter.continuation, result(state.evaluator.decide(waiter.key.kind, host: waiter.host, transport: waiter.key.transport)))
    }
    if let found { found.0.resume(with: found.1) }
  }

  private func expire(_ id: UInt64) {
    answer(id) { decision in
      if case .waiting(let why) = decision { return .failure(RouteError.notReady(why)) }
      return .failure(RouteError.timedOut)
    }
  }

  /// Calls `onChange` once, as soon as the route's way isn't the way of its kind anymore, right away if that's so already.
  /// Whatever was made with the route closes there: this is what stops everything at once when the VPN goes away.
  public func watch(_ route: Route, onChange: @escaping @Sendable () -> Void) -> RouteWatch {
    watch(Key(kind: route.kind, transport: route.transport), generation: route.generation, onChange: onChange)
  }

  func watch(_ key: Key, generation: UInt64, onChange: @escaping @Sendable () -> Void) -> RouteWatch {
    let id: UInt64? = state.withLock { state in
      guard state.generations[key] == generation else { return nil }
      let id = state.makeID()
      state.watchers[key, default: [:]][id] = onChange
      return id
    }
    guard let id else {
      onChange()
      return RouteWatch {}
    }
    return RouteWatch { [weak self] in self?.state.withLock { _ = $0.watchers[key]?.removeValue(forKey: id) } }
  }

  /// Every change from now on. The settings show them, and whatever keeps connections open asks again then.
  public func changes() -> AsyncStream<RouteChange> {
    let (stream, continuation) = AsyncStream.makeStream(of: RouteChange.self, bufferingPolicy: .bufferingNewest(32))
    let id = state.withLock { state in
      let id = state.makeID()
      state.streams[id] = continuation
      return id
    }
    continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.streams.removeValue(forKey: id) } }
    return stream
  }

  /// For traffic that can't say which kind it is: everything `URLSession` loads on Android goes through one proxy for the
  /// whole process. It takes the first way among `kinds` that isn't direct, in their order, leaving out those that are off.
  /// While one of them waits, all of it waits.
  public func decide(forAll kinds: [TrafficKind], host: RouteHost?, transport: Transport = .tcp) -> (TrafficKind, RouteDecision)? {
    let decisions = state.withLock { state in kinds.map { ($0, state.evaluator.decide($0, host: host, transport: transport)) } }
    if let waiting = decisions.first(where: { if case .waiting = $0.1 { true } else { false } }) { return waiting }
    let open = decisions.filter(\.1.isReady)
    return open.first { if case .direct = $0.1 { false } else { true } } ?? open.first
  }
}

/// Until it's cancelled, or let go of, `NetworkRouter.watch` keeps watching.
public final class RouteWatch: Sendable {
  private let stop: Mutex<(@Sendable () -> Void)?>

  init(_ stop: @escaping @Sendable () -> Void) { self.stop = Mutex(stop) }

  public func cancel() {
    let stop = self.stop.withLock { stop in
      defer { stop = nil }
      return stop
    }
    stop?()
  }

  deinit { cancel() }
}
