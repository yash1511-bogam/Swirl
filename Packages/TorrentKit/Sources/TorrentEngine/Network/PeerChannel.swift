import Foundation

/// Which way a connection to a peer goes.
public enum PeerChannelKind: String, Sendable, Codable, Hashable, CaseIterable {
  case tcp
  /// uTP (BEP 29), over the UDP socket that the DHT uses too.
  case utp
  /// Through a proxy.
  case proxied
}

/// A connection to a peer: bytes in both directions, in order, whatever carries them.
///
/// TCP is the first kind. Everything above it, encryption included, only knows this, so that another kind of
/// connection needs no changes there. `NetworkFactory` makes them, and closes them when the way they went isn't allowed
/// anymore, which is why they're objects.
protocol PeerChannel: AnyObject, Sendable {
  var kind: PeerChannelKind { get }
  /// The peer's end of the connection.
  var remoteAddress: PeerAddress? { get }
  /// This device's end of the connection, once it's open.
  var localAddress: PeerAddress? { get }

  /// Starts the connection and waits until it's ready, but no longer than `timeout`.
  func open(timeout: Duration) async throws
  /// Receives exactly `count` bytes.
  func receive(exactly count: Int) async throws -> Data
  /// Receives whatever is available, between 1 and `maximum` bytes.
  func receive(upTo maximum: Int) async throws -> Data
  /// Takes bytes for sending and returns at once, without waiting for anything. They leave in the order of the calls,
  /// whichever threads those come from. Enciphered bytes are only right in the order they were enciphered in, so
  /// `PeerTransport` calls this while it holds the cipher's lock: an implementation must not wait or call back into
  /// its caller here. `completion` is called once, when the bytes were handed on or can't be sent anymore. That may be
  /// before this returns.
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void)
  /// Sends bytes and waits until they were handed on.
  func send(_ data: Data) async throws
  /// Ends the connection. Whatever waits for it fails, and calling it again does nothing.
  func close()
  /// Closes the connection unless the returned task is cancelled in time. Without this, someone who
  /// accepts a connection but never says anything would hold on to it forever.
  func closeAfter(_ timeout: Duration) -> Task<Void, Never>
}

extension PeerChannel {
  func send(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      enqueue(data) { error in
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
      }
    }
  }

  func closeAfter(_ timeout: Duration) -> Task<Void, Never> {
    Task { [weak self] in
      guard (try? await Task.sleep(for: timeout)) != nil else { return }
      self?.close()
    }
  }
}
