import DownloadKit
import Foundation
import NetworkRoute
import Synchronization
import TorrentCore

/// How long web seeds wait for servers, and between tries. Tests use shorter ones.
struct WebSeedTiming: Sendable {
  /// The longest an answer may stay silent, and the longest one request may take.
  var stall: Duration = .seconds(30)
  var deadline: Duration = .seconds(300)
  /// After a problem: 30 seconds three times, as BEP 17's first scripts did, then twice as long each time.
  var firstRetry: Duration = .seconds(30)
  var longestRetry: Duration = .seconds(3_600)
  /// How soon a connection that found nothing to load asks again.
  var idle: Duration = .seconds(2)
  /// How soon it tries again while the route doesn't let web seeds go, such as while it waits for the VPN.
  var routeWait: Duration = .seconds(5)
  /// How often the number of connections is looked at.
  var tuning: Duration = .seconds(10)

  static let standard = WebSeedTiming()
}

/// What tests hand over instead of the route: a network that reaches their own server, and shorter waits.
struct WebSeedWay: Sendable {
  var network: any DownloadNetwork
  var timing: WebSeedTiming
}

/// The way web seeds go (`TrafficKind.webSeeds`): straight there while the route is direct, otherwise through Swirl's
/// relay, which binds to the VPN or goes through the proxy. Names are looked up the way the route allows, so that every
/// address is checked before anything is sent; through a proxy, the proxy looks them up.
struct RoutedSeedNetwork: DownloadNetwork {
  let router: NetworkRouter
  let relay: LocalRelay
  /// The relay's door, or nil while the way is direct.
  let access: RelayAccess?

  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    RoutedURLSession(.webSeeds, router: router, relay: relay, configuration: configuration, delegate: delegate)
  }

  func addresses(of host: String) async throws -> [String]? {
    switch try await router.resolve(host, for: .webSeeds, transport: .tcp) {
    case .addresses(let found): found.map(\.description)
    case .atProxy: nil
    }
  }

  var connectsDirectly: Bool { access == nil }

  /// The relay looks the name up once more, and keeps to what the check found (`LocalRelay.expect`).
  func willConnect(to host: String, port: Int, isLocal: Bool) {
    guard let port = UInt16(exactly: port) else { return }
    relay.expect(.webSeeds, to: host, port: port, mayBeLocal: isLocal)
  }

  /// What the system says, and the networks the router knows, which is all that Android says (Engine+Web.swift does the same
  /// for web downloads): no web seed may lead to this device.
  func deviceAddresses() -> [String] {
    RoutedDownloadNetwork(.webSeeds, router: router, relay: relay).deviceAddresses() + router.interfaces.flatMap { $0.addresses.map(\.description) }
  }
}

/// Another network, with what the blocklists say about servers on top: while they're asked about trackers and web
/// seeds, a web seed's address is checked like a tracker's, before every request and after every redirect, both when it's
/// written in numbers and for every address its name leads to, and so is the one a connection went to.
struct BlocklistedNetwork: DownloadNetwork {
  let inner: any DownloadNetwork
  let filter: AddressFilter

  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    inner.makeSession(configuration: configuration, delegate: delegate)
  }

  func addresses(of host: String) async throws -> [String]? { try await inner.addresses(of: host) }
  var connectsDirectly: Bool { inner.connectsDirectly }
  func deviceAddresses() -> [String] { inner.deviceAddresses() }
  func refusal(of address: String) -> String? { filter.refusal(forServerAddress: address) ?? inner.refusal(of: address) }
  func willConnect(to host: String, port: Int, isLocal: Bool) { inner.willConnect(to: host, port: port, isLocal: isLocal) }
}

/// The range loader of one transfer's web seeds. It's made anew when the way changes, so that nothing goes a way that isn't
/// the way anymore, and a direct way that ends ends what's on its way too (`onChange`), as the VPN's emergency stop needs.
final class WebSeedLoaders: Sendable {
  private struct State {
    var loader: WebRangeLoader?
    var access: RelayAccess?
    var isTest = false
    var watch: RouteWatch?
  }

  private let state = Mutex(State())
  private let network: SessionNetwork
  private let bandwidth: any DownloadBandwidth
  private let onChange: @Sendable () -> Void

  /// - Parameter bandwidth: The transfer's limits and the global ones, which every byte from a web seed counts against.
  init(network: SessionNetwork, bandwidth: any DownloadBandwidth, onChange: @escaping @Sendable () -> Void) {
    self.network = network
    self.bandwidth = bandwidth
    self.onChange = onChange
  }

  deinit { close() }

  var timing: WebSeedTiming { network.webSeedWay.withLock { $0 }?.timing ?? .standard }

