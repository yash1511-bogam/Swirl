#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import Foundation
import Network
import Synchronization

/// A `URLSession` for one kind of traffic that follows the route. While the way is direct, nothing is in between. Otherwise
/// it goes through the relay, which applies the route to every connection, waits while it isn't ready and closes when it
/// changes. A session made while the way was direct ends at once, with everything it loads, when that changes, on Apple's
/// systems also when only UDP's way changes, which HTTP/3 takes.
///
/// On Apple's systems the relay is the session's proxy. On Android, where `URLSession` has no proxy of its own, the relay is
/// the proxy of the whole process, from the first time one is needed: then it decides for all kinds of traffic that
/// `URLSession` loads together, the most careful way (`NetworkRouter.decide(forAll:host:)`).
public final class RoutedURLSession: Sendable {
  public typealias Make = @Sendable (URLSessionConfiguration) -> URLSession

  public let kind: TrafficKind
  private let router: NetworkRouter
  private let relay: LocalRelay
  private let configuration: @Sendable () -> URLSessionConfiguration
  private let make: Make
  private let current = Mutex<Current?>(nil)

  private struct Current: Sendable {
    let session: URLSession
    /// The relay it goes through, with its port and password, or nil while the way is direct. A relay that started anew
    /// has others, and then the session is made anew too.
    let access: RelayAccess?
    let watch: RouteWatch?
  }

  /// - Parameters:
  ///   - configuration: Makes the configuration it starts from, with time limits, caches and headers.
  ///   - make: Makes the session, with the caller's delegate.
  public init(
    _ kind: TrafficKind, router: NetworkRouter = .shared, relay: LocalRelay = .shared,
    configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }, make: @escaping Make = { URLSession(configuration: $0) }
  ) {
    self.kind = kind
    self.router = router
    self.relay = relay
    self.configuration = configuration
    self.make = make
  }

  /// Makes a task for `url` with the session for the way this kind of traffic goes now, and doesn't resume it. It waits while
  /// the route isn't ready, and throws when this kind is off. The task is made while nothing can change the session, so no
  /// task ever starts in one that the route already left behind.
  public func task<T: URLSessionTask>(for url: URL?, _ make: (URLSession) -> T) async throws -> T {
    let host = url?.host().flatMap(RouteHost.init)
    let route = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: LocalRelay.waitTime)
    #if canImport(Darwin)
    // There a direct session may carry HTTP/3, which goes over QUIC and so over UDP, also unasked once a server said it has
    // it. So UDP's way has to stay what it is now as well.
    let udp: UInt64? = router.generation(of: kind, transport: .udp)
    #else
    let udp: UInt64? = nil
    #endif
    // Without the relay only when this kind goes direct, wherever it goes.
    let isRelayed = router.decide(for: kind) != .direct
    var access: RelayAccess?
    if isRelayed {
      #if os(Android) || os(Linux)
      access = try await relay.sharedAccess()
      #else
      access = try await relay.access(for: kind)
      #endif
    }
    let (task, made, replaced): (T, URLSession?, Current?) = current.withLock { current in
      if let existing = current, existing.access == access { return (make(existing.session), nil, nil) }
      let settings = self.configuration()
      if let access { Self.configure(settings, through: access) }
      let session = self.make(settings)
      let replaced = current
      current = Current(session: session, access: access, watch: nil)
      return (make(session), session, replaced)
    }
    if let replaced { Self.end(replaced, cancelling: replaced.access == nil) }
    // A direct session is only right for as long as the way is direct. Watched outside the lock, because a way that
    // changed already ends it at once.
    if let made, !isRelayed {
      var ways = [router.watch(route) { [weak self] in self?.end(made) }]
      if let udp { ways.append(router.watch(NetworkRouter.Key(kind: kind, transport: .udp), generation: udp) { [weak self] in self?.end(made) }) }
      let watch = RouteWatch { [ways] in for way in ways { way.cancel() } }
      let kept = current.withLock { current in
        guard let existing = current, existing.session === made else { return false }
        current = Current(session: made, access: nil, watch: watch)
        return true
      }
      if !kept { watch.cancel() }
    }
    return task
  }

  /// Whether this kind's UDP goes straight to servers now, which QUIC from a direct session would.
  public var sendsUDPDirectly: Bool { router.decide(for: kind, transport: .udp) == .direct }

  /// Ends everything still loaded with this session, if it's still the one, because the way it goes isn't the way anymore.
  private func end(_ session: URLSession) {
    let ended: Current? = current.withLock { current in
      guard let existing = current, existing.session === session else { return nil }
      current = nil
      return existing
    }
    if let ended { Self.end(ended, cancelling: true) }
  }

  private static func end(_ old: Current, cancelling: Bool) {
    old.watch?.cancel()
    if cancelling { old.session.invalidateAndCancel() } else { old.session.finishTasksAndInvalidate() }
  }

  /// Lets go of the session, with what it loads.
  public func invalidate() {
    let old = current.withLock { current in
      defer { current = nil }
      return current
    }
    if let old { Self.end(old, cancelling: true) }
  }

  /// Sends a configuration's connections through the relay, for a session that someone keeps by themselves. There's no
  /// other way then: no failing over to direct. On Android it makes the relay the proxy of the whole process.
  public static func configure(_ configuration: URLSessionConfiguration, through access: RelayAccess) {
    #if os(Android) || os(Linux)
    useRelayForProcess(access)
    #else
    var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: access.port) ?? .any))
    proxy.applyCredential(username: access.username, password: access.password)
    proxy.allowFailover = false
    configuration.proxyConfigurations = [proxy]
    #endif
  }

  #if os(Android) || os(Linux)
  /// The relay's port once it's the proxy of the whole process. That relay keeps running from then on (`LocalRelay.stop()`).
  static let processProxyPort = Mutex<UInt16?>(nil)

  /// libcurl, which carries `URLSession` on Android, reads these at every connection, and they can't be set for one session.
  /// They're set once and never changed, so that no thread reads them while they change.
  static func useRelayForProcess(_ access: RelayAccess) {
    let isFirst = processProxyPort.withLock { port in
      guard port == nil else { return false }
      port = access.port
      return true
    }
    guard isFirst else { return }
    // Whatever loads this way can't say which kind it is, so it signs in as all of them at once.
    let shared = RelayAccess(kind: .web, port: access.port, username: LocalRelay.sharedUser, password: access.password, playerToken: access.playerToken)
    let proxy = shared.proxyURL.absoluteString
    setenv("http_proxy", proxy, 1)
    setenv("https_proxy", proxy, 1)
    setenv("HTTPS_PROXY", proxy, 1)
    setenv("no_proxy", "localhost,127.0.0.1,::1", 1)
  }
  #endif
}
