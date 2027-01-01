import Foundation
import Network
import Synchronization

extension NetworkRouter {
  /// A TCP connection to `host`, the way the route says: straight there, bound to one interface, or through the proxy, which
  /// then also looks the name up. It waits while the route isn't ready, and it closes by itself once that isn't the way anymore.
  /// Peers through a proxy, SFTP on phones and the relay connect this way.
  public func connect(
    _ kind: TrafficKind, to host: String, port: UInt16, timeout: Duration = .seconds(20), waitingAtMost limit: Duration? = .seconds(30)
  ) async throws -> RoutedStream {
    guard let destination = RouteHost(host), port != 0 else { throw RouteError.badDestination }
    let route = try await self.route(for: kind, host: destination, transport: .tcp, waitingAtMost: limit)
    return try await open(route, to: destination, port: port, timeout: timeout)
  }

  /// A connection with a route that was decided already.
  public func open(_ route: Route, to host: RouteHost, port: UInt16, timeout: Duration = .seconds(20)) async throws -> RoutedStream {
    let stream: any ByteStream
    switch route.decision {
    case .direct: stream = try await Self.dial(host, port, binding: nil, timeout: timeout)
    case .interface(let binding): stream = try await Self.dial(host, port, binding: binding, timeout: timeout)
    case .proxy(let proxy): stream = try await Self.tunnel(through: proxy, to: host, port: port, timeout: timeout)
    case .off(let why): throw RouteError.off(why)
    case .waiting(let why): throw RouteError.notReady(why)
    }
    return RoutedStream(stream, route: route, router: self)
  }

  /// Parameters for a TCP connection, bound if it has to be.
  /// - Parameter toProxy: It goes to the chosen proxy, so a proxy the system has for everything mustn't come in between.
  static func parameters(binding: InterfaceBinding?, tls: Bool, toProxy: Bool = false, timeout: Duration) throws -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = max(1, Int(timeout.components.seconds))
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 60
    #if os(Android) || os(Linux)
    // The stand-in's connections have no TLS of their own: `tunnel` puts TLSStream on top of them instead.
    precondition(!tls, "TLS on Android and Linux comes from TLSStream")
    let parameters = NWParameters(tls: nil, tcp: tcp)
    #else
    let parameters = NWParameters(tls: tls ? NWProtocolTLS.Options() : nil, tcp: tcp)
    if toProxy { parameters.preferNoProxies = true }
    #endif
    if let binding, !binding.apply(to: parameters) { throw RouteError.cantBind(binding.name) }
    return parameters
  }

  static func dial(
    _ host: RouteHost, _ port: UInt16, binding: InterfaceBinding?, tls: Bool = false, toProxy: Bool = false, timeout: Duration
  ) async throws -> NWStream {
    let parameters = try Self.parameters(binding: binding, tls: tls, toProxy: toProxy, timeout: timeout)
    let stream = NWStream.outgoing(to: host, port: port, using: parameters)
    do {
      try await stream.open(timeout: timeout)
    } catch {
      stream.close()
      throw error
    }
    return stream
  }

  /// Through the proxy: first to the proxy itself, bound if it has to be, then its handshake, all within `timeout`.
  static func tunnel(through proxy: ProxyRoute, to host: RouteHost, port: UInt16, timeout: Duration) async throws -> any ByteStream {
    let server = proxy.server
    guard let proxyHost = RouteHost(server.host) else { throw RouteError.proxy(.unreachable(server.host)) }
    let deadline = ContinuousClock.now + timeout
    let stream: NWStream
    do {
      #if os(Android) || os(Linux)
      let systemTLS = false
      #else
      let systemTLS = server.kind == .https
      #endif
      stream = try await dial(proxyHost, server.port, binding: proxy.binding, tls: systemTLS, toProxy: true, timeout: timeout)
    } catch RouteError.failed(let why) {
      throw RouteError.proxy(.unreachable(why))
    } catch RouteError.timedOut {
      throw RouteError.proxy(.timedOut)
    } catch let problem as ProxyError {
      throw RouteError.proxy(problem)
    }
    do {
      return try await withDeadline(max(deadline - .now, .zero), closing: stream, timeout: RouteError.proxy(.timedOut)) { () async throws -> any ByteStream in
        #if os(Android) || os(Linux)
        // TLS to an HTTPS proxy comes on top of the connection here, with its certificate checked for the proxy's name.
        let link: any ByteStream = try await server.kind == .https ? TLSStream.client(over: stream, host: proxyHost) : stream
        #else
        let link: any ByteStream = stream
        #endif
        switch server.kind {
        case .socks5:
          try await SOCKS5.connect(link, to: host, port: port, login: server.login)
          return link
        case .http, .https:
          let rest = try await HTTPConnect.connect(link, to: host, port: port, login: server.login)
          return rest.isEmpty ? link : PrefixedStream(link, prefix: rest)
        }
      }
    } catch {
      stream.close()
      throw handshakeFailure(error)
    }
  }

  /// What went wrong while the proxy was being asked. One that hangs up in the middle is gone, not just done.
  static func handshakeFailure(_ error: any Error) -> any Error {
    if let problem = error as? ProxyError { return RouteError.proxy(problem) }
    if let problem = error as? TLSProblem {
      // What answers an HTTPS proxy's handshake with something else is most often an HTTP proxy.
      if case .notTLS = problem { return RouteError.proxy(.notAProxy) }
      return RouteError.proxy(.tls(problem))
    }
    guard let failure = error as? RouteError else { return error }
    switch failure {
    case .closed, .failed: return RouteError.proxy(.vanished)
    default: return failure
    }
  }
}
