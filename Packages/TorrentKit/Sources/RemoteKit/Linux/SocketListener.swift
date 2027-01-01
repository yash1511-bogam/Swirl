#if os(Linux)
import CLinux
import Foundation
import Glibc
import Synchronization

/// Socket addresses as Glibc writes them.
enum SocketAddress {
  /// The other side of a connection, without an interface's name: an IPv6 link-local address is the same address on every link,
  /// and the limits count it once. An IPv4 address in IPv6's form counts as IPv4.
  static func remote(_ storage: sockaddr_storage) -> RemoteAddress? {
    var storage = storage
    switch Int32(storage.ss_family) {
    case AF_INET:
      return withUnsafeBytes(of: &storage) { raw in
        let address = raw.loadUnaligned(as: sockaddr_in.self)
        let bytes = withUnsafeBytes(of: address.sin_addr) { [UInt8]($0) }
        return RemoteAddress(host: bytes.map { String($0) }.joined(separator: "."), port: UInt16(bigEndian: address.sin_port))
      }
    case AF_INET6:
      return withUnsafeBytes(of: &storage) { raw in
        let address = raw.loadUnaligned(as: sockaddr_in6.self)
        let bytes = LocalNetwork.unmapped(withUnsafeBytes(of: address.sin6_addr) { [UInt8]($0) })
        let host = bytes.count == 4 ? bytes.map { String($0) }.joined(separator: ".") : LocalNetwork.text(ofIPv6: bytes)
        return RemoteAddress(host: host, port: UInt16(bigEndian: address.sin6_port))
      }
    default: return nil
    }
  }

  /// A socket address for numeric addresses only, with its length. Port 0 lets the system choose one.
  static func make(host: String, port: UInt16) -> (storage: sockaddr_storage, length: socklen_t, family: Int32)? {
    guard let bytes = RemoteAddress.bytes(of: host) else { return nil }
    var storage = sockaddr_storage()
    if bytes.count == 4 {
      var four = sockaddr_in()
      four.sin_family = sa_family_t(AF_INET)
      four.sin_port = port.bigEndian
      withUnsafeMutableBytes(of: &four.sin_addr) { $0.copyBytes(from: bytes) }
      withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: four) { target.copyMemory(from: $0) } }
      return (storage, socklen_t(MemoryLayout<sockaddr_in>.size), AF_INET)
    }
    var six = sockaddr_in6()
    six.sin6_family = sa_family_t(AF_INET6)
    six.sin6_port = port.bigEndian
    withUnsafeMutableBytes(of: &six.sin6_addr) { $0.copyBytes(from: bytes) }
    withUnsafeMutableBytes(of: &storage) { target in withUnsafeBytes(of: six) { target.copyMemory(from: $0) } }
    return (storage, socklen_t(MemoryLayout<sockaddr_in6>.size), AF_INET6)
  }

  /// Small packets go out at once, and a connection whose other side vanished is noticed within a few minutes.
  static func prepareStream(_ descriptor: Int32) {
    func set(_ level: Int32, _ option: Int32, _ value: Int32) {
      var value = value
      setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }
    set(Int32(IPPROTO_TCP), TCP_NODELAY, 1)
    set(SOL_SOCKET, SO_KEEPALIVE, 1)
    set(Int32(IPPROTO_TCP), TCP_KEEPIDLE, 60)
    set(Int32(IPPROTO_TCP), TCP_KEEPINTVL, 15)
    set(Int32(IPPROTO_TCP), TCP_KEEPCNT, 4)
  }

  /// The port the system gave a socket.
  static func port(of descriptor: Int32) -> UInt16? {
    var storage = sockaddr_storage()
    var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
    let result = withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
    guard result == 0 else { return nil }
    return remote(storage)?.port
  }
}

