import Foundation
import Synchronization

/// A TCP connection that went the way the route said. It closes by itself as soon as that's no longer the way, such as when
/// the VPN goes away, and whatever waits on it then fails.
public final class RoutedStream: Sendable {
  public let route: Route
  private let stream: any ByteStream
  private let watching: Mutex<[RouteWatch]>

  init(_ stream: any ByteStream, route: Route, router: NetworkRouter) {
    self.stream = stream
    self.route = route
    watching = Mutex([])
    keep([router.watch(route) { stream.close() }])
  }

  /// More watches that close it, for a way that depends on more than its own route.
  func keep(_ watches: [RouteWatch]) {
    watching.withLock { $0 += watches }
  }

  deinit { close() }

  /// The other end in numbers, if it's known: the proxy's when it goes through one.
  public var remoteAddress: NumericAddress? { stream.remoteAddress }

  public func receive(exactly count: Int) async throws -> Data { try await stream.receive(exactly: count) }

  /// Between 1 and `maximum` bytes. At the end it throws `RouteError.closed`.
  public func receive(upTo maximum: Int) async throws -> Data { try await stream.receive(upTo: maximum) }

  /// Takes bytes for sending and returns at once. They leave in the order of the calls, from whichever threads, and
  /// `completion` is called once.
  public func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { stream.enqueue(data, completion: completion) }

  public func send(_ data: Data) async throws { try await stream.send(data) }

  public func close() {
    let watches = watching.withLock { watches in
      defer { watches = [] }
      return watches
    }
    for watch in watches { watch.cancel() }
    stream.close()
  }
}

extension RoutedStream: ByteStream {}
