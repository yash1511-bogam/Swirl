import Foundation
import NetworkRoute
import Synchronization

/// What an SSH connection's packets travel on: a connection on the network, the way the route says, or a channel through the
/// server in between (`direct-tcpip`, RFC 4254 7.2), like OpenSSH's ProxyJump.
protocol SSHLink: AnyObject, Sendable {
  /// Between 1 and `maximum` bytes, or an error at the end.
  func receive(upTo maximum: Int) async throws -> Data
  /// Takes bytes for sending and returns at once. They leave in the order of the calls, and `completion` is called once.
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void)
  func send(_ data: Data) async throws
  func close()
}

extension RoutedStream: SSHLink {}

/// A channel through the server in between, which carries another SSH connection end to end. That server only sees its bytes
/// encrypted, and the server behind it proves its own key. Its window and flow control are the connection's: `SecureShell`'s
/// `write` waits for room and `read` for data, on threads of their own here.
final class ForwardedLink: SSHLink, @unchecked Sendable {
  private let shell: SecureShell
  /// Writes one after the other, so they leave in order.
  private let writing = DispatchQueue(label: "Swirl.SSH.forward")

  private struct State {
    var chunks: [Data] = []
    var waiter: CheckedContinuation<Data, any Error>?
    var end: CloudError?
  }
  private let state = Mutex(State())

  init(_ shell: SecureShell) {
    self.shell = shell
    Thread.detachNewThread { [self] in
      while let data = shell.read(upTo: 262_144) { deliver(data) }
      finish(shell.problem())
    }
  }

  private func deliver(_ data: Data) {
    let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
      guard let waiter = state.waiter else {
        state.chunks.append(data)
        return nil
      }
      state.waiter = nil
      return waiter
    }
    waiter?.resume(returning: data)
  }

  private func finish(_ error: CloudError) {
    let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
      state.end = state.end ?? error
      defer { state.waiter = nil }
      return state.waiter
    }
    waiter?.resume(throwing: error)
  }

  /// Only one read waits at a time: the connection inside reads one packet after the other.
  func receive(upTo maximum: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
      let result = state.withLock { state -> Result<Data, any Error>? in
        if !state.chunks.isEmpty {
          let first = state.chunks[0]
          if first.count <= maximum {
            state.chunks.removeFirst()
            return .success(first)
          }
          state.chunks[0] = Data(first.dropFirst(maximum))
          return .success(Data(first.prefix(maximum)))
        }
        if let end = state.end { return .failure(end) }
        state.waiter = continuation
        return nil
      }
      if let result { continuation.resume(with: result) }
    }
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    writing.async { [shell] in
      do {
        try shell.write(data)
        completion(nil)
      } catch {
        completion(error)
      }
    }
  }

  func send(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      enqueue(data) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
  }

  /// Closing the connection inside also ends the one to the server in between, which was only for it.
  func close() { shell.stop() }
}
