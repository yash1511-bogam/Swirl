import Foundation

/// A uTP connection to a peer (BEP 29): the second kind of `PeerChannel`, next to TCP. Bytes arrive in order both ways,
/// writers wait while the connection keeps as much as it may, and encryption (`PeerTransport`, MSE) works over it as
/// over TCP.
///
/// Its state lives in its `UTPManager`, which runs every connection on one timer. Cancelling a task that waits for it
/// closes it, as with TCP, and so does letting go of it.
final class UTPChannel: PeerChannel {
  let manager: UTPManager
  let serial: UInt64
  let peer: PeerAddress
  let isOutgoing: Bool

  init(manager: UTPManager, serial: UInt64, peer: PeerAddress, isOutgoing: Bool) {
    self.manager = manager
    self.serial = serial
    self.peer = peer
    self.isOutgoing = isOutgoing
  }

  deinit { manager.close(serial) }

  var kind: PeerChannelKind { .utp }
  var remoteAddress: PeerAddress? { peer }
  /// The shared socket is bound to every address of the device, so which one the peer sees isn't known here.
  var localAddress: PeerAddress? { nil }

  /// Sends the `syn` and waits for its answer. An incoming connection is open already.
  func open(timeout: Duration) async throws { try await manager.open(serial, timeout: timeout) }

  func receive(exactly count: Int) async throws -> Data {
    guard count > 0 else { return Data() }
    return try await manager.read(serial, .exactly(count))
  }

  func receive(upTo maximum: Int) async throws -> Data { try await manager.read(serial, .upTo(max(maximum, 1))) }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    manager.write(serial, data, completion: completion)
  }

  /// What's written still goes, then the connection says goodbye.
  func close() { manager.close(serial) }

  /// Round trip, windows, packet size and losses, or nil once it's closed.
  var statistics: UTPStatistics? { manager.statistics(of: serial) }

  /// Where it is, or nil once it's gone.
  var phase: UTPConnection.Phase? { manager.phase(of: serial) }

  /// Sends the `syn` without waiting for the answer, for callers that poll `phase` instead.
  func connect(timeout: Duration) { manager.start(serial, timeout: timeout) }

  /// What arrived, up to `maximum` bytes, without waiting.
  func available(upTo maximum: Int) -> Data { manager.available(serial, upTo: maximum) }

  /// Whether everything the peer sent was read and its stream ended, or the connection is gone.
  var hasReachedEnd: Bool { manager.hasReachedEnd(serial) }
}
