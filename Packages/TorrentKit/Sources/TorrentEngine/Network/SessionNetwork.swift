import Foundation
import NetworkRoute
import Synchronization

/// What a session's transfers share of the network, as it is now: the listener, a UDP socket for each kind of address on
/// the same port, the DHT and Local Peer Discovery.
///
/// The session builds and changes them (`TorrentSession+Network.swift`), one change after the other. Transfers look them up
/// here each time, so that a new port, a DHT that was turned on again or a new network reach them at once.
final class SessionNetwork: Sendable {
  let factory: NetworkFactory
  /// Where a DHT that knows no nodes yet starts. Tests use none, so that nothing goes to the internet.
  let dhtRouters: Locked<[(String, UInt16)]>
  /// The route that everything of the session follows: the one the apps configure, unless the session was handed another
  /// (`TorrentSession.useRouter`).
  let router = Locked<NetworkRouter>(.shared)
  /// Why UDP through the proxy doesn't work now, if it doesn't, in words people can read.
  let datagramProblem = Locked<String?>(nil)
  /// Tries UDP through the proxy again a little later, after it failed or the proxy closed it.
  let relayRetry = Locked<Task<Void, Never>?>(nil)
  /// Whether the route lets transfers connect to peers now. While it waits, they don't try, so they lose none of the peers
  /// they know.
  let routeIsReady = Locked(true)
  /// What tests use instead of the route for web seeds: see WebSeeds/WebSeedWay.swift. Nil follows the route.
  let webSeedWay = Locked<WebSeedWay?>(nil)
  private let state = Mutex(State())
  private let lastChange = Mutex<Task<Void, Never>?>(nil)

  /// After a failure, the listener and sockets are built again at most this often.
  static let repairInterval: Duration = .seconds(5)

  private struct State {
    var listener: PeerListener?
    var multiplexers: [AddressFamily: UDPMultiplexer] = [:]
    var dht: MainlineDHT?
    var lpd: LocalPeerDiscovery?
    var watching: [Task<Void, Never>] = []
    var isStopped = false
    var lastRepair: ContinuousClock.Instant?
  }

  init(factory: NetworkFactory = NetworkFactory(), addressFilter: AddressFilter = AddressFilter()) {
    self.factory = factory
    self.addressFilter = addressFilter
    dhtRouters = Locked(DHTNode.bootstrapHosts)
    portMapper = PortMapper(factory: factory)
  }

  /// Opens the listening port on the router: see PortMapping/PortMapper.swift.
  let portMapper: PortMapper
  /// Blocklists and lasting bans, which the factory's policy asks first: see AddressFilter.swift. Transfers ban
  /// through it.
  let addressFilter: AddressFilter
  /// TCP and uTP side by side: the uTP manager over the shared UDP sockets, and what's learned about peers' addresses.
  let transports = PeerTransports()
  /// How many Diffie-Hellman steps encryption may compute, for incoming and outgoing connections together: see
  /// Crypto/HandshakeBudget.swift.
  let handshakes = HandshakeBudget()
  /// How often all transfers together may ask for, make and start introductions, and what came of them: see
  /// Peer/Holepunch.swift.
  let holepunches = HolepunchGate()

  var dht: MainlineDHT? { state.withLock { $0.dht } }
  var lpd: LocalPeerDiscovery? { state.withLock { $0.lpd } }
  var listener: PeerListener? { state.withLock { $0.listener } }
  var isListening: Bool { listener?.isReady ?? false }
  /// Whether the session is shutting down: nothing is built anymore then.
  var isStopped: Bool { state.withLock { $0.isStopped } }

  /// The shared UDP socket for one kind of address, if there is one.
  func multiplexer(_ family: AddressFamily) -> UDPMultiplexer? { state.withLock { $0.multiplexers[family] } }

  // MARK: Changing