/// Listens for devices with TLS on Linux, the counterpart of `RemoteListener` on Apple's systems, on numeric addresses such as
/// `0.0.0.0:7443` and `[::]:7443`. Whose address may start a handshake, whose key may finish it and where a finished link goes
/// are the `Rules`, so that one listener can serve several `RemoteServer`s, as Swirl Server has one for each person.
public final class SocketListener: @unchecked Sendable {
  public struct Rules: Sendable {
    /// Before TLS starts. When it says yes, `finished` follows once.
    public var admits: @Sendable (RemoteAddress) -> Bool
    /// During the handshake, with the fingerprint of the device's key.
    public var accepts: @Sendable (Data) -> Bool
    public var finished: @Sendable (_ address: RemoteAddress, _ succeeded: Bool) -> Void
    /// A link whose handshake is done.
    public var take: @Sendable (any RemoteLink) async -> Void

    public init(
      admits: @escaping @Sendable (RemoteAddress) -> Bool, accepts: @escaping @Sendable (Data) -> Bool,
      finished: @escaping @Sendable (RemoteAddress, Bool) -> Void, take: @escaping @Sendable (any RemoteLink) async -> Void
    ) {
      self.admits = admits
      self.accepts = accepts
      self.finished = finished
      self.take = take
    }

    /// The rules of one server's gate.
    public init(server: RemoteServer) {
      let gate = server.gate
      self.init(
        admits: { gate.admits($0) }, accepts: { gate.accepts(key: $0) }, finished: { gate.finished($0, succeeded: $1) },
        take: { await server.accept($0) })
    }
  }

  /// As long as the handshake may take, as on Apple's systems.
  public static let handshakeTime: Duration = .seconds(10)

  private let sockets: [(descriptor: SocketDescriptor, source: any DispatchSourceRead)]
  /// Where it listens, in the order of the addresses, with the port the system chose for port 0.
  public let ports: [UInt16]
  private let isStopped = Mutex(false)

  /// Starts listening at once. Throws when an address can't be listened on, and then listens nowhere.
  public convenience init(identity: SocketIdentity, addresses: [RemoteAddress], rules: Rules) throws {
    try self.init(identity: identity, bindings: addresses.map { (host: $0.host, port: $0.port) }, rules: rules)
  }

  /// The same with any port, also 0, which lets the system choose one, as the tests do.
  convenience init(identity: SocketIdentity, bindings: [(host: String, port: UInt16)], rules: Rules) throws {
    try self.init(bindings: bindings) { client, address in
      guard rules.admits(address) else {
        close(client)
        return
      }
      let check = PeerCheck { key in key.map(rules.accepts) ?? false }
      Self.handshake(client, address, context: identity.server, check: check, protocolName: RemoteProtocol.applicationProtocol, finished: rules.finished) {
        socket, proven in
        await rules.take(SocketLink(socket, facts: LinkFacts(peerKey: proven.peer, ownKey: identity.key, binding: proven.binding, address: address)))
      }
    }
  }

  /// Listens for a web page's browsers (Docs/REMOTE.md, "The web page") with the same limits for handshakes, and hands over each
  /// connection once TLS is done. Its HTTP is the caller's.
  public convenience init(
    web context: SocketWebContext, addresses: [RemoteAddress], admits: @escaping @Sendable (RemoteAddress) -> Bool,
    finished: @escaping @Sendable (RemoteAddress, Bool) -> Void, take: @escaping @Sendable (SocketStream) async -> Void
  ) throws {
    try self.init(bindings: addresses.map { (host: $0.host, port: $0.port) }) { client, address in
      guard admits(address) else {
        close(client)
        return
      }
      Self.handshake(client, address, context: context.pointer, check: nil, protocolName: context.protocolName, finished: finished) { socket, _ in
        await take(SocketStream(socket, address: address))
      }
    }
  }

