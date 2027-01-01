#if os(Android)
import Android
#else
import CLinux
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

/// Accepts connections on a port, from IPv4 and IPv6.
public final class NWListener: @unchecked Sendable {
  public enum State: Equatable, Sendable {
    case setup, ready, cancelled
    case waiting(NWError)
    case failed(NWError)
  }

  public var newConnectionHandler: (@Sendable (NWConnection) -> Void)?
  public var stateUpdateHandler: (@Sendable (State) -> Void)?
  public var state: State { current.withLock { $0 } }
  public var port: NWEndpoint.Port? { bound.withLock { $0 } }

  private let current = Mutex(State.setup)
  private let bound = Mutex<NWEndpoint.Port?>(nil)
  private let parameters: NWParameters
  private let wanted: NWEndpoint.Port
  private let lock = NSLock()
  private var source: (any DispatchSourceRead)?

  public init(using parameters: NWParameters, on port: NWEndpoint.Port = .any) throws {
    self.parameters = parameters
    wanted = port
  }

  deinit { source?.cancel() }

  public func start(queue: DispatchQueue) {
    let fd: Int32
    do { fd = try open() } catch {
      let error = error as? NWError ?? .posix(EIO)
      return queue.async { self.report(.failed(error)) }
    }
    var address = SocketAddress()
    _ = address.fill { getsockname(fd, $0, $1) }
    if case .hostPort(_, let port)? = address.endpoint { bound.withLock { $0 = port } }

    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in
      while let self {
        var address = SocketAddress()
        let client = address.fill { acceptConnection(fd, $0, $1, Int32(SOCK_NONBLOCK) | Int32(SOCK_CLOEXEC)) }
        guard client >= 0 else {
          // Out of files: waits a little instead of being asked again at once.
          if errno == EMFILE || errno == ENFILE { usleep(50_000) }
          return
        }
        guard let endpoint = address.endpoint, let handler = self.newConnectionHandler else {
          close(client)
          continue
        }
        handler(NWConnection(accepted: client, from: endpoint, using: self.parameters))
      }
    }
    source.setCancelHandler { close(fd) }
    lock.withLock { self.source = source }
    source.resume()
    queue.async { self.report(.ready) }
  }

  public func cancel() {
    let source = lock.withLock {
      defer { self.source = nil }
      return self.source
    }
    source?.cancel()
    report(.cancelled)
  }

  private func report(_ state: State) {
    current.withLock { $0 = state }
    stateUpdateHandler?(state)
  }

  private func open() throws -> Int32 {
    var addresses: [SocketAddress] = []
    if case .hostPort(let host, let port)? = parameters.requiredLocalEndpoint {
      if case .ipv4(let four) = host { addresses = [SocketAddress(four, port.rawValue)] }
    } else {
      addresses = [
        SocketAddress(IPv6Address(Data(count: 16))!, wanted.rawValue),
        // A phone without any IPv6.
        SocketAddress(IPv4Address(Data(count: 4))!, wanted.rawValue),
      ]
    }
    var failure: Int32 = EADDRNOTAVAIL
    for address in addresses {
      let fd = socket(address.family, Int32(SOCK_STREAM) | Int32(SOCK_CLOEXEC) | Int32(SOCK_NONBLOCK), 0)
      guard fd >= 0 else {
        failure = errno
        continue
      }
      // Bound to one network if it has to be, before anyone can connect: otherwise it doesn't listen at all.
      if let interface = parameters.requiredInterface {
        let code = interface.bind(socket: fd)
        guard code == 0 else {
          failure = code
          close(fd)
          continue
        }
      }
      var yes: Int32 = 1, no: Int32 = 0
      let size = socklen_t(MemoryLayout<Int32>.size)
      setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, size)
      if address.family == AF_INET6 { setsockopt(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &no, size) }
      if address.use({ bind(fd, $0, $1) }) == 0, listen(fd, 128) == 0 { return fd }
      failure = errno
      close(fd)
    }
    throw NWError.posix(failure)
  }
}

/// `accept4`, which glibc only declares for programs that ask for GNU's additions.
private func acceptConnection(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>, _ flags: Int32) -> Int32 {
  #if os(Android)
  return accept4(fd, address, length, flags)
  #else
  return swirl_accept4(fd, address, length, flags)
  #endif
}
