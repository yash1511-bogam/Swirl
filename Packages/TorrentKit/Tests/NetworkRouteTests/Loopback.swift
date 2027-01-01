import Foundation
import Network
import Synchronization
@testable import NetworkRoute

/// A TCP server on 127.0.0.1 that hands each connection to `serve`. Nothing in these tests leaves this Mac.
final class LoopbackServer: Sendable {
  let port: UInt16
  private let listener: NWListener

  private init(listener: NWListener, port: UInt16) {
    self.listener = listener
    self.port = port
  }

  static func start(_ serve: @escaping @Sendable (NWStream) async -> Void) async throws -> LoopbackServer {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
      Task.detached {
        let stream = NWStream(connection)
        defer { stream.close() }
        guard (try? await stream.open(timeout: .seconds(5))) != nil else { return }
        await serve(stream)
      }
    }
    let (ready, continuation) = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
      switch state {
      case .ready: continuation.yield(listener?.port?.rawValue)
      case .failed, .cancelled: continuation.yield(nil)
      default: break
      }
    }
    listener.start(queue: .global())
    var found: UInt16?
    for await port in ready {
      found = port
      break
    }
    guard let found else { throw RouteError.relayUnavailable }
    return LoopbackServer(listener: listener, port: found)
  }

  /// Sends back whatever comes.
  static func echo() async throws -> LoopbackServer {
    try await start { stream in await LocalRelay.copy(from: stream, to: stream) }
  }

  func stop() { listener.cancel() }

  /// Stops it, and returns once its port refuses connections: the system closes a listener's socket a moment after it's
  /// cancelled, and until then connections still come in.
  func stopAndWait() async {
    listener.cancel()
    while let stream = try? await dialLoopback(port) {
      stream.close()
      await Task.yield()
    }
  }
}

/// A connection to a port on 127.0.0.1, without any route.
func dialLoopback(_ port: UInt16) async throws -> NWStream {
  try await NetworkRouter.dial(.address(NumericAddress("127.0.0.1")!), port, binding: nil, timeout: .seconds(5))
}

/// Something that several tasks write down, and the test reads.
final class Notes<Value: Sendable>: Sendable {
  private let values = Mutex<[Value]>([])
  func add(_ value: Value) { values.withLock { $0.append(value) } }
  var all: [Value] { values.withLock { $0 } }
}

/// Text from a stream until it ends or `limit` bytes came.
func readAll(_ stream: any ByteStream, limit: Int = 1 << 20) async -> Data {
  var data = Data()
  while data.count < limit, let more = try? await stream.receive(upTo: 65_536) { data += more }
  return data
}