  /// Listens on every binding, and hands each accepted connection with its address to `handle`, on the listener's queue.
  private init(bindings: [(host: String, port: UInt16)], handle: @escaping @Sendable (_ client: Int32, _ address: RemoteAddress) -> Void) throws {
    let queue = DispatchQueue(label: "Swirl.remote.listener", qos: .utility)
    var sockets: [(descriptor: SocketDescriptor, source: any DispatchSourceRead)] = []
    var ports: [UInt16] = []
    do {
      for binding in bindings {
        let descriptor = try Self.listen(host: binding.host, port: binding.port)
        let owned = SocketDescriptor(descriptor, sources: 1)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setCancelHandler { owned.sourceEnded() }
        sockets.append((owned, source))
        ports.append(SocketAddress.port(of: descriptor) ?? binding.port)
      }
    } catch {
      for socket in sockets {
        socket.source.cancel()
        socket.source.resume()
      }
      throw error
    }
    self.sockets = sockets
    self.ports = ports
    for socket in sockets {
      let descriptor = socket.descriptor.value, source = ListeningSource(socket.source)
      socket.source.setEventHandler { Self.accept(descriptor, source: source, queue: queue, handle: handle) }
      socket.source.resume()
    }
  }

  public convenience init(server: RemoteServer, identity: SocketIdentity, addresses: [RemoteAddress]) throws {
    try self.init(identity: identity, addresses: addresses, rules: Rules(server: server))
  }

  deinit { stop() }

  /// Stops listening. Connections that are open stay until their server ends them.
  public func stop() {
    let wasStopped = isStopped.withLock { stopped in
      defer { stopped = true }
      return stopped
    }
    guard !wasStopped else { return }
    for socket in sockets where !socket.source.isCancelled { socket.source.cancel() }
  }

  private static func listen(host: String, port: UInt16) throws -> Int32 {
    let shown = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    guard let made = SocketAddress.make(host: host, port: port) else { throw SocketFailure("Remote control listens on numeric addresses only, not \(shown)") }
    let descriptor = socket(made.family, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue), 0)
    guard descriptor >= 0 else { throw SocketFailure("socket", code: errno) }
    var yes: Int32 = 1
    setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    // IPv4 has a socket of its own, so that its addresses never come in IPv6's form.
    if made.family == AF_INET6 { setsockopt(descriptor, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size)) }
    var storage = made.storage
    let bound = withUnsafePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, made.length) } }
    guard bound == 0, Glibc.listen(descriptor, 64) == 0 else {
      let code = errno
      close(descriptor)
      throw SocketFailure("listening on \(shown)", code: code)
    }
    return descriptor
  }

  /// Everything that waits to be accepted.
  private static func accept(_ listener: Int32, source: ListeningSource, queue: DispatchQueue, handle: @Sendable (Int32, RemoteAddress) -> Void) {
    while !source.isCancelled {
      var storage = sockaddr_storage()
      var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let client = withUnsafeMutablePointer(to: &storage) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          swirl_accept4(listener, $0, &length, Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue))
        }
      }
      guard client >= 0 else {
        let code = errno
        if code == EINTR || code == ECONNABORTED { continue }
        if code == EMFILE || code == ENFILE {
          // Out of descriptors: the connection waits, and asking again at once would only spin.
          source.suspend()
          queue.asyncAfter(deadline: .now() + 0.2) { source.resume() }
        }
        return
      }
      guard let address = SocketAddress.remote(storage) else {
        close(client)
        continue
      }
      SocketAddress.prepareStream(client)
      handle(client, address)
    }
  }

  /// TLS on an accepted connection whose address was let in: `finished` says how it went, and a done one goes to `take`.
  private static func handshake(
    _ client: Int32, _ address: RemoteAddress, context: OpaquePointer, check: PeerCheck?, protocolName: String,
    finished: @escaping @Sendable (RemoteAddress, Bool) -> Void, take: @escaping @Sendable (TLSSocket, (peer: Data, binding: Data)) async -> Void
  ) {
    let socket: TLSSocket
    do {
      socket = try TLSSocket(descriptor: client, context: context, check: check, protocolName: protocolName)
    } catch {
      close(client)
      finished(address, false)
      return
    }
    Task {
      do {
        let proven = try await socket.handshake(within: handshakeTime)
        finished(address, true)
        await take(socket, proven)
      } catch {
        finished(address, false)
        socket.close()
      }
    }
  }
}

