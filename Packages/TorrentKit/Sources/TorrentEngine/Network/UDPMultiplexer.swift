import Foundation
import Synchronization

/// One UDP socket on the listening port, for one kind of address, that the DHT, uTP and UDP trackers share.
///
/// A sorter (`DatagramSorter`) looks at the first bytes of each datagram and hands it to whoever waits for it: the DHT,
/// the uTP connection with its ID, or the tracker that waits for that transaction from that address. Everything else is
/// dropped. One port then serves TCP and UDP, which is what routers and other peers expect.
///
/// Through a proxy it's the proxy's relay for UDP instead, which carries both kinds of address and names, and nothing
/// listens on this device.
final class UDPMultiplexer: Sendable {
  /// More than any DHT message, uTP packet or tracker answer of 200 IPv6 peers. Larger ones are dropped unread.
  static let largestDatagram = 8 * 1024

  let family: AddressFamily
  /// The port on this device, or 0 through a proxy, where nothing listens here.
  let port: UInt16
  /// The way the policy let the socket be made.
  let route: NetworkDecision.Route
  let factory: NetworkFactory
  private let carrier: Carrier
  private let sorter: DatagramSorter

  private enum Carrier: Sendable {
    case socket(UDPSocket)
    case relay(any DatagramRelay)
  }

  /// - Parameter port: The listening port, or 0 for one of the system's choice, such as for a tracker's own socket.
  init(port: UInt16, family: AddressFamily, traffic: NetworkRequest.Traffic = .peer, factory: NetworkFactory) throws {
    let sorter = DatagramSorter(factory: factory)
    let (socket, route) = try factory.datagramSocket(
      port: port, family: family, traffic: traffic, largest: Self.largestDatagram, queue: DispatchQueue(label: "Swirl.udp", qos: .utility)
    ) { data, from in sorter.receive(data, from: from) }
    carrier = .socket(socket)
    self.sorter = sorter
    self.route = route
    self.factory = factory
    self.family = family
    self.port = socket.localPort
  }

  /// Through the proxy's relay for UDP. Throws when the proxy can't be reached or refuses UDP; then the router turns off what
  /// needs UDP, and says why.
  init(through maker: any PeerChannelMaker, factory: NetworkFactory) async throws {
    let route = NetworkDecision.Route.proxied(maker.identity)
    let sorter = DatagramSorter(factory: factory, route: route)
    let relay = try await maker.datagrams { data, from in
      // Larger ones are dropped unread, as on a socket of this device's own.
      guard data.count <= Self.largestDatagram else { return factory.recorder.received(.oversized) }
      sorter.receive(data, from: from)
    }
    carrier = .relay(relay)
    self.sorter = sorter
    self.route = route
    self.factory = factory
    family = .ipv4
    port = 0
  }

  /// Whether it goes through a proxy's relay, rather than a socket of this device's own.
  var isThroughProxy: Bool {
    if case .relay = carrier { return true }
    return false
  }

  /// False once a proxy's relay closed, such as when the proxy hung up. It has to be made again then.
  var isOpen: Bool {
    switch carrier {
    case .socket: true
    case .relay(let relay): relay.isOpen
    }
  }

  /// Sends a datagram for `traffic`, if the policy lets it go the way this socket was made.
  @discardableResult
  func send(_ data: Data, to address: PeerAddress, traffic: NetworkRequest.Traffic, isPrivate: Bool? = nil, dontFragment: Bool = false)
    -> DatagramOutcome
  {
    switch carrier {
    case .socket(let socket):
      guard address.family == family else { return .unreachable }
      return factory.send(data, to: address, traffic: traffic, isPrivate: isPrivate, through: socket, madeFor: route, dontFragment: dontFragment)
    // The proxy sends it on, and decides about fragments itself.
    case .relay(let relay):
      return factory.send(data, to: address, traffic: traffic, isPrivate: isPrivate, through: relay, madeFor: route)
    }
  }

