import Foundation

/// Where a `UTPManager`'s datagrams go and come from: the shared UDP socket of the listening port (`UDPMultiplexer`), whose
/// sorter hands each connection its packets by connection ID and sender, or a simulated line in tests.
protocol UTPLink: AnyObject, Sendable {
  /// The kind of address of its socket. A proxy's relay carries both.
  var family: AddressFamily { get }
  /// The way the policy let it be made.
  var route: NetworkDecision.Route { get }
  /// Whether datagrams that the policy wants to go `route` may go through it.
  func carries(_ route: NetworkDecision.Route) -> Bool
  /// Sends a uTP packet to a peer, if the policy lets it go the way the link was made.
  func sendUTP(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome
  /// Sends a packet-size probe the same way, with the don't-fragment bit where the link can set it, so that a probe too
  /// large for the way is lost rather than cut into fragments that arrive anyway.
  func sendProbe(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome
  /// Packets with this connection ID from `peer` go to `handler`. False if that's taken, or the link is closed.
  func registerUTP(connectionID: UInt16, from peer: PeerAddress, _ handler: @escaping @Sendable (Data) -> Void) -> Bool
  func unregisterUTP(connectionID: UInt16, from peer: PeerAddress)
  /// New connections (`syn` with an ID nobody registered) go to `handler`, or are dropped while it's nil.
  func acceptUTP(_ handler: (@Sendable (Data, PeerAddress) -> Void)?)
}

extension UTPLink {
  /// A link that can't set the bit, such as a simulated line or a proxy's relay, sends the probe as it is.
  func sendProbe(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome {
    sendUTP(data, to: address, isPrivate: isPrivate)
  }
}

extension UDPMultiplexer: UTPLink {
  func sendUTP(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome {
    send(data, to: address, traffic: .peer, isPrivate: isPrivate)
  }

  func sendProbe(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome {
    send(data, to: address, traffic: .peer, isPrivate: isPrivate, dontFragment: true)
  }
}

extension NetworkFactory {
  /// A uTP connection to a peer, not open yet, if the policy lets peers' datagrams go the way `manager`'s link for that kind
  /// of address was made. Waits for the policy at most `limit`. Like every connection the factory makes, it's closed when
  /// the way it went isn't allowed anymore.
  func utpChannel(to address: PeerAddress, isPrivate: Bool?, through manager: UTPManager, waitingAtMost limit: Duration = .seconds(10))
    async throws -> UTPChannel
  {
    let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .udp, target: .address(address), isPrivate: isPrivate)
    let decision = try await decision(for: request, waitingAtMost: limit)
    guard manager.carries(decision.route, to: address) else { throw NetworkRefusal.unsupported }
    let channel = try manager.channel(to: address, isPrivate: isPrivate)
    adopt(channel, request: request, route: decision.route)
    return channel
  }

  /// Remembers an incoming uTP connection, so that it's closed when the way it came may not be used anymore.
  /// - Returns: False when it came a way that isn't Swirl's anymore, and was closed.
  @discardableResult
  func adopt(incoming channel: UTPChannel, through manager: UTPManager) -> Bool {
    guard let route = manager.route(to: channel.peer) else {
      channel.close()
      return false
    }
    let request = NetworkRequest(traffic: .peer, direction: .incoming, transport: .udp, target: .address(channel.peer), isPrivate: nil)
    adopt(channel, request: request, route: route)
    return true
  }
}
