#if canImport(Security)
import Foundation
import Network
import NetworkRoute
import Security
import Synchronization

/// TLS 1.3 as remote control uses it on Apple's systems, with Network.framework: both sides show a certificate, each checks the
/// other's key itself, and nothing is resumed from an earlier connection, so a recorded one can't be played again.
enum TLSParameters {
  /// - Parameter accepts: Decides about the other side by the SHA-256 of its public key, or nil for a key that isn't P-256.
  static func parameters(identity: RemoteIdentity, queue: DispatchQueue, accepts: @escaping @Sendable (Data?) -> Bool) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    if let local = sec_identity_create(identity.identity) { sec_protocol_options_set_local_identity(options, local) }
    sec_protocol_options_set_peer_authentication_required(options, true)
    sec_protocol_options_set_tls_resumption_enabled(options, false)
    sec_protocol_options_set_tls_tickets_enabled(options, false)
    sec_protocol_options_add_tls_application_protocol(options, RemoteProtocol.applicationProtocol)
    sec_protocol_options_set_verify_block(
      options,
      { _, trust, complete in
        // Nobody vouches for these certificates, so the system's trust isn't asked: only the key counts.
        let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
        complete(accepts(chain?.first.flatMap(RemoteIdentity.fingerprint(of:))))
      }, queue)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 60
    tcp.connectionTimeout = 10
    return NWParameters(tls: tls, tcp: tcp)
  }

  /// What TLS proved, once the connection is ready.
  static func facts(of connection: NWConnection, ownKey: Data, address: RemoteAddress?) throws -> LinkFacts {
    guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { throw RemoteError.invalidMessage }
    let security = metadata.securityProtocolMetadata
    guard sec_protocol_metadata_get_negotiated_tls_protocol_version(security) == .TLSv13, protocolName(of: security) == RemoteProtocol.applicationProtocol else {
      throw RemoteError.invalidMessage
    }
    let peer = Shared<Data?>(nil)
    _ = sec_protocol_metadata_access_peer_certificate_chain(security) { certificate in
      let fingerprint = RemoteIdentity.fingerprint(of: sec_certificate_copy_ref(certificate).takeRetainedValue())
      peer.withLock { if $0 == nil { $0 = fingerprint } }
    }
    let label = RemoteProtocol.exporterLabel
    guard let key = peer.withLock({ $0 }), let secret = sec_protocol_metadata_create_secret(security, label.utf8.count, label, 32) else {
      throw RemoteError.invalidMessage
    }
    let binding = Data(secret as DispatchData)
    guard binding.count == 32 else { throw RemoteError.invalidMessage }
    return LinkFacts(peerKey: key, ownKey: ownKey, binding: binding, address: address)
  }

  /// The protocol name both sides agreed on (ALPN), or nil without one.
  static func protocolName(of security: sec_protocol_metadata_t) -> String? {
    guard let name = sec_protocol_metadata_copy_negotiated_protocol(security) else { return nil }
    // A copy, which is the caller's to free.
    defer { free(UnsafeMutableRawPointer(mutating: name)) }
    return String(cString: name)
  }
}

/// Waits until a connection is ready, or ends it.
enum Opening {
  static func ready(_ connection: NWConnection, queue: DispatchQueue, within time: Duration) async throws {
    let waiting = Shared<CheckedContinuation<Void, any Error>?>(nil)
    @Sendable func resume(_ result: Result<Void, any Error>) {
      let continuation = waiting.withLock { value in
        defer { value = nil }
        return value
      }
      guard let continuation else { return }
      if case .failure = result {
        connection.stateUpdateHandler = nil
        connection.cancel()
      }
      continuation.resume(with: result)
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        waiting.withLock { $0 = continuation }
        connection.stateUpdateHandler = { state in
          switch state {
          case .ready: resume(.success(()))
          case .failed(let error), .waiting(let error): resume(.failure(RemoteError.unreachable(error.localizedDescription)))
          case .cancelled: resume(.failure(RemoteError.closed))
          default: break
          }
        }
        connection.start(queue: queue)
        // One that its route ended before it could start never says so again.
        queue.async {
          if case .cancelled = connection.state { resume(.failure(RemoteError.closed)) }
        }
        queue.asyncAfter(deadline: .now() + time.timeInterval) { resume(.failure(RemoteError.timedOut)) }
      }
    } onCancel: {
      resume(.failure(CancellationError()))
    }
  }
}

/// A TLS connection of Network.framework.
final class TLSLink: RemoteLink {
  let connection: NWConnection
  let facts: LinkFacts
  private let queued = Shared(0)
  /// Ends the connection once remote control's way changes. Kept for as long as the link is.
  private let watch: RouteWatch?

  init(_ connection: NWConnection, facts: LinkFacts, watch: RouteWatch? = nil) {
    self.connection = connection
    self.facts = facts
    self.watch = watch
  }

  var provesKey: Bool { true }

  func send(_ bytes: Data) {
    let count = bytes.count, queued = queued, connection = connection
    queued.withLock { $0 += count }
    connection.send(
      content: bytes,
      completion: .contentProcessed { error in
        queued.withLock { $0 -= count }
        if error != nil { connection.cancel() }
      })
  }

