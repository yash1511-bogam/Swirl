import Foundation
import NetworkRoute

#if canImport(Darwin)
import Network
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The way web downloads go: straight to the server while the route is direct, otherwise through Swirl's relay, which
/// binds to the VPN or goes through the proxy and closes what may not go on. Names are looked up the way the route allows,
/// so that every address is checked before anything is sent; through a proxy, the proxy looks them up. A connection that was
/// made while the way was direct ends at once when that changes, as the VPN's emergency stop needs, and so does one that may
/// carry HTTP/3 when UDP's way changes (`RoutedURLSession`).
public struct RoutedDownloadNetwork: DownloadNetwork {
  public let kind: TrafficKind
  public let router: NetworkRouter
  public let relay: LocalRelay
  /// This device's own addresses where the system can't say them here, such as on Android, which knows its networks itself.
  private let ownAddresses: (@Sendable () -> [String])?

  public init(
    _ kind: TrafficKind = .webDownloads, router: NetworkRouter = .shared, relay: LocalRelay = .shared, deviceAddresses: (@Sendable () -> [String])? = nil
  ) {
    self.kind = kind
    self.router = router
    self.relay = relay
    ownAddresses = deviceAddresses
  }

  public func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    RoutedURLSession(kind, router: router, relay: relay, configuration: configuration, delegate: delegate)
  }

  public func addresses(of host: String) async throws -> [String]? {
    do {
      switch try await router.resolve(host, for: kind, transport: .tcp) {
      case .addresses(let found): return found.map(\.description)
      case .atProxy: return nil
      }
    } catch let error as RouteError {
      throw DownloadError.route(error)
    }
  }

  /// Through the relay, the system only sees the relay's own address on this device.
  public var connectsDirectly: Bool { router.decide(for: kind) == .direct }

  /// The relay looks the name up once more on its way, and keeps to what the check found (`LocalRelay.expect`). On Android,
  /// once it's the whole process's proxy, it carries what `URLSession` loads also while the way is direct, so it always hears.
  public func willConnect(to host: String, port: Int, isLocal: Bool) {
    guard let port = UInt16(exactly: port) else { return }
    relay.expect(kind, to: host, port: port, mayBeLocal: isLocal)
  }

  public func deviceAddresses() -> [String] {
    let own = ownAddresses?() ?? []
    return own.isEmpty ? DeviceAddresses.current() : own
  }

  /// Only while this kind goes direct, so that its sessions don't go through the relay, which carries TCP alone, and only
  /// where UDP goes direct too. On Android and Linux, FoundationNetworking has no HTTP/3 at all.
  public func allowsHTTP3(to host: String) -> Bool {
    #if canImport(Darwin)
    let target = RouteHost(host)
    let decisions = [
      router.decide(for: kind, transport: .tcp), router.decide(for: kind, transport: .udp), router.decide(for: kind, host: target, transport: .tcp),
      router.decide(for: kind, host: target, transport: .udp),
    ]
    return decisions.allSatisfy { $0 == .direct }
    #else
    return false
    #endif
  }
}

extension RoutedURLSession: DownloadSession {
  public func task(for request: URLRequest) async throws -> URLSessionDataTask {
    do {
      return try await task(for: request.url) { (session: URLSession) -> URLSessionDataTask in
        #if canImport(Darwin)
        // The way may have changed since the request was made: a session through the relay never tries QUIC, nor does one
        // while UDP doesn't go straight there. A direct session ends when UDP's way changes later.
        if request.assumesHTTP3Capable, !session.configuration.proxyConfigurations.isEmpty || !sendsUDPDirectly {
          var request = request
          request.assumesHTTP3Capable = false
          return session.dataTask(with: request)
        }
        #endif
        return session.dataTask(with: request)
      }
    } catch let error as RouteError {
      throw DownloadError.route(error)
    }
  }

  public func close() { invalidate() }
}

extension DownloadError {
  /// Why the route doesn't let a download go now. A route that's off or not ready yet, such as while the VPN is down, is
  /// waited for however long it takes, as for a lost connection, and says why in its own words: it says nothing about the
  /// server, which mustn't be taken for one that objects to so many connections.
  static func route(_ error: RouteError) -> DownloadError {
    switch error {
    case .badDestination: .notWebAddress
    case .off(let why): .waitingForRoute(reason: why.description)
    case .notReady(let why): .waitingForRoute(reason: why.description)
    case .timedOut: .timedOut
    default: .network(reason: error.localizedDescription)
    }
  }
}