  /// The loader for the way web seeds go now. It waits while the route isn't ready, for a while, and throws while web seeds
  /// may not go at all.
  func loader() async throws -> WebRangeLoader {
    if let way = network.webSeedWay.withLock({ $0 }) {
      return state.withLock { state in
        if let loader = state.loader, state.isTest { return loader }
        let loader = Self.make(BlocklistedNetwork(inner: way.network, filter: network.addressFilter), way.timing, bandwidth)
        state.loader?.close()
        state = State(loader: loader, access: nil, isTest: true, watch: nil)
        return loader
      }
    }
    let router = network.router.withLock { $0 }
    let route = try await router.route(for: .webSeeds, transport: .tcp, waitingAtMost: .seconds(30))
    var access: RelayAccess?
    if route.decision != .direct { access = try await Self.relay(for: router).access(for: .webSeeds) }
    let (loader, isNew) = state.withLock { state -> (WebRangeLoader, Bool) in
      if let loader = state.loader, !state.isTest, state.access == access, state.access != nil || state.watch != nil { return (loader, false) }
      let routed = RoutedSeedNetwork(router: router, relay: Self.relay(for: router), access: access)
      let loader = Self.make(BlocklistedNetwork(inner: routed, filter: network.addressFilter), .standard, bandwidth)
      state.loader?.close()
      state.watch?.cancel()
      state = State(loader: loader, access: access, isTest: false, watch: nil)
      return (loader, true)
    }
    // A direct way is only right for as long as it's the way. Through the relay, the relay closes what may not go on.
    if isNew, access == nil {
      let watch = router.watch(route) { [weak self] in self?.routeChanged(loader) }
      let kept = state.withLock { state in
        guard state.loader === loader else { return false }
        state.watch = watch
        return true
      }
      if !kept { watch.cancel() }
    }
    return loader
  }

  /// Closes the loader's connections.
  func close() {
    let old = state.withLock { state in
      defer { state = State() }
      return state
    }
    old.watch?.cancel()
    old.loader?.close()
  }

  private func routeChanged(_ loader: WebRangeLoader) {
    let ended = state.withLock { state -> Bool in
      guard state.loader === loader else { return false }
      state = State()
      return true
    }
    guard ended else { return }
    loader.close()
    onChange()
  }

  private static func make(_ network: any DownloadNetwork, _ timing: WebSeedTiming, _ bandwidth: any DownloadBandwidth) -> WebRangeLoader {
    var limits = WebRangeLoader.Limits()
    limits.connectionsPerServer = WebSeedRules.connectionsPerSeed
    limits.stall = timing.stall
    limits.deadline = timing.deadline
    return WebRangeLoader(network: network, limits: limits, bandwidth: bandwidth)
  }

  /// Swirl's relay for a router: the shared one for the router the apps configure, and one of its own for any other.
  private static let relays = Mutex<[ObjectIdentifier: LocalRelay]>([:])

  private static func relay(for router: NetworkRouter) -> LocalRelay {
    if router === NetworkRouter.shared { return .shared }
    return relays.withLock { relays in
      if let known = relays[ObjectIdentifier(router)] { return known }
      let relay = LocalRelay(router: router)
      relays[ObjectIdentifier(router)] = relay
      return relay
    }
  }
}

/// The transfer's own limit, its share of the global one and the global one, which web seeds share with its peers.
struct WebSeedBandwidth: DownloadBandwidth {
  let limits: LimiterChain

  func take(_ bytes: Int) async {
    var left = bytes
    while left > 0, !Task.isCancelled {
      // A limiter holds at most a second's worth, so no step may be larger than the lowest limit.
      let lowest = limits.limiters.compactMap(\.rate).min() ?? Int.max
      let step = min(left, max(min(lowest / 2, PiecePicker.blockSize), 1_024))
      await limits.acquire(step)
      left -= step
    }
  }
}

/// How many connections, how long the stretches and how many chances.
enum WebSeedRules {
  /// A few connections to one server, as BEP 19 asks, more for faster ones, and a few for all of one transfer's.
  static let connectionsPerSeed = 4
  static let connectionsPerTransfer = 8
  /// A first stretch, then what a connection loads in a few seconds at its speed.
  static let firstStretch = 1 << 20
  static let shortestStretch = 256 << 10
  static let longestStretch = 8 << 20
  static let stretchSeconds = 8.0
  /// What a connection keeps in memory while bytes come in, before each block is written.
  static let buffer = 256 << 10
  /// Answers that weren't the part that was asked for, before a server isn't used anymore.
  static let liesForDrop = 2
  /// Failed pieces that it sent part of, before it isn't used anymore, where it can't be found out block by block.
  static let strikesForDrop = 3
  /// Blocks in a row that nobody waits for anymore, after which a stretch is broken off.
  static let unwantedInARow = 32
}