  /// Each of these puts a new one in place and returns the one before, for the caller to close.
  func replaceListener(_ new: PeerListener?) -> PeerListener? {
    state.withLock { state in
      defer { state.listener = new }
      return state.listener
    }
  }

  func replaceMultiplexer(_ new: UDPMultiplexer?, for family: AddressFamily) -> UDPMultiplexer? {
    let old = state.withLock { state in
      defer { state.multiplexers[family] = new }
      return state.multiplexers[family]
    }
    // uTP goes over the new socket from now on. Its connections over the old one can't move, and end.
    if old !== new { transports.use(new, for: family) }
    return old
  }

  func replaceDHT(_ new: MainlineDHT?) -> MainlineDHT? {
    state.withLock { state in
      defer { state.dht = new }
      return state.dht
    }
  }

  func replaceLPD(_ new: LocalPeerDiscovery?) -> LocalPeerDiscovery? {
    state.withLock { state in
      defer { state.lpd = new }
      return state.lpd
    }
  }

  /// From now on nothing is built anymore. The shared sockets stay open until they're taken out, so that the last
  /// announcements still reach UDP trackers.
  func stop() {
    state.withLock { $0.isStopped = true }
  }

  /// Takes the shared sockets out, for closing them.
  func takeMultiplexers() -> [UDPMultiplexer] {
    state.withLock { state in
      defer { state.multiplexers = [:] }
      // The relay through a proxy carries both kinds of address, so it can be there twice. It's shut once.
      var seen: Set<ObjectIdentifier> = []
      return state.multiplexers.values.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }
  }

  /// Whether a repair after a failure may run now. A port that keeps failing then doesn't keep the session busy.
  func mayRepair() -> Bool {
    let now = ContinuousClock.now
    return state.withLock { state in
      if let last = state.lastRepair, now - last < Self.repairInterval { return false }
      state.lastRepair = now
      return true
    }
  }

  /// Runs one change after the other, so that two settings that change at once don't bind the same port twice. A change
  /// mustn't wait for another one itself.
  func serially(_ change: @escaping @Sendable () async -> Void) async {
    let task = lastChange.withLock { last -> Task<Void, Never> in
      let previous = last
      let next = Task {
        await previous?.value
        await change()
      }
      last = next
      return next
    }
    await task.value
  }

  // MARK: Watching

  /// Changes come in bursts when the device moves to another network. Those this close together are taken as one.
  static let settleTime: Duration = .milliseconds(300)

  /// Hands every change of the device's network and of the policy to `handler`, one after the other, until `stopWatching`.
  /// Changes that come while one is handled, or close together, are taken together: from how it was before the first to
  /// how it is after the last.
  func watch(_ handler: @escaping @Sendable (NetworkChange) async -> Void) {
    let changes = factory.changes()
    let pending = Locked<NetworkChange?>(nil)
    let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let collecting = Task {
      for await change in changes {
        pending.withLock { merged in
          if let earlier = merged {
            merged = NetworkChange(cause: earlier.cause == .device ? .device : change.cause, old: earlier.old, new: change.new)
          } else {
            merged = change
          }
        }
        wake.yield()
      }
      wake.finish()
    }
    let handling = Task {
      for await _ in wakes {
        try? await Task.sleep(for: Self.settleTime)
        let change = pending.withLock { merged in
          defer { merged = nil }
          return merged
        }
        if let change { await handler(change) }
      }
    }
    let previous = state.withLock { state in
      defer { state.watching = [collecting, handling] }
      return state.watching
    }
    for task in previous { task.cancel() }
    factory.startMonitoring()
  }

  func stopWatching() {
    factory.stopMonitoring()
    let watching = state.withLock { state in
      defer { state.watching = [] }
      return state.watching
    }
    for task in watching { task.cancel() }
  }
}

extension TorrentEnvironment {
  /// The session's DHT as it is now. Transfers keep none of their own, so they use a new one as soon as there is one.
  var dht: MainlineDHT? { network.dht }
}