/// A listening socket's source, for the closures on its queue that pause and resume it. Dispatch sources may be suspended,
/// resumed and asked about from any thread, which their Swift type doesn't say.
final class ListeningSource: @unchecked Sendable {
  private let source: any DispatchSourceRead

  init(_ source: any DispatchSourceRead) { self.source = source }

  var isCancelled: Bool { source.isCancelled }
  func suspend() { source.suspend() }
  func resume() { source.resume() }
}

/// Opens TLS connections to servers from Linux, with this side's identity: the counterpart of `TLSConnector`. It reaches
/// addresses and names, not services announced in the home network, which only the apps look for.
public struct SocketConnector: RemoteConnector {
  public let identity: SocketIdentity

  public init(identity: SocketIdentity) { self.identity = identity }

  public func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink {
    guard case .address(let address) = endpoint else { throw RemoteError.unreachable("Linux only connects to addresses") }
    let descriptor = try await Self.connect(address, within: 10)
    let check = PeerCheck { key in PeerKey.isAccepted(key, pin: pin) }
    let socket: TLSSocket
    do {
      socket = try TLSSocket(descriptor: descriptor, context: identity.client, check: check)
    } catch {
      close(descriptor)
      throw error
    }
    do {
      let proven = try await socket.handshake(within: .seconds(12))
      return SocketLink(socket, facts: LinkFacts(peerKey: proven.peer, ownKey: identity.key, binding: proven.binding, address: nil))
    } catch {
      socket.close()
      // The server answered with another key than the paired one.
      if let pin, let seen = check.seen.withLock({ $0 }), !seen.matches(pin) { throw RemoteError.wrongServer }
      throw error
    }
  }

  /// Finds the address and connects, one address after another, on a thread of its own, since the system's name lookup blocks.
  static func connect(_ address: RemoteAddress, within seconds: Int) async throws -> Int32 {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, any Error>) in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(with: Result { try connectNow(address, within: seconds) })
      }
    }
  }

  private static func connectNow(_ address: RemoteAddress, within seconds: Int) throws -> Int32 {
    var hints = addrinfo()
    hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    hints.ai_flags = AI_NUMERICSERV | AI_ADDRCONFIG
    var list: UnsafeMutablePointer<addrinfo>?
    let found = getaddrinfo(address.host, String(address.port), &hints, &list)
    guard found == 0, let list else { throw RemoteError.unreachable(String(cString: gai_strerror(found))) }
    defer { freeaddrinfo(list) }
    var last = ECONNREFUSED
    var next: UnsafeMutablePointer<addrinfo>? = list
    while let entry = next {
      next = entry.pointee.ai_next
      guard let target = entry.pointee.ai_addr else { continue }
      let descriptor = socket(entry.pointee.ai_family, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue) | Int32(SOCK_NONBLOCK.rawValue), 0)
      guard descriptor >= 0 else {
        last = errno
        continue
      }
      SocketAddress.prepareStream(descriptor)
      if Glibc.connect(descriptor, target, entry.pointee.ai_addrlen) == 0 { return descriptor }
      guard errno == EINPROGRESS else {
        last = errno
        close(descriptor)
        continue
      }
      var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
      var code: Int32 = ETIMEDOUT
      if poll(&waiting, 1, Int32(seconds * 1000)) == 1 {
        var size = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &size)
      }
      if code == 0 { return descriptor }
      last = code
      close(descriptor)
    }
    throw RemoteError.unreachable(String(cString: strerror(last)))
  }
}
#endif
