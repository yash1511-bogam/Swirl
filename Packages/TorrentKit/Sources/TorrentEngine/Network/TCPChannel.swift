import Foundation
import Network
import Synchronization

enum ChannelError: Error, Sendable, CustomStringConvertible {
  case timedOut
  case closed
  case refused(String)
  case protocolViolation(String)

  var description: String {
    switch self {
    case .timedOut: String(localized: "Connection timed out")
    case .closed: String(localized: "Connection closed")
    case .refused(let why): String(localized: "Connection failed: \(why)")
    case .protocolViolation(let why): "Protocol violation: \(why)"
    }
  }
}

/// An async wrapper around a Network.framework TCP connection: the first kind of `PeerChannel`.
///
/// Reads are exact-length, which maps naturally onto length-prefixed protocols. Every
/// suspension point is cancellation-aware: cancelling the awaiting task cancels the connection.
final class TCPChannel: PeerChannel {
  let connection: NWConnection
  private let queue: DispatchQueue
  private let readyState = Mutex<ReadyState>(.pending([]))

  private enum ReadyState {
    case pending([CheckedContinuation<Void, Error>])
    case ready
    case failed(String)
  }

  /// - Parameter interface: The only interface the connection may use, if the policy asks for one.
  static func parameters(timeout: Int, interface: NWInterface? = nil) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = timeout
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 120
    let parameters = NWParameters(tls: nil, tcp: tcp)
    if let interface { parameters.requiredInterface = interface }
    return parameters
  }

  /// An outgoing connection. `NetworkFactory` makes them, after asking its policy.
  init(to address: PeerAddress, timeout: Int = 8, interface: NWInterface? = nil) {
    connection = NWConnection(to: address.endpoint, using: Self.parameters(timeout: timeout, interface: interface))
    queue = DispatchQueue(label: "Swirl.tcp", qos: .utility)
  }

  /// An accepted incoming connection.
  init(accepted connection: NWConnection) {
    self.connection = connection
    queue = DispatchQueue(label: "Swirl.tcp.in", qos: .utility)
  }

  var kind: PeerChannelKind { .tcp }
  var remoteAddress: PeerAddress? { PeerAddress(endpoint: connection.endpoint) }
  var localAddress: PeerAddress? { connection.currentPath?.localEndpoint.flatMap { PeerAddress(endpoint: $0) } }

  /// Starts the connection and waits until it is ready.
  func open(timeout: Duration = .seconds(9)) async throws {
    connection.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready: self.resolve(nil)
      case .failed(let error): self.resolve(error.localizedDescription)
      case .waiting(let error): self.resolve(error.localizedDescription)
      case .cancelled: self.resolve("cancelled")
      default: break
      }
    }
    connection.start(queue: queue)
    let watchdog = Task { [weak self] in
      // A cancelled sleep returns early; only a real timeout may fail the connection.
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      self?.resolve("timed out")
    }
    defer { watchdog.cancel() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let immediate: Result<Void, Error>? = readyState.withLock { state in
          switch state {
          case .pending(var waiters):
            waiters.append(continuation)
            state = .pending(waiters)
            return nil
          case .ready: return .success(())
          case .failed(let why): return .failure(ChannelError.refused(why))
          }
        }
        if let immediate { continuation.resume(with: immediate) }
      }
    } onCancel: {
      end()
    }
  }

  private func resolve(_ failure: String?) {
    let (waiters, transitioned): ([CheckedContinuation<Void, Error>], Bool) = readyState.withLock { state in
      guard case .pending(let waiters) = state else { return ([], false) }
      state = failure.map { .failed($0) } ?? .ready
      return (waiters, true)
    }
    for waiter in waiters {
      if let failure { waiter.resume(throwing: ChannelError.refused(failure)) } else { waiter.resume() }
    }
    if transitioned, failure != nil { end() }
  }

  /// Receives exactly `count` bytes.
  func receive(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
          if let data, data.count == count {
            continuation.resume(returning: data)
          } else if let error {
            continuation.resume(throwing: Self.failure(of: error))
          } else if isComplete {
            continuation.resume(throwing: ChannelError.closed)
          } else {
            continuation.resume(throwing: ChannelError.protocolViolation("short read"))
          }
        }
      }
    } onCancel: {
      end()
    }
  }

  /// Why a read failed. Apple's connections give the last bytes and the end together, and answer a read after that with
  /// "No message available": that's the end, as an ordinary socket reports it, and no failure.
  private static func failure(of error: NWError) -> ChannelError {
    #if canImport(Darwin)
    if case .posix(.ENODATA) = error { return .closed }
    #endif
    return .refused(error.localizedDescription)
  }

  /// Receives whatever is available, between 1 and `maximum` bytes.
  func receive(upTo maximum: Int) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, isComplete, error in
          if let data, !data.isEmpty {
            continuation.resume(returning: data)
          } else if let error {
            continuation.resume(throwing: Self.failure(of: error))
          } else if isComplete {
            continuation.resume(throwing: ChannelError.closed)
          } else {
            continuation.resume(returning: Data())
          }
        }
      }
    } onCancel: {
      end()
    }
  }

  /// The connection keeps what it's given in the order it was given, so this needs no queue of its own.
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    connection.send(
      content: data,
      completion: .contentProcessed { error in
        completion(error.map { ChannelError.refused($0.localizedDescription) })
      })
  }

  func send(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { error in
          if let error {
            continuation.resume(throwing: ChannelError.refused(error.localizedDescription))
          } else {
            continuation.resume()
          }
        })
    }
  }

  /// Closes the connection unless the returned task is cancelled in time. Without this, someone who
  /// accepts a connection but never says anything would hold on to it forever.
  func closeAfter(_ timeout: Duration) -> Task<Void, Never> {
    Task { [weak self] in
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      self?.close()
    }
  }

  func close() {
    connection.stateUpdateHandler = nil
    end()
  }

  /// How long the other side has to hang up too.
  private static let patience: TimeInterval = 5

  /// Ends the connection in an orderly way, so that what was sent last still arrives. That waits for the other side, and someone
  /// who sends without ever reading, such as a peer that was just banned, would keep it open. So it's cut off after a while. Elsewhere it ends at once.
  private func end() {
    connection.cancel()
    #if canImport(Darwin)
    queue.asyncAfter(deadline: .now() + Self.patience) { [connection] in connection.forceCancel() }
    #endif
  }
}