  var pendingBytes: Int { queued.withLock { $0 } }

  func receive(maximum: Int) async throws -> Data {
    let connection = connection
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, _ in
          if let data, !data.isEmpty {
            continuation.resume(returning: data)
          } else {
            // Nothing more comes: the other side closed, or the connection failed.
            continuation.resume(throwing: RemoteError.closed)
          }
        }
      }
    } onCancel: {
      connection.cancel()
    }
  }

  func close() {
    watch?.cancel()
    connection.stateUpdateHandler = nil
    connection.cancel()
  }

  func finish(with bytes: Data) {
    let connection = connection
    connection.send(content: bytes, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    // Whatever the other side does, the connection is over within a second.
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { connection.forceCancel() }
  }
}

/// Opens TLS connections to servers, with this device's identity, the way the route says for remote control: it waits
/// while that isn't ready, such as for the VPN, goes bound to the route's interface or through Swirl's relay, and ends once
/// the way changes. A process that never configures `router`, such as the command line `swirl`, goes straight there.
public struct TLSConnector: RemoteConnector {
  public let identity: RemoteIdentity
  let router: NetworkRouter
  let relay: LocalRelay
  /// How long a connection waits for remote control's way.
  let waitTime: Duration

  public init(identity: RemoteIdentity, router: NetworkRouter = .shared, relay: LocalRelay = .shared) {
    self.init(identity: identity, router: router, relay: relay, waitTime: RemoteRoute.waitTime)
  }

  init(identity: RemoteIdentity, router: NetworkRouter, relay: LocalRelay, waitTime: Duration) {
    self.identity = identity
    self.router = router
    self.relay = relay
    self.waitTime = waitTime
  }

  public func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink {
    // Before anything is made: while the way isn't there or is off, nothing starts.
    let way = try await RemoteRoute.connecting(to: endpoint, router: router, relay: relay, waitingAtMost: waitTime)
    let queue = DispatchQueue(label: "Swirl.remote.connection", qos: .userInitiated)
    let seen = Shared<Data?>(nil)
    let parameters = TLSParameters.parameters(identity: identity, queue: queue) { key in
      guard let key else { return false }
      seen.withLock { $0 = key }
      return pin.map { key.matches($0) } ?? true
    }
    try RemoteRoute.apply(way, to: parameters)
    let connection = NWConnection(to: endpoint.network, using: parameters)
    // Watched before it starts, so that a way that changes from now on ends it, also while it opens.
    let watch = RemoteRoute.hold(connection, by: way.route, router: router)
    guard router.isCurrent(way.route) else {
      watch.cancel()
      throw RemoteError.closed
    }
    do {
      try await Opening.ready(connection, queue: queue, within: .seconds(12))
    } catch {
      watch.cancel()
      // The server answered with another key than the paired one.
      if let pin, let key = seen.withLock({ $0 }), !key.matches(pin) { throw RemoteError.wrongServer }
      throw error
    }
    do {
      return TLSLink(connection, facts: try TLSParameters.facts(of: connection, ownKey: identity.key, address: nil), watch: watch)
    } catch {
      watch.cancel()
      connection.cancel()
      throw error
    }
  }
}

/// Listens for devices, with TLS, and announces the server in the home network. Each connection goes to the server once its
/// handshake is done; addresses that the server's rules don't allow are let go before that.
///
/// It listens the way the route says for remote control: on every network while that's direct, and only on the route's
/// interface while it's bound, where it isn't announced. Through the proxy, which can't carry connections from others, while
/// the way waits and while it's off, it doesn't listen at all, and `start` says why with the route's `RouteError`. Once the way
/// changes, such as when the VPN goes away, it stops by itself with every connection it took, and its owner, which sees
/// `isCurrent` turn false, starts a new one the new way.
public final class RemoteListener: Sendable {
  private let server: RemoteServer
  private let identity: RemoteIdentity
  private let wanted: NWEndpoint.Port
  private let service: String?
  private let router: NetworkRouter
  private let queue: DispatchQueue
  private let state = Mutex(Listening())

  private struct Listening: Sendable {
    var listener: NWListener?
    /// The way it listens, once it does.
    var route: Route?
    var watch: RouteWatch?
    var isStopped = false
  }

  /// - Parameter service: The name to announce in the home network (Bonjour), or nil to announce nothing.
  public init(server: RemoteServer, identity: RemoteIdentity, port: UInt16, service: String?, router: NetworkRouter = .shared) {
    self.server = server
    self.identity = identity
    wanted = NWEndpoint.Port(rawValue: port) ?? .any
    self.service = service
    self.router = router
    queue = DispatchQueue(label: "Swirl.remote.listener", qos: .utility)
  }

  public var port: UInt16? { state.withLock { $0.listener?.port?.rawValue } }

  /// The interface it listens on alone, while remote control's way is bound to one.
  public var binding: InterfaceBinding? { state.withLock { $0.route?.binding } }

