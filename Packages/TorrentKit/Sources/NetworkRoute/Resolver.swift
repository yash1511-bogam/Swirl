#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation
import Network
import Synchronization

/// How a name is looked up the way the route allows.
public enum RouteResolution: Sendable, Hashable {
  case addresses([NumericAddress])
  /// The proxy looks the name up: hand it the name.
  case atProxy(ProxyRoute)
}

extension NetworkRouter {
  /// Looks a name up for something that needs addresses itself, such as the DHT's first nodes. With a proxy, the proxy does
  /// it. Bound to an interface, it asks that interface's name servers and no others. The system's usual way only answers
  /// when the route is direct.
  public func resolve(
    _ name: String, for kind: TrafficKind, transport: Transport = .udp, timeout: Duration = .seconds(10), waitingAtMost limit: Duration? = .seconds(30)
  ) async throws -> RouteResolution {
    guard let host = RouteHost(name) else { throw RouteError.badDestination }
    if let address = host.numeric { return .addresses([address]) }
    let route = try await self.route(for: kind, host: host, transport: transport, waitingAtMost: limit)
    switch route.decision {
    case .proxy(let proxy): return .atProxy(proxy)
    case .direct: return .addresses(try await Self.lookUp(host.description, binding: nil, timeout: timeout))
    case .interface(let binding): return .addresses(try await Self.lookUp(host.description, binding: binding, timeout: timeout))
    case .off(let why): throw RouteError.off(why)
    case .waiting(let why): throw RouteError.notReady(why)
    }
  }

  /// Every address of a name, IPv4 first, within `timeout`.
  static func lookUp(_ name: String, binding: InterfaceBinding?, timeout: Duration) async throws -> [NumericAddress] {
    #if !os(Android)
    // Bound, Network.framework asks the interface's own name servers. It says only the address it would connect to.
    if let binding { return [try await boundLookUp(name, binding: binding, timeout: timeout)] }
    #endif
    return try await firstAnswer(within: timeout) { () throws -> [NumericAddress] in
      #if os(Android)
      return try systemLookUp(name, on: binding?.nwInterface, mustBind: binding != nil)
      #else
      return try systemLookUp(name)
      #endif
    }
  }

  /// What the system's name service says, IPv4 first. On Android, `interface` makes it ask that network's name servers only.
  static func systemLookUp(_ name: String, on interface: NWInterface? = nil, mustBind: Bool = false) throws -> [NumericAddress] {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = Int32(SOCK_STREAM)
    var list: UnsafeMutablePointer<addrinfo>?
    #if os(Android)
    let code: Int32
    if let interface {
      code = AndroidNetwork.getaddrinfo(name, "0", &hints, &list, on: interface)
    } else if mustBind {
      // Bound to a network without a handle: never the others' name servers.
      throw RouteError.cantBind(name)
    } else {
      code = getaddrinfo(name, nil, &hints, &list)
    }
    #else
    let code = getaddrinfo(name, nil, &hints, &list)
    #endif
    guard code == 0 else { throw RouteError.failed(String(cString: gai_strerror(code))) }
    defer { freeaddrinfo(list) }
    var found: [NumericAddress] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ai_next
      if let address = entry.pointee.ai_addr, let ip = NumericAddress(socketAddress: address), !found.contains(ip) { found.append(ip) }
    }
    guard !found.isEmpty else { throw RouteError.failed(name) }
    return found.filter { $0.family == .ipv4 } + found.filter { $0.family == .ipv6 }
  }

  #if !os(Android)
  /// Network.framework looks names up with the name servers of the interface a connection is bound to. A UDP connection is
  /// ready once it's looked up, without sending anything, and then says which address it would use.
  static func boundLookUp(_ name: String, binding: InterfaceBinding, timeout: Duration) async throws -> NumericAddress {
    let parameters = NWParameters.udp
    guard binding.apply(to: parameters) else { throw RouteError.cantBind(binding.name) }
    let stream = NWStream(NWConnection(host: NWEndpoint.Host(name), port: 9, using: parameters))
    defer { stream.close() }
    try await stream.open(timeout: timeout)
    guard let address = stream.remoteAddress else { throw RouteError.failed(name) }
    return address
  }
  #endif
}

/// Whichever comes first: the answer, the time limit or cancellation. The system's lookups can't be stopped, so one that
/// comes too late is dropped.
func firstAnswer<T: Sendable>(within timeout: Duration, _ work: @escaping @Sendable () throws -> T) async throws -> T {
  let answer = OneAnswer<T>()
  return try await withTaskCancellationHandler {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
      answer.wait(with: continuation)
      // On a thread of its own: the system's lookups block, and the threads that tasks share mustn't wait for them.
      DispatchQueue.global(qos: .utility).async { answer.give(Result { try work() }) }
      Task {
        try? await Task.sleep(for: timeout)
        answer.give(.failure(RouteError.timedOut))
      }
    }
  } onCancel: {
    answer.give(.failure(CancellationError()))
  }
}

/// One answer for one who waits, given by whoever is first. What it's given before anyone waits is kept for them.
final class OneAnswer<T: Sendable>: Sendable {
  private enum State: Sendable {
    case empty
    case waiting(CheckedContinuation<T, any Error>)
    case answered(Result<T, any Error>)
    case done
  }
  private let state = Mutex(State.empty)

  func wait(with continuation: CheckedContinuation<T, any Error>) {
    let early: Result<T, any Error>? = state.withLock { state in
      guard case .answered(let result) = state else {
        state = .waiting(continuation)
        return nil
      }
      state = .done
      return result
    }
    if let early { continuation.resume(with: early) }
  }

  func give(_ result: Result<T, any Error>) {
    let waiting: CheckedContinuation<T, any Error>? = state.withLock { state in
      switch state {
      case .empty:
        state = .answered(result)
        return nil
      case .waiting(let continuation):
        state = .done
        return continuation
      case .answered, .done:
        return nil
      }
    }
    waiting?.resume(with: result)
  }
}
