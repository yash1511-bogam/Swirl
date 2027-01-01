import Foundation
import Network
import Synchronization

/// Takes peers' TCP connections on one port, for IPv4 and IPv6. `NetworkFactory.listen` opens them.
final class PeerListener: Sendable {
  enum State: Sendable, Equatable {
    case opening, ready, failed, closed
  }

  /// The way the policy let it listen.
  let route: NetworkDecision.Route
  private let requestedPort: UInt16
  private let listener: NWListener
  private let state = Mutex(State.opening)

  private init(port: UInt16, route: NetworkDecision.Route, listener: NWListener) {
    requestedPort = port
    self.route = route
    self.listener = listener
  }

  /// The port it listens on, also when the system chose it.
  var port: UInt16 { listener.port?.rawValue ?? requestedPort }
  var isReady: Bool { state.withLock { $0 == .ready } }
  /// It stopped by itself, such as when the system took the port away, and has to be opened again.
  var hasFailed: Bool { state.withLock { $0 == .failed } }

  /// Binds the port, or one the system chooses for 0, and waits until it's ready. Nil if it's taken, or the system
  /// doesn't let it be used.
  static func open(
    port: UInt16, interface: NWInterface?, route: NetworkDecision.Route, factory: NetworkFactory,
    accept: @escaping @Sendable (any PeerChannel) -> Void, failed: @escaping @Sendable () -> Void
  ) async -> PeerListener? {
    guard let endpointPort = NWEndpoint.Port(rawValue: port),
      let listener = try? NWListener(using: TCPChannel.parameters(timeout: 10, interface: interface), on: endpointPort)
    else { return nil }
    let made = PeerListener(port: port, route: route, listener: listener)
    listener.newConnectionHandler = { [weak factory] connection in
      guard let factory, let address = PeerAddress(endpoint: connection.endpoint),
        let route = factory.admission(.peer, .tcp, from: address)
      else { return connection.cancel() }
      // Nobody connects to a port without being let through, so this is what says that others can reach this device.
      factory.recorder.contact(.tcp, from: address)
      let channel = TCPChannel(accepted: connection)
      factory.adopt(
        channel, request: NetworkRequest(traffic: .peer, direction: .incoming, transport: .tcp, target: .address(address), isPrivate: nil),
        route: route)
      accept(channel)
    }
    let (states, continuation) = AsyncStream<Bool>.makeStream()
    listener.stateUpdateHandler = { [weak made] state in
      switch state {
      case .ready: continuation.yield(true)
      case .failed:
        continuation.yield(false)
        if made?.end(.failed) == .ready { failed() }
      // A port that's taken can leave it waiting, for a network that never helps.
      case .waiting: continuation.yield(false)
      case .cancelled: continuation.yield(false)
      default: break
      }
    }
    listener.start(queue: DispatchQueue(label: "Swirl.listener"))
    let watchdog = Task {
      guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
      continuation.yield(false)
    }
    var isReady = false
    for await ready in states {
      isReady = ready
      break
    }
    watchdog.cancel()
    continuation.finish()
    guard isReady, made.begin() else {
      made.close()
      return nil
    }
    return made
  }

  /// Opening is over. False if it was closed in the meantime.
  private func begin() -> Bool {
    state.withLock { state in
      guard state == .opening else { return false }
      state = .ready
      return true
    }
  }

  /// Ends it, and says what it was before.
  private func end(_ new: State) -> State {
    state.withLock { state in
      let old = state
      if old != .closed { state = new }
      return old
    }
  }

  /// Stops taking connections. Those it took stay open.
  func close() {
    _ = end(.closed)
    listener.cancel()
  }
}