  /// Whether it still listens the way remote control goes. Once that changes, it has stopped by itself.
  public var isCurrent: Bool {
    let route = state.withLock { $0.isStopped ? nil : $0.route }
    return route.map { router.isCurrent($0) } ?? false
  }

  /// Starts listening the way remote control may go now, and gives back the port once the system has it. Fails with the
  /// route's `RouteError` when that way doesn't let it listen, and otherwise such as when the port is taken.
  @discardableResult
  public func start() async throws -> UInt16 {
    let route = try await RemoteRoute.listening(router: router)
    let gate = server.gate
    let parameters = TLSParameters.parameters(identity: identity, queue: queue) { key in key.map { gate.accepts(key: $0) } ?? false }
    if let binding = route.binding, !binding.apply(to: parameters) { throw RouteError.cantBind(binding.name) }
    let listener = try NWListener(using: parameters, on: wanted)
    // Announcing goes out on the home network, so only while remote control may go there.
    if let service, route.decision == .direct {
      // The start of the fingerprint lets paired devices know their server again, wherever it moved.
      let record = NWTXTRecord(["v": RemoteProtocol.versions.map { String($0) }.joined(separator: ","), "id": String(server.key.hex.prefix(16))])
      listener.service = NWListener.Service(name: service, type: RemoteProtocol.serviceType, domain: nil, txtRecord: record)
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { return connection.cancel() }
      self.accept(connection, on: route)
    }
    let isTaken = state.withLock { state in
      guard !state.isStopped, state.listener == nil else { return false }
      state.listener = listener
      state.route = route
      return true
    }
    guard isTaken else { throw RemoteError.closed }
    // Watched before it starts. A way that changed already stopped it.
    let watch = router.watch(route) { [weak self] in self?.lostItsWay() }
    state.withLock { $0.watch = watch }
    guard router.isCurrent(route) else { throw RemoteError.closed }
    let waiting = Shared<CheckedContinuation<UInt16, any Error>?>(nil)
    @Sendable func resume(_ result: Result<UInt16, any Error>) {
      let continuation = waiting.withLock { value in
        defer { value = nil }
        return value
      }
      continuation?.resume(with: result)
    }
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
      waiting.withLock { $0 = continuation }
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          if let port = listener.port { resume(.success(port.rawValue)) } else { resume(.failure(RemoteError.closed)) }
        case .failed(let error), .waiting(let error): resume(.failure(RemoteError.unreachable(error.localizedDescription)))
        case .cancelled: resume(.failure(RemoteError.closed))
        default: break
        }
      }
      listener.start(queue: queue)
      // One that its way stopped before it could start never says so again.
      queue.async {
        if case .cancelled = listener.state { resume(.failure(RemoteError.closed)) }
      }
    }
  }

  public func stop() {
    let (listener, watch) = state.withLock { state in
      state.isStopped = true
      defer {
        state.listener = nil
        state.watch = nil
      }
      return (state.listener, state.watch)
    }
    watch?.cancel()
    listener?.cancel()
  }

  /// Remote control goes another way now: it stops listening, and the connections it took end by their own watches.
  private func lostItsWay() {
    let listener = state.withLock { state in
      defer { state.listener = nil }
      return state.listener
    }
    listener?.cancel()
  }

  private func accept(_ connection: NWConnection, on route: Route) {
    guard let address = RemoteAddress(connection.endpoint), server.gate.admits(address) else { return connection.cancel() }
    let server = server, key = identity.key
    // Ends with the way it came, such as when the VPN goes away.
    let watch = RemoteRoute.hold(connection, by: route, router: router)
    guard router.isCurrent(route) else {
      watch.cancel()
      return connection.cancel()
    }
    let queue = DispatchQueue(label: "Swirl.remote.connection", qos: .utility)
    Task {
      do {
        try await Opening.ready(connection, queue: queue, within: .seconds(10))
        let facts = try TLSParameters.facts(of: connection, ownKey: key, address: address)
        server.gate.finished(address, succeeded: true)
        await server.accept(TLSLink(connection, facts: facts, watch: watch))
      } catch {
        watch.cancel()
        server.gate.finished(address, succeeded: false)
        connection.cancel()
      }
    }
  }
}

extension RemoteAddress {
  init?(_ endpoint: NWEndpoint) {
    guard case .hostPort(let host, let port) = endpoint else { return nil }
    switch host {
    case .ipv4(let address): self.init(host: address.rawValue.map { String($0) }.joined(separator: "."), port: port.rawValue)
    case .ipv6(let address): self.init(host: LocalNetwork.text(ofIPv6: [UInt8](address.rawValue)), port: port.rawValue)
    case .name(let name, _): self.init(host: name, port: port.rawValue)
    @unknown default: return nil
    }
  }
}

extension RemoteEndpoint {
  var network: NWEndpoint {
    switch self {
    case .address(let address): .hostPort(host: NWEndpoint.Host(address.host), port: NWEndpoint.Port(rawValue: address.port) ?? .any)
    case .service(let name, let domain): .service(name: name, type: RemoteProtocol.serviceType, domain: domain, interface: nil)
    }
  }
}
#endif
