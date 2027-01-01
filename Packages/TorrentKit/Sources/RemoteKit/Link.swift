import Foundation
import Synchronization

/// What the TLS layer proved about a connection. Both sides need all of it before a single message is read.
public struct LinkFacts: Sendable, Hashable {
  /// The SHA-256 of the other side's public key (its SubjectPublicKeyInfo), which it proved by signing the handshake.
  public var peerKey: Data
  /// The same of this side's own key.
  public var ownKey: Data
  /// 32 bytes from the TLS exporter (RFC 8446, section 7.5), the same on both sides of this connection and on no other.
  public var binding: Data
  /// Where the other side is, for the server's limits. Never written to a log.
  public var address: RemoteAddress?

  public init(peerKey: Data, ownKey: Data, binding: Data, address: RemoteAddress?) {
    self.peerKey = peerKey
    self.ownKey = ownKey
    self.binding = binding
    self.address = address
  }
}

/// An encrypted connection that carries bytes in order: TLS on Apple's systems (`TLSLink`), and whatever Linux and Android build
/// to the same description (Docs/REMOTE.md). Everything above it is the same everywhere.
public protocol RemoteLink: AnyObject, Sendable {
  var facts: LinkFacts { get }
  /// Whether the other side proved `facts.peerKey` in a TLS handshake bound to `facts.binding`, which pairing needs. A link that
  /// only says a key, such as Swirl Server's web socket for a signed-in browser, never pairs.
  var provesKey: Bool { get }
  /// Queues bytes, in order. A link that can't take them closes itself.
  func send(_ bytes: Data)
  /// Bytes given to `send` that the other side hasn't taken yet.
  var pendingBytes: Int { get }
  /// The next bytes, between 1 and `maximum`. Throws once the connection is over.
  func receive(maximum: Int) async throws -> Data
  func close()
  /// Sends the last bytes, such as a `bye`, and then closes, at the latest after a second.
  func finish(with bytes: Data)
}

extension RemoteLink {
  /// Links from elsewhere have to say that TLS proved the key before a device can pair over them.
  public var provesKey: Bool { false }

  public func finish(with bytes: Data) {
    send(bytes)
    close()
  }
}

/// Opens links to servers.
public protocol RemoteConnector: Sendable {
  /// - Parameter pin: The server's key from pairing, or nil to take whatever key it has, which only pairing by a code may do
  ///   because CPace checks the key afterwards.
  func open(_ endpoint: RemoteEndpoint, pin: Data?) async throws -> any RemoteLink
}

/// A link inside one process, for tests and for a server and app that run together.
final class MemoryLink: RemoteLink {
  let facts: LinkFacts
  private let incoming: Lane
  private let outgoing: Lane

  private init(facts: LinkFacts, incoming: Lane, outgoing: Lane) {
    self.facts = facts
    self.incoming = incoming
    self.outgoing = outgoing
  }

  /// Two ends that are connected to each other.
  static func pair(client: LinkFacts, server: LinkFacts) -> (client: MemoryLink, server: MemoryLink) {
    let up = Lane(), down = Lane()
    return (MemoryLink(facts: client, incoming: down, outgoing: up), MemoryLink(facts: server, incoming: up, outgoing: down))
  }

  func send(_ bytes: Data) { outgoing.write(bytes) }
  var provesKey: Bool { true }
  var pendingBytes: Int { outgoing.buffered }
  func receive(maximum: Int) async throws -> Data { try await incoming.read(maximum: maximum) }

  func close() {
    incoming.close()
    outgoing.close()
  }

  var isClosed: Bool { incoming.isClosed }

  /// Bytes in one direction.
  final class Lane: Sendable {
    private struct State {
      var buffer = Data()
      var waiting: (CheckedContinuation<Data, any Error>, Int)?
      var isClosed = false
    }

    private let state = Mutex(State())

    var buffered: Int { state.withLock { $0.buffer.count } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func write(_ bytes: Data) {
      let delivery: (CheckedContinuation<Data, any Error>, Data)? = state.withLock { state in
        guard !state.isClosed, !bytes.isEmpty else { return nil }
        state.buffer.append(bytes)
        guard let pending = state.waiting else { return nil }
        state.waiting = nil
        return (pending.0, Self.take(&state.buffer, pending.1))
      }
      if let delivery { delivery.0.resume(returning: delivery.1) }
    }

    func read(maximum: Int) async throws -> Data {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        let result: Result<Data, any Error>? = state.withLock { state in
          if !state.buffer.isEmpty { return .success(Self.take(&state.buffer, maximum)) }
          if state.isClosed || state.waiting != nil { return .failure(RemoteError.closed) }
          state.waiting = (continuation, maximum)
          return nil
        }
        if let result { continuation.resume(with: result) }
      }
    }

    func close() {
      let waiting = state.withLock { state in
        state.isClosed = true
        defer { state.waiting = nil }
        return state.waiting?.0
      }
      waiting?.resume(throwing: RemoteError.closed)
    }

    private static func take(_ buffer: inout Data, _ maximum: Int) -> Data {
      let count = min(max(maximum, 1), buffer.count)
      let chunk = Data(buffer.prefix(count))
      buffer = Data(buffer.dropFirst(count))
      return chunk
    }
  }
}

/// Reads and writes whole messages during the first steps, before a connection belongs to someone.
struct Exchange {
  let link: any RemoteLink
  var frames: FrameReader

  init(_ link: any RemoteLink, limit: Int) {
    self.link = link
    frames = FrameReader(limit: limit)
  }

  func send(_ message: JSONValue) { link.send(Frame.encode(message)) }

  /// The next message, or the link closes when it doesn't come in time.
  mutating func receive(within time: Duration) async throws -> Wire.Message {
    let watchdog = Watchdog(link, after: time)
    defer { watchdog.cancel() }
    do {
      while true {
        if let payload = try frames.next() { return try Wire.parse(payload) }
        try frames.append(try await link.receive(maximum: 64 << 10))
      }
    } catch {
      if watchdog.hasFired { throw RemoteError.timedOut }
      if error is FrameError || error is JSONValue.ParseError { throw RemoteError.invalidMessage }
      throw error
    }
  }
}

/// Closes a link that waits too long.
final class Watchdog: Sendable {
  private let fired = Mutex(false)
  private let timer = Mutex<Task<Void, Never>?>(nil)

  init(_ link: any RemoteLink, after time: Duration) {
    let started = Task { [weak self] in
      guard (try? await Task.sleep(for: time)) != nil else { return }
      self?.fired.withLock { $0 = true }
      link.close()
    }
    timer.withLock { $0 = started }
  }

  var hasFired: Bool { fired.withLock { $0 } }
  func cancel() { timer.withLock { $0 }?.cancel() }
}

/// A value behind a lock, which closures on other threads can share.
final class Shared<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>

  init(_ value: Value) { mutex = Mutex(value) }

  func withLock<Output: Sendable>(_ body: (inout Value) -> Output) -> Output { mutex.withLock { body(&$0) } }
}