  /// Whether a datagram that the policy wants to go `route` may go through this socket: a socket of this device's own also
  /// takes what may go straight there, a proxy's relay only what's meant for that proxy.
  func carries(_ route: NetworkDecision.Route) -> Bool {
    switch carrier {
    case .socket: route == .direct || route == self.route
    case .relay: route == self.route
    }
  }

  // MARK: DHT

  /// DHT messages go to `handler` from now on, or are dropped while it's nil.
  func receiveDHT(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { sorter.receiveDHT(handler) }

  /// The DHT got a question. If nothing was sent to that node lately, someone found this device by themselves. Through a
  /// proxy, they found the proxy, which says nothing about this device.
  func noteQuery(from address: PeerAddress) {
    if !isThroughProxy { factory.recorder.contact(.dht, from: address) }
  }

  // MARK: UDP trackers

  /// The answer with `transaction` from `tracker` goes to `deliver`, until `stopExpecting`. `end` is called if the socket
  /// closes first. False if that transaction is waited for already, or the socket is closed.
  func expectTrackerAnswer(
    transaction: UInt32, from tracker: PeerAddress, deliver: @escaping @Sendable (Data) -> Void, end: @escaping @Sendable () -> Void
  ) -> Bool {
    sorter.expect(transaction: transaction, from: tracker, answered: { data, _ in deliver(data) }, end: end)
  }

  /// The same, also saying who answered. A tracker asked by name, through a proxy that looks the name up, answers from an
  /// address that's only known then.
  func expectTrackerAnswer(
    transaction: UInt32, from tracker: PeerAddress, answered: @escaping @Sendable (Data, PeerAddress) -> Void, end: @escaping @Sendable () -> Void
  ) -> Bool {
    sorter.expect(transaction: transaction, from: tracker, answered: answered, end: end)
  }

  func stopExpecting(transaction: UInt32, from tracker: PeerAddress) { sorter.stopExpecting(transaction: transaction, from: tracker) }

  // MARK: uTP

  /// Packets of the uTP connection with this receive ID from `peer` go to `handler`. False if it's taken, or the socket is closed.
  func registerUTP(connectionID: UInt16, from peer: PeerAddress, _ handler: @escaping @Sendable (Data) -> Void) -> Bool {
    sorter.registerUTP(connectionID: connectionID, from: peer, handler)
  }

  func unregisterUTP(connectionID: UInt16, from peer: PeerAddress) { sorter.unregisterUTP(connectionID: connectionID, from: peer) }

  /// New uTP connections (`ST_SYN`) go to `handler`, or are dropped while it's nil.
  func acceptUTP(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { sorter.acceptUTP(handler) }

  // MARK: Closing

  /// Closes the socket. Trackers that wait for an answer hear it at once.
  func close() {
    sorter.close()
    switch carrier {
    case .socket(let socket): socket.close()
    case .relay(let relay): relay.close()
    }
  }

  /// Closes the socket and returns once the port is free again.
  func shut() async {
    sorter.close()
    switch carrier {
    case .socket(let socket): await socket.shut()
    case .relay(let relay): relay.close()
    }
  }
}

extension NetworkFactory {
  /// A UDP socket that the DHT, uTP and UDP trackers share, on `port` for one kind of address, made the way the policy says.
  func multiplexer(port: UInt16, family: AddressFamily, traffic: NetworkRequest.Traffic = .peer) throws -> UDPMultiplexer {
    try UDPMultiplexer(port: port, family: family, traffic: traffic, factory: self)
  }
}

/// Tells what a datagram on the shared socket is by its first bytes, and hands it to whoever waits for it.
///
/// The kinds can't be mistaken for each other: a tracker's answer starts with a zero byte, a uTP packet with its type and
/// version 1 (0x01, 0x11, 0x21, 0x31, 0x41), and a DHT message with `d`. Only what someone waits for gets through: a tracker
/// answer for a transaction that's waited for from that address, a uTP packet for a registered connection or a new one when
/// someone accepts them, and DHT messages while there's a DHT.
final class DatagramSorter: Sendable {
  enum Kind: Sendable, Equatable {
    /// A UDP tracker's answer (BEP 15): an action from 0 to 3, then the transaction it answers.
    case tracker(action: UInt32, transaction: UInt32)
    /// A uTP packet (BEP 29): a type from 0 to 4 with version 1, then the connection ID, in a header of 20 bytes.
    case utp(type: UInt8, connectionID: UInt16)
    /// A DHT message (BEP 5): a bencoded dictionary.
    case dht
    case unknown
  }

  /// uTP's packet type for a new connection.
  static let synchronize: UInt8 = 4
  /// Answers that may be waited for at once, and uTP connections.
  static let trackerLimit = 8192, utpLimit = 16384

  static func kind(of data: Data) -> Kind {
    guard let first = data.first else { return .unknown }
    if first == 0 {
      guard data.count >= 8 else { return .unknown }
      let action = data.uint32BE(at: 0)
      return action <= 3 ? .tracker(action: action, transaction: data.uint32BE(at: 4)) : .unknown
    }
    if first & 0x0F == 1, first >> 4 <= 4 {
      return data.count >= 20 ? .utp(type: first >> 4, connectionID: data.uint16BE(at: 2)) : .unknown
    }
    if first == UInt8(ascii: "d"), data.count >= 2, data.last == UInt8(ascii: "e") { return .dht }
    return .unknown
  }

  private struct TrackerKey: Hashable {
    var transaction: UInt32
    var from: PeerAddress
  }

  private struct UTPKey: Hashable {
    var connectionID: UInt16
    var from: PeerAddress
  }

  private struct Waiter: Sendable {
    let deliver: @Sendable (Data, PeerAddress) -> Void
    let end: @Sendable () -> Void
  }

  private struct Routes {
    var dht: (@Sendable (Data, PeerAddress) -> Void)?
    var trackers: [TrackerKey: Waiter] = [:]
    /// Trackers that were asked by name, through a proxy that looks the name up. The proxy says which address answered,
    /// which isn't known before, so only the transaction, which can't be guessed, tells their answers.
    var named: [UInt32: Waiter] = [:]
    var utp: [UTPKey: @Sendable (Data) -> Void] = [:]
    var utpAcceptor: (@Sendable (Data, PeerAddress) -> Void)?
    var isClosed = false
  }

  private let routes = Mutex(Routes())
  private let factory: NetworkFactory
  /// The way the socket that this sorts for was made. Through a proxy, only what the proxy relays may come in.
  private let route: NetworkDecision.Route

  init(factory: NetworkFactory, route: NetworkDecision.Route = .direct) {
    self.factory = factory
    self.route = route
  }

  private var isThroughProxy: Bool {
    if case .proxied = route { return true }
    return false
  }

  func receive(_ data: Data, from sender: PeerAddress) {
    let recorder = factory.recorder
    switch Self.kind(of: data) {
    case .unknown:
      recorder.received(.unknown)
    case .tracker(_, let transaction):
      let key = TrackerKey(transaction: transaction, from: sender)
      guard let waiter = routes.withLock({ $0.isClosed ? nil : $0.trackers[key] ?? $0.named[transaction] }) else { return recorder.received(.unknown) }
      guard factory.admits(.tracker, .udp, from: sender, through: route) else { return recorder.received(.refused) }
      recorder.received(.tracker)
      waiter.deliver(data, sender)
    case .utp(let type, let connectionID):
      let (connection, acceptor) = routes.withLock { routes -> ((@Sendable (Data) -> Void)?, (@Sendable (Data, PeerAddress) -> Void)?) in
        routes.isClosed ? (nil, nil) : (routes.utp[UTPKey(connectionID: connectionID, from: sender)], routes.utpAcceptor)
      }
      let isNew = connection == nil && type == Self.synchronize
      guard connection != nil || isNew else { return recorder.received(.unknown) }
      guard factory.admits(.peer, .udp, from: sender, through: route) else { return recorder.received(.refused) }
      // Someone who starts a connection reached this device, whether or not anyone takes it. Through a proxy, they reached the proxy.
      if isNew, !isThroughProxy { recorder.contact(.utp, from: sender) }
      if let connection {
        recorder.received(.utp)
        connection(data)
      } else if let acceptor {
        recorder.received(.utp)
        acceptor(data, sender)
      } else {
        recorder.received(.unknown)
      }
    case .dht:
      guard let handler = routes.withLock({ $0.isClosed ? nil : $0.dht }) else { return recorder.received(.unknown) }
      guard factory.admits(.dht, .udp, from: sender, through: route) else { return recorder.received(.refused) }
      recorder.received(.dht)
      handler(data, sender)
    }
  }

  func receiveDHT(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { routes.withLock { $0.dht = handler } }

  func expect(transaction: UInt32, from tracker: PeerAddress, deliver: @escaping @Sendable (Data) -> Void, end: @escaping @Sendable () -> Void) -> Bool {
    expect(transaction: transaction, from: tracker, answered: { data, _ in deliver(data) }, end: end)
  }

  /// A tracker whose host is a name is asked through a proxy that looks it up, and answers from wherever that is.
  func expect(
    transaction: UInt32, from tracker: PeerAddress, answered: @escaping @Sendable (Data, PeerAddress) -> Void, end: @escaping @Sendable () -> Void
  ) -> Bool {
    let isNamed = PeerAddress.numericHost(tracker.host) == nil
    return routes.withLock { routes in
      let key = TrackerKey(transaction: transaction, from: tracker)
      guard !routes.isClosed, routes.trackers.count + routes.named.count < Self.trackerLimit else { return false }
      if isNamed {
        guard routes.named[transaction] == nil else { return false }
        routes.named[transaction] = Waiter(deliver: answered, end: end)
      } else {
        guard routes.trackers[key] == nil else { return false }
        routes.trackers[key] = Waiter(deliver: answered, end: end)
      }
      return true
    }
  }

  func stopExpecting(transaction: UInt32, from tracker: PeerAddress) {
    let isNamed = PeerAddress.numericHost(tracker.host) == nil
    routes.withLock { routes in
      if isNamed {
        routes.named[transaction] = nil
      } else {
        routes.trackers[TrackerKey(transaction: transaction, from: tracker)] = nil
      }
    }
  }

  func registerUTP(connectionID: UInt16, from peer: PeerAddress, _ handler: @escaping @Sendable (Data) -> Void) -> Bool {
    routes.withLock { routes in
      let key = UTPKey(connectionID: connectionID, from: peer)
      guard !routes.isClosed, routes.utp[key] == nil, routes.utp.count < Self.utpLimit else { return false }
      routes.utp[key] = handler
      return true
    }
  }

  func unregisterUTP(connectionID: UInt16, from peer: PeerAddress) {
    routes.withLock { _ = $0.utp.removeValue(forKey: UTPKey(connectionID: connectionID, from: peer)) }
  }

  func acceptUTP(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { routes.withLock { $0.utpAcceptor = handler } }

  /// Nothing gets through anymore. Trackers that wait hear it at once.
  func close() {
    let ends = routes.withLock { routes -> [@Sendable () -> Void] in
      routes.isClosed = true
      defer {
        routes.trackers = [:]
        routes.named = [:]
        routes.utp = [:]
        routes.dht = nil
        routes.utpAcceptor = nil
      }
      return routes.trackers.values.map(\.end) + routes.named.values.map(\.end)
    }
    for end in ends { end() }
  }
}
