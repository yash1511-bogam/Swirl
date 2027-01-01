import Foundation
import NetworkRoute
import Synchronization

/// Looks names up for UDP trackers and the DHT's first nodes, the way the policy says: the route module asks the system's
/// name service, or only an interface's name servers when the route is bound to one (`NetworkPolicy.lookUp`).
///
/// The system's lookups can take long and can't be stopped, so only a few run at a time, on threads of their own. Whoever
/// asks waits no longer than `timeLimit`, and everyone who asks for the same name the same way at the same time shares one
/// lookup.
final class NameResolver: Sendable {
  static let timeLimit: Duration = .seconds(10)
  /// Lookups at once, so that a hundred trackers at the start don't take a hundred threads.
  static let parallel = 4
  /// Lookups that may wait for those. When more come, they fail at once.
  static let backlogLimit = 128
  /// Names that are remembered.
  static let cacheLimit = 256

  /// Looks a name up, and says the addresses it has, with the port they were asked with.
  typealias LookUp = @Sendable (String) async throws -> [PeerAddress]

  private struct Key: Hashable {
    var host: String
    var port: UInt16
    var family: AddressFamily?
    /// Another way can give other answers, such as a VPN's name servers.
    var way: NetworkDecision.Route
  }

  private struct State {
    var running = 0
    var backlog: [@Sendable () async -> Void] = []
    /// Whoever waits for a lookup that's under way.
    var waiting: [Key: [UInt64: CheckedContinuation<Result<[PeerAddress], NetworkRefusal>, Never>]] = [:]
    var cache: [Key: (addresses: [PeerAddress], until: ContinuousClock.Instant)] = [:]
    var nextWaiter: UInt64 = 0
  }

  private let state = Mutex(State())

  /// The addresses of `host` with `port`, straight there with the system's name service, for what has no policy to ask.
  /// None if it can't be found in time.
  func resolve(_ host: String, port: UInt16, family: AddressFamily? = nil) async -> [PeerAddress] {
    let lookUp: LookUp = { name in try await SystemNames.lookUp(name, port: port, timeout: Self.timeLimit) }
    return (try? await resolve(host, port: port, family: family, way: .direct, lookUp: lookUp)) ?? []
  }

  /// The addresses of `host` with `port`, found by `lookUp`, IPv4 first, only of one kind if `family` says so. None if it
  /// can't be found in time. Throws what the policy says when the name may not be looked up, or not yet.
  func resolve(_ host: String, port: UInt16, family: AddressFamily?, way: NetworkDecision.Route, lookUp: @escaping LookUp) async throws
    -> [PeerAddress]
  {
    if let numeric = PeerAddress.numericHost(host) {
      let address = PeerAddress(host: numeric, port: port)
      return family == nil || address.family == family ? [address] : []
    }
    guard !host.isEmpty, host.utf8.count <= 253 else { return [] }
    let key = Key(host: host.lowercased(), port: port, family: family, way: way)
    let id = state.withLock { state -> UInt64 in
      state.nextWaiter += 1
      return state.nextWaiter
    }
    var timer: Task<Void, Never>?
    let found = await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Result<[PeerAddress], NetworkRefusal>, Never>) in
        let now = ContinuousClock.now
        let (cached, isFirst) = state.withLock { state -> ([PeerAddress]?, Bool) in
          if let cached = state.cache[key], cached.until > now { return (cached.addresses, false) }
          let isFirst = state.waiting[key] == nil
          state.waiting[key, default: [:]][id] = continuation
          return (nil, isFirst)
        }
        if let cached { return continuation.resume(returning: .success(cached)) }
        if isFirst { submit(key, lookUp) }
        timer = Task { [weak self] in
          guard (try? await Task.sleep(for: Self.timeLimit)) != nil else { return }
          self?.giveUp(key, id)
        }
        if Task.isCancelled { giveUp(key, id) }
      }
    } onCancel: {
      giveUp(key, id)
    }
    timer?.cancel()
    return try found.get()
  }

  /// Forgets what was found, such as when the network or the route changed and names may have other addresses, or can be
  /// found again.
  func forget() { state.withLock { $0.cache.removeAll() } }

  /// What a failed lookup means: the route's refusal for whoever asked, and otherwise that the name wasn't found.
  static func outcome(of error: any Error) throws -> [PeerAddress] {
    if error is CancellationError { throw error }
    if let refusal = error as? NetworkRefusal { throw refusal }
    guard let failure = error as? RouteError else { return [] }
    switch failure {
    case .off(let why): throw NetworkRefusal.refused(why.description)
    case .notReady: throw NetworkRefusal.waiting
    case .cantBind(let name): throw NetworkRefusal.missingInterface(name)
    default: return []
    }
  }

  private func giveUp(_ key: Key, _ id: UInt64) {
    // The lookup goes on, and whoever asks next waits for it rather than starting another.
    let waiter = state.withLock { $0.waiting[key]?.removeValue(forKey: id) }
    waiter?.resume(returning: .success([]))
  }

  private func submit(_ key: Key, _ lookUp: @escaping LookUp) {
    let job: @Sendable () async -> Void = { [weak self] in
      let result = await Self.addresses(key, lookUp)
      self?.finished(key, result)
    }
    let start = state.withLock { state -> Bool? in
      if state.running < Self.parallel {
        state.running += 1
        return true
      }
      guard state.backlog.count < Self.backlogLimit else { return nil }
      state.backlog.append(job)
      return false
    }
    guard let start else { return finished(key, .success([])) }
    if start { run(job) }
  }

  private func run(_ job: @escaping @Sendable () async -> Void) {
    Task.detached(priority: .utility) { [weak self] in
      await job()
      guard let self else { return }
      let next = self.state.withLock { state -> (@Sendable () async -> Void)? in
        guard !state.backlog.isEmpty else {
          state.running -= 1
          return nil
        }
        return state.backlog.removeFirst()
      }
      if let next { self.run(next) }
    }
  }

  private func finished(_ key: Key, _ result: Result<[PeerAddress], NetworkRefusal>) {
    let now = ContinuousClock.now
    let waiters = state.withLock { state -> [CheckedContinuation<Result<[PeerAddress], NetworkRefusal>, Never>] in
      let waiters = state.waiting.removeValue(forKey: key).map { Array($0.values) } ?? []
      // What the policy said is asked again next time: it can change at any moment.
      guard case .success(let addresses) = result else { return waiters }
      if state.cache.count >= Self.cacheLimit {
        state.cache = state.cache.filter { $0.value.until > now }
        if state.cache.count >= Self.cacheLimit { state.cache.removeAll() }
      }
      // A name that wasn't found may be there soon, such as when the network comes back.
      state.cache[key] = (addresses, now + (addresses.isEmpty ? .seconds(30) : .seconds(300)))
      return waiters
    }
    for waiter in waiters { waiter.resume(returning: result) }
  }

  /// Asks the policy's way, which can take long, and keeps at most 16 addresses of the kind that's wanted.
  private static func addresses(_ key: Key, _ lookUp: LookUp) async -> Result<[PeerAddress], NetworkRefusal> {
    do {
      var found: [PeerAddress] = []
      for address in try await lookUp(key.host) where key.family == nil || address.family == key.family {
        if !found.contains(address) { found.append(address) }
        if found.count >= 16 { break }
      }
      return .success(found)
    } catch let refusal as NetworkRefusal {
      return .failure(refusal)
    } catch {
      return .success([])
    }
  }
}
