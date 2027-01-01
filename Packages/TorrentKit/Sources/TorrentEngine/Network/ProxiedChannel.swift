import Foundation
import NetworkRoute
import Synchronization

/// Connections and datagrams through the route's proxy: SOCKS5 or HTTP CONNECT for connections, SOCKS5's UDP for the
/// DHT, uTP and UDP trackers. The proxy looks names up, so that none of them leave this device.
struct ProxyChannelMaker: PeerChannelMaker {
  let proxy: ProxyRoute
  let router: NetworkRouter
  /// The route's kind of traffic it was decided for, which the connection asks the router about again when it opens.
  let traffic: TrafficKind

  /// The proxy and the interface on the way there, without the password: all kinds of traffic through it are one way.
  var identity: String { proxy.identity }

  func channel(to address: PeerAddress, for request: NetworkRequest) throws -> any PeerChannel {
    guard let host = RouteHost(address.host), address.port != 0 else { throw NetworkRefusal.refused(RouteError.badDestination.localizedDescription) }
    return ProxiedChannel(to: address, host: host, traffic: traffic, identity: identity, router: router)
  }

  /// Asks the proxy for UDP. If it refuses, the router hears it and turns off what needs UDP, with words people can read.
  func datagrams(receive: @escaping @Sendable (Data, PeerAddress) -> Void) async throws -> any DatagramRelay {
    do {
      let datagrams = try await ProxyDatagrams.open(proxy, router: router) { payload, host, port in
        receive(payload, PeerAddress(host: host.description, port: port))
      }
      return ProxyDatagramRelay(datagrams)
    } catch let error as RouteError {
      throw NetworkRefusal.refused(error.localizedDescription)
    }
  }
}

/// SOCKS5's UDP as a way for the engine's datagrams. Names are sent as names, for the proxy to look up.
final class ProxyDatagramRelay: DatagramRelay {
  private let datagrams: ProxyDatagrams

  init(_ datagrams: ProxyDatagrams) { self.datagrams = datagrams }

  func send(_ data: Data, to address: PeerAddress) -> Bool {
    guard let host = RouteHost(address.host) else { return false }
    return datagrams.send(data, to: host, port: address.port)
  }

  var isOpen: Bool { datagrams.isOpen }

  func close() { datagrams.close() }

  deinit { datagrams.close() }
}

/// A connection to a peer through the proxy. It's made when it opens, through the proxy the factory decided on and no other:
/// if the route changed in between, it doesn't open, and the transfer tries again the new way. Once open, it closes by itself
/// as soon as the route changes, like everything the router makes.
final class ProxiedChannel: PeerChannel {
  private enum State: Sendable {
    case idle
    case opening(Task<RoutedStream, any Error>)
    case open(RoutedStream)
    case closed
  }

  let remoteAddress: PeerAddress?
  private let host: RouteHost
  private let traffic: TrafficKind
  private let identity: String
  private let router: NetworkRouter
  private let state = Mutex(State.idle)

  init(to address: PeerAddress, host: RouteHost, traffic: TrafficKind, identity: String, router: NetworkRouter) {
    remoteAddress = address
    self.host = host
    self.traffic = traffic
    self.identity = identity
    self.router = router
  }

  var kind: PeerChannelKind { .proxied }
  /// Through a proxy, this device's own end says nothing that anyone should be told.
  var localAddress: PeerAddress? { nil }

  private var stream: RoutedStream? {
    state.withLock { state in
      if case .open(let stream) = state { stream } else { nil }
    }
  }

  func open(timeout: Duration) async throws {
    let (host, port, traffic, identity, router) = (self.host, remoteAddress?.port ?? 0, self.traffic, self.identity, self.router)
    let opening: Task<RoutedStream, any Error>? = state.withLock { state in
      guard case .idle = state else { return nil }
      let task = Task<RoutedStream, any Error> {
        let route = try await router.route(for: traffic, host: host, transport: .tcp, waitingAtMost: .zero)
        guard route.proxy?.identity == identity else { throw ChannelError.refused(String(localized: "The way to the proxy changed.")) }
        return try await router.open(route, to: host, port: port, timeout: timeout)
      }
      state = .opening(task)
      return task
    }
    guard let opening else { throw ChannelError.closed }
    let stream: RoutedStream
    do {
      stream = try await withTaskCancellationHandler {
        try await opening.value
      } onCancel: {
        opening.cancel()
      }
    } catch {
      close()
      throw Self.failure(error)
    }
    let isOpen = state.withLock { state -> Bool in
      guard case .opening = state else { return false }
      state = .open(stream)
      return true
    }
    guard isOpen else {
      stream.close()
      throw ChannelError.closed
    }
  }

  func receive(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    guard let stream else { throw ChannelError.closed }
    do { return try await stream.receive(exactly: count) } catch { throw Self.failure(error) }
  }

  func receive(upTo maximum: Int) async throws -> Data {
    guard let stream else { throw ChannelError.closed }
    do { return try await stream.receive(upTo: maximum) } catch { throw Self.failure(error) }
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    guard let stream else { return completion(ChannelError.closed) }
    stream.enqueue(data) { error in completion(error.map(Self.failure)) }
  }

  func close() {
    let previous = state.withLock { state -> State in
      defer { state = .closed }
      return state
    }
    switch previous {
    case .opening(let task): task.cancel()
    case .open(let stream): stream.close()
    case .idle, .closed: break
    }
  }

  /// What went wrong, the way the engine's other connections say it.
  static func failure(_ error: any Error) -> any Error {
    if error is ChannelError || error is CancellationError { return error }
    guard let route = error as? RouteError else { return ChannelError.refused(error.localizedDescription) }
    switch route {
    case .closed: return ChannelError.closed
    case .timedOut: return ChannelError.timedOut
    default: return ChannelError.refused(route.localizedDescription)
    }
  }
}
