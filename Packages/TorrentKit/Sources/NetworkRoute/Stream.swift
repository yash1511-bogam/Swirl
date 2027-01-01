import Foundation
import Network
import Synchronization

/// Bytes in both directions, in order: a TCP connection, maybe through a proxy. Closing it makes whatever waits on it fail.
protocol ByteStream: AnyObject, Sendable {
  /// The other end in numbers, once connected, if it's known.
  var remoteAddress: NumericAddress? { get }
  func receive(exactly count: Int) async throws -> Data
  /// Between 1 and `maximum` bytes. At the end it throws `RouteError.closed`.
  func receive(upTo maximum: Int) async throws -> Data
  /// Takes bytes for sending and returns at once. They leave in the order of the calls, and `completion` is called once.
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void)
  func close()
}

extension ByteStream {
  func send(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      enqueue(data) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
  }
}

/// Set once, read from anywhere.
final class Flag: Sendable {
  private let value = Mutex(false)
  var isSet: Bool { value.withLock { $0 } }
  /// Sets it, and says whether this was the first time.
  @discardableResult
  func set() -> Bool {
    value.withLock { value in
      defer { value = true }
      return !value
    }
  }
}

/// Runs `body`, and closes `stream` if it isn't done in time. What fails because of that fails with `timeout`. A proxy that
/// answers slowly, or a program that connects and then says nothing, ends this way.
func withDeadline<T>(_ limit: Duration, closing stream: any ByteStream, timeout: any Error, _ body: () async throws -> T) async throws -> T {
  let expired = Flag()
  let watchdog = Task {
    guard (try? await Task.sleep(for: limit)) != nil else { return }
    expired.set()
    stream.close()
  }
  defer { watchdog.cancel() }
  do {
    return try await body()
  } catch {
    if expired.isSet { throw timeout }
    throw error
  }
}

/// A TCP connection of Network.framework, or of its stand-in on Android, which binds to a network in the same way.
final class NWStream: ByteStream {
  let connection: NWConnection
  private let queue = DispatchQueue(label: "Swirl.route.stream", qos: .utility)
  private let state = Mutex(OpenState.pending([]))

  private enum OpenState: Sendable {
    case pending([CheckedContinuation<Void, any Error>])
    case ready
    case failed(RouteError)
  }

  init(_ connection: NWConnection) { self.connection = connection }

  static func outgoing(to host: RouteHost, port: UInt16, using parameters: NWParameters) -> NWStream {
    NWStream(NWConnection(host: NWEndpoint.Host(host.description), port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters))
  }

  var remoteAddress: NumericAddress? {
    guard case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint else { return nil }
    return NumericAddress(endpointHost: host)
  }

  /// Starts it and waits until it's ready, but no longer than `timeout`. An accepted connection is ready at once.
  func open(timeout: Duration) async throws {
    connection.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready: self?.settle(nil)
      case .failed(let error), .waiting(let error): self?.settle(.failed(error.localizedDescription))
      case .cancelled: self?.settle(.closed)
      default: break
      }
    }
    connection.start(queue: queue)
    let watchdog = Task { [weak self] in
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      self?.settle(.timedOut)
    }
    defer { watchdog.cancel() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let now: Result<Void, any Error>? = state.withLock { state in
          switch state {
          case .pending(let waiting):
            state = .pending(waiting + [continuation])
            return nil
          case .ready: return .success(())
          case .failed(let error): return .failure(error)
          }
        }
        if let now { continuation.resume(with: now) }
      }
    } onCancel: {
      settle(.closed)
    }
  }

  private func settle(_ failure: RouteError?) {
    let waiting: [CheckedContinuation<Void, any Error>]? = state.withLock { state in
      guard case .pending(let waiting) = state else { return nil }
      state = failure.map(OpenState.failed) ?? .ready
      return waiting
    }
    guard let waiting else { return }
    for continuation in waiting {
      if let failure { continuation.resume(throwing: failure) } else { continuation.resume() }
    }
    if failure != nil { connection.cancel() }
  }

  func receive(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
          if let data, data.count == count {
            continuation.resume(returning: data)
          } else if let error {
            continuation.resume(throwing: Self.failure(of: error))
          } else {
            // It ended before that much came.
            continuation.resume(throwing: RouteError.closed)
          }
        }
      }
    } onCancel: {
      connection.cancel()
    }
  }

  /// Why a read failed. Apple's connections give the last bytes and the end together, and answer a read after that with
  /// "No message available": that's the end, as an ordinary socket reports it, and no failure.
  private static func failure(of error: NWError) -> RouteError {
    #if canImport(Darwin)
    if case .posix(.ENODATA) = error { return .closed }
    #endif
    return .failed(error.localizedDescription)
  }

  func receive(upTo maximum: Int) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        connection.receive(minimumIncompleteLength: 1, maximumLength: max(maximum, 1)) { data, _, _, error in
          if let data, !data.isEmpty {
            continuation.resume(returning: data)
          } else if let error {
            continuation.resume(throwing: Self.failure(of: error))
          } else {
            continuation.resume(throwing: RouteError.closed)
          }
        }
      }
    } onCancel: {
      connection.cancel()
    }
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    connection.send(content: data, completion: .contentProcessed { error in completion(error.map { RouteError.failed($0.localizedDescription) }) })
  }

  func close() {
    settle(.closed)
    connection.cancel()
  }
}

/// A stream whose first bytes were read already, such as what a proxy sent right after its answer.
final class PrefixedStream: ByteStream {
  private let inner: any ByteStream
  private let prefix: Mutex<Data>

  init(_ inner: any ByteStream, prefix: Data) {
    self.inner = inner
    self.prefix = Mutex(prefix)
  }

  var remoteAddress: NumericAddress? { inner.remoteAddress }

  private func take(_ count: Int) -> Data {
    prefix.withLock { prefix in
      let taken = Data(prefix.prefix(count))
      prefix = Data(prefix.dropFirst(taken.count))
      return taken
    }
  }

  func receive(exactly count: Int) async throws -> Data {
    let taken = take(count)
    guard taken.count < count else { return taken }
    let rest = try await inner.receive(exactly: count - taken.count)
    return taken + rest
  }

  func receive(upTo maximum: Int) async throws -> Data {
    let taken = take(maximum)
    if taken.isEmpty { return try await inner.receive(upTo: maximum) }
    return taken
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { inner.enqueue(data, completion: completion) }
  func close() { inner.close() }
}

extension NumericAddress {
  /// The address of a Network.framework host, if it's one in numbers.
  init?(endpointHost host: NWEndpoint.Host) {
    if case .ipv4(let four) = host {
      self.init(bytes: [UInt8](four.rawValue))
    } else if case .ipv6(let six) = host {
      self.init(bytes: [UInt8](six.rawValue))
    } else {
      return nil
    }
  }
}
