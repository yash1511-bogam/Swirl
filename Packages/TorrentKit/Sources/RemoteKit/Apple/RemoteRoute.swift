#if canImport(Security)
import Foundation
import Network
import NetworkRoute

/// Remote control's way in the route on Apple's systems: its connections, its listener and its search for servers ask
/// before they start, and end once that isn't the way anymore, such as when the VPN they need goes away. A connection goes
/// straight there, only through the route's interface (names are looked up there too), through Swirl's relay with HTTP's
/// CONNECT, which takes the proxy's way and looks names up there, or not at all, which reads as "unreachable" with the route's
/// reason. Android does the same in Kotlin (`engine/remote/Link.kt`, `Discovery.kt`); Swirl Server listens where its owner says.
enum RemoteRoute {
  static let kind = TrafficKind.remoteControl
  /// How long a connection waits for its way, such as for a VPN that's still starting. Then the client tries again later.
  static let waitTime: Duration = .seconds(15)

  /// A way to a server that may go now.
  struct Way: Sendable {
    let route: Route
    /// Swirl's relay on this device, while remote control goes through the proxy.
    let relay: RelayAccess?
  }

  /// The way to a server, once there is one. It waits at most `limit` while what's required isn't there.
  static func connecting(to endpoint: RemoteEndpoint, router: NetworkRouter, relay: LocalRelay, waitingAtMost limit: Duration?) async throws -> Way {
    // A server found nearby has no address yet, so an exception for one can't count for it.
    let host: RouteHost? =
      switch endpoint {
      case .address(let address): RouteHost(address.host)
      case .service: nil
      }
    let route: Route
    do {
      route = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: limit)
    } catch let error as RouteError {
      throw RemoteError.unreachable(error.localizedDescription)
    }
    guard route.proxy != nil else { return Way(route: route, relay: nil) }
    // Only multicast DNS in the home network knows where a server found nearby is, and a proxy can't ask it.
    guard case .address = endpoint else { throw RemoteError.unreachable(RouteError.off(.notThroughProxy).localizedDescription) }
    do {
      return Way(route: route, relay: try await relay.access(for: kind))
    } catch let error as RouteError {
      throw RemoteError.unreachable(error.localizedDescription)
    }
  }

  /// Sends a connection the way: bound to the route's interface, or through the relay. When this throws, nothing may start.
  static func apply(_ way: Way, to parameters: NWParameters) throws {
    if let access = way.relay {
      // The relay is on this device, and takes the way to the proxy itself, bound if it has to be. It never fails over to direct.
      let context = NWParameters.PrivacyContext(description: "Swirl remote control")
      var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: access.port) ?? .any))
      proxy.applyCredential(username: access.username, password: access.password)
      proxy.allowFailover = false
      context.proxyConfigurations = [proxy]
      parameters.setPrivacyContext(context)
    } else if let binding = way.route.binding, !binding.apply(to: parameters) {
      throw RemoteError.unreachable(RouteError.cantBind(binding.name).localizedDescription)
    }
  }

  /// Ends a connection once its route isn't remote control's way anymore, at once if that's so already. It holds for as long
  /// as the watch is kept, so whoever keeps the connection keeps the watch.
  static func hold(_ connection: NWConnection, by route: Route, router: NetworkRouter) -> RouteWatch {
    router.watch(route) { connection.cancel() }
  }

  /// The way this device may listen for devices now, or the route's reason why not. It's never waited for: whoever listens
  /// asks again when the way changes.
  static func listening(router: NetworkRouter) async throws -> Route {
    let route = try await router.route(for: kind, transport: .tcp, waitingAtMost: .zero)
    // Others would have to reach this device through the proxy, which can't carry that, and listening anyway would go around it.
    guard route.proxy == nil else { throw RouteError.off(.notThroughProxy) }
    return route
  }

  /// The way the home network may be searched now, or why not.
  static func browsing(router: NetworkRouter) async -> Result<Route, RemoteBrowser.Hold> {
    do {
      let route = try await router.route(for: kind, transport: .tcp, waitingAtMost: .zero)
      // Multicast DNS can't go through a proxy, and looking anyway would go around it.
      return route.proxy == nil ? .success(route) : .failure(.throughProxy)
    } catch RouteError.off(let why) {
      return .failure(.off(why))
    } catch RouteError.notReady(let why) {
      return .failure(.waiting(why))
    } catch {
      return .failure(.waiting(.lookingForNetworks))
    }
  }
}
#endif
