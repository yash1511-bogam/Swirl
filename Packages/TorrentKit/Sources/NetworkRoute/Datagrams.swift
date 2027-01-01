import Foundation
import Network
import Synchronization

/// UDP through a SOCKS5 proxy (RFC 1928, UDP ASSOCIATE), for the DHT, uTP and UDP trackers. Every datagram goes to the proxy
/// with a header that says where to, so names are looked up there too. It lasts as long as its TCP connection to the proxy.
public final class ProxyDatagrams: Sendable {
  public typealias Receive = @Sendable (_ payload: Data, _ from: RouteHost, _ port: UInt16) -> Void

  public let route: ProxyRoute
  private let control: any ByteStream
  private let socket: NWConnection
  private let handler: Receive
  private let isClosed = Flag()
  private let hasHeard = Flag()
  private let router: NetworkRouter?

  /// The largest datagram it sends, with the header: what fits into one UDP datagram with the longest name.
  public static let largest = 65_507 - 262

  private init(route: ProxyRoute, control: any ByteStream, socket: NWConnection, router: NetworkRouter?, handler: @escaping Receive) {
    self.route = route
    self.control = control
    self.socket = socket
    self.router = router
    self.handler = handler
  }

  /// Asks the proxy for UDP. When it says no, this throws `RouteError.proxy(.udpRefused)` and tells the router, which then
  /// turns off what needs UDP and says why.
  public static func open(
    _ route: ProxyRoute, router: NetworkRouter?, timeout: Duration = .seconds(15), receive: @escaping Receive
  ) async throws -> ProxyDatagrams {
    let server = route.server
    guard server.canCarryUDP else { throw RouteError.off(.proxyWithoutUDP) }
    guard let proxyHost = RouteHost(server.host) else { throw RouteError.proxy(.unreachable(server.host)) }
    let control: NWStream
    do {
      control = try await NetworkRouter.dial(proxyHost, server.port, binding: route.binding, toProxy: true, timeout: timeout)
    } catch RouteError.failed(let why) {
      throw RouteError.proxy(.unreachable(why))
    } catch RouteError.timedOut {
      throw RouteError.proxy(.timedOut)
    }
    let bound: SOCKS5.Bound
    do {
      bound = try await withDeadline(timeout, closing: control, timeout: RouteError.proxy(.timedOut)) {
        try await SOCKS5.associate(control, login: server.login)
      }
    } catch {
      control.close()
      let failure = NetworkRouter.handshakeFailure(error)
      if case RouteError.proxy(.udpRefused)? = failure as? RouteError { router?.note(.refused, for: server) }
      throw failure
    }
    // An address of zeros means the proxy's own, which RFC 1928 leaves open and most proxies say. One behind a router or in a
    // container may say its loopback or an address that only means something there: then its own is meant as well.
    let proxyAddress = control.remoteAddress
    var given = bound.host
    if given == nil || given?.numeric?.isUnspecified == true {
      given = proxyAddress.map(RouteHost.address) ?? proxyHost
    } else if let said = given?.numeric, let proxyAddress, said.isLoopback || said.isPrivate, !proxyAddress.isLoopback, !proxyAddress.isPrivate {
      given = .address(proxyAddress)
    }
    guard let relay = given, bound.port != 0 else {
      control.close()
      throw RouteError.proxy(.notAProxy)
    }
    let parameters = NWParameters.udp
    if let binding = route.binding, !binding.apply(to: parameters) {
      control.close()
      throw RouteError.cantBind(binding.name)
    }
    // Connected to the proxy's relay, so that only what comes from there arrives.
    let socket = NWConnection(host: NWEndpoint.Host(relay.description), port: NWEndpoint.Port(rawValue: bound.port) ?? .any, using: parameters)
    let datagrams = ProxyDatagrams(route: route, control: control, socket: socket, router: router, handler: receive)
    datagrams.start()
    return datagrams
  }

  private func start() {
    socket.stateUpdateHandler = { [weak self] state in
      switch state {
      case .failed, .cancelled: self?.close()
      default: break
      }
    }
    socket.start(queue: DispatchQueue(label: "Swirl.route.datagrams", qos: .utility))
    receive()
    // The association ends with its TCP connection, so the proxy closing that one ends this too.
    let control = self.control
    Task.detached { [weak self] in
      while (try? await control.receive(upTo: 1_024)) != nil {}
      self?.close()
    }
  }

  private func receive() {
    socket.receiveMessage { [weak self] data, _, _, error in
      guard let self, !self.isClosed.isSet else { return }
      if let data, let datagram = SOCKS5.parseDatagram(data) {
        if self.hasHeard.set() { self.router?.note(.works, for: self.route.server) }
        self.handler(datagram.payload, datagram.host, datagram.port)
      }
      if error == nil { self.receive() } else { self.close() }
    }
  }

  /// Sends a datagram through the proxy. False when it can't go: too large, or closed.
  @discardableResult
  public func send(_ payload: Data, to host: RouteHost, port: UInt16) -> Bool {
    guard !isClosed.isSet, payload.count <= Self.largest, port != 0 else { return false }
    socket.send(content: SOCKS5.datagram(payload, to: host, port: port), completion: .idempotent)
    return true
  }

  public var isOpen: Bool { !isClosed.isSet }

  public func close() {
    guard isClosed.set() else { return }
    socket.cancel()
    control.close()
  }

  /// One that's let go of ends too: otherwise the proxy's connection, and the task that waits on it, would stay.
  deinit { close() }
}
