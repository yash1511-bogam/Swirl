import Foundation
import Synchronization

/// Which kinds of connection Swirl makes to peers: TCP, uTP (BEP 29), or both side by side.
public struct PeerTransportSettings: Sendable, Codable, Hashable {
  public enum Mode: String, Sendable, Codable, Hashable {
    /// Both, tried side by side: uTP first unless TCP worked better with that peer, and the faster one stays.
    case tcpAndUTP
    /// uTP whenever the peer answers it. TCP only after uTP had a long time to answer.
    case preferUTP
    /// Never uTP: no connection is made with it, and nobody's is answered.
    case onlyTCP
    /// Connections from here only by uTP. The apps don't offer it: tests and the compatibility tests use it, so that
    /// they know which kind they measure.
    case onlyUTP

    /// What the apps offer, in this order.
    public static let offered: [Mode] = [.tcpAndUTP, .preferUTP, .onlyTCP]

    /// Whether connections may be made with uTP, and others' are answered.
    public var usesUTP: Bool { self != .onlyTCP }
    /// Whether connections from here may go by TCP.
    public var usesTCP: Bool { self != .onlyUTP }
  }

  public var mode: Mode = .tcpAndUTP

  public init(mode: Mode = .tcpAndUTP) { self.mode = mode }
}

extension PeerSnapshot {
  /// "TCP" or "uTP", for the lists of peers. A connection through a proxy is TCP too. Protocol names stay as they are in every language.
  public var transportName: String { transport == .utp ? "uTP" : "TCP" }
}

/// What uTP does now, for the Advanced pages.
public struct UTPStatus: Sendable, Hashable {
  /// Whether new connections may use uTP now.
  public var isOn = false
  /// Why it can't, in words people can read, while the settings want it.
  public var problem: String?
  /// It waits, such as for the proxy or the VPN, and goes on by itself once that's there. Otherwise it's off.
  public var isWaiting = false
  /// uTP connections now, both ways, those that are still opening included.
  public var connections = 0
  /// TCP's uploads are held back now, because the line is full and uTP gives way (MixedMode.swift).
  public var holdsBackTCP = false

  public init() {}
}

/// What was learned about one peer's address: which kind of connection worked with it, whether it answers uTP, and what
/// peer exchange said about it. It's kept for a while, so that the next connection starts the right way.
struct TransportKnowledge: Sendable, Hashable {
  /// The kind that won the last race, or carried the last connection.
  var worked: PeerChannelKind?
  /// uTP attempts in a row that got no answer at all.
  var utpUnanswered = 0
  /// Peer exchange said it speaks uTP (BEP 11's flag 0x04), or it connected by uTP itself.
  var saysUTP = false
  var until: ContinuousClock.Instant
}

/// What the session learned about peers' addresses, for every transfer: the same peer is often in several swarms.
///
/// Anyone can claim anything in peer exchange, so it only ever decides which kind is tried first, never whether a peer is
/// tried. It's limited in size, and what's old goes.
final class TransportBook: Sendable {
  static let lifetime: Duration = .seconds(30 * 60)
  static let capacity = 8192
  /// uTP attempts in a row, to any peer, that got no answer while none got one: UDP doesn't get through on this network,
  /// so unknown peers are tried by TCP first until something answers by uTP or the network changes.
  static let blockedAfter = 16

  private struct State {
    var entries: [PeerAddress: TransportKnowledge] = [:]
    var unansweredInARow = 0
  }

  private let state = Mutex(State())
  private let clock: @Sendable () -> ContinuousClock.Instant

  init(clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) { self.clock = clock }

  func knowledge(of address: PeerAddress) -> TransportKnowledge? {
    let now = clock()
    return state.withLock { s in
      guard let entry = s.entries[address] else { return nil }
      guard entry.until > now else {
        s.entries[address] = nil
        return nil
      }
      return entry
    }
  }

  /// Whether uTP seems not to get through on this network at all.
  var seemsBlocked: Bool { state.withLock { $0.unansweredInARow >= Self.blockedAfter } }

  /// A connection of this kind worked: it won the race, or the peer connected that way.
  func worked(_ kind: PeerChannelKind, for address: PeerAddress) {
    update(address) { entry, s in
      entry.worked = kind == .utp ? .utp : .tcp
      if kind == .utp {
        entry.utpUnanswered = 0
        entry.saysUTP = true
        s.unansweredInARow = 0
      }
    }
  }

  /// uTP got no answer from this address.
  func unanswered(_ address: PeerAddress) {
    update(address) { entry, s in
      entry.utpUnanswered += 1
      s.unansweredInARow += 1
    }
  }

  /// Peer exchange says that this address speaks uTP.
  func saysUTP(_ address: PeerAddress) {
    update(address) { entry, _ in entry.saysUTP = true }
  }

  /// On another network, what didn't get through may get through, and the other way round.
  func networkChanged() {
    state.withLock { s in
      s.unansweredInARow = 0
      for address in s.entries.keys {
        s.entries[address]?.utpUnanswered = 0
        s.entries[address]?.worked = nil
      }
    }
  }

  private func update(_ address: PeerAddress, _ change: (inout TransportKnowledge, inout State) -> Void) {
    let now = clock()
    state.withLock { s in
      var entry = s.entries[address].flatMap { $0.until > now ? $0 : nil } ?? TransportKnowledge(until: now)
      entry.until = now + Self.lifetime
      change(&entry, &s)
      s.entries[address] = entry
      guard s.entries.count > Self.capacity else { return }
      // What's run out goes first, then the quarter that would run out soonest.
      s.entries = s.entries.filter { $0.value.until > now }
      guard s.entries.count > Self.capacity else { return }
      let oldest = s.entries.sorted { $0.value.until < $1.value.until }.prefix(Self.capacity / 4).map(\.key)
      for key in oldest { s.entries[key] = nil }
    }
  }
}

/// TCP and uTP side by side, for one session: the uTP manager over the shared UDP sockets, what was learned about
/// peers' addresses, the race between both kinds for each new connection, and TCP's limit while uTP gives way.
///
/// The session's network owns it (`SessionNetwork.transports`). The manager comes when the session starts, with the
/// session's memory budget; until then, and after it stopped, every connection is TCP.
final class PeerTransports: Sendable {
  let book: TransportBook
  /// What TCP and proxied connections may upload at most, across the session, while uTP gives way on a full line. Nil
  /// (unlimited) otherwise: see MixedMode.swift.
  let tcpUpload = RateLimiter()

  private struct State {
    var manager: UTPManager?
    var rule = MixedModeRule()
    /// When the rule last took a step: it counts seconds, however often the session looks.
    var lastStep: ContinuousClock.Instant?
  }

  private let state = Mutex(State())

  init(book: TransportBook = TransportBook()) { self.book = book }

  var manager: UTPManager? { state.withLock { $0.manager } }

  /// Uses `manager` for every uTP connection from now on, over the sockets there are already.
  func install(_ manager: UTPManager, sockets: [(AddressFamily, UDPMultiplexer)]) {
    let previous = state.withLock { s -> UTPManager? in
      defer { s.manager = manager }
      return s.manager
    }
    previous?.close()
    for (family, socket) in sockets { manager.use(socket, for: family) }
  }

  /// The shared UDP socket of a kind of address changed: uTP goes over the new one, and its connections over the old one end.
  func use(_ socket: UDPMultiplexer?, for family: AddressFamily) { manager?.use(socket, for: family) }

  /// The device moved to another network: delays and packet sizes are measured again, and what didn't get through is tried again.
  func networkChanged() {
    manager?.networkChanged()
    book.networkChanged()
  }

  /// Ends every uTP connection and turns new ones away, when the session shuts down.
  func close() {
    let manager = state.withLock { s -> UTPManager? in
      defer { s.manager = nil }
      return s.manager
    }
    manager?.close()
    tcpUpload.setRate(nil)
  }

  // MARK: Connecting

  /// Whether a uTP connection to `address` could be made now: there's a manager, and a socket that may carry it the way
  /// the policy wants peers' datagrams to go.
  func utpAvailable(to address: PeerAddress, isPrivate: Bool?, factory: NetworkFactory) -> Bool {
    guard let manager else { return false }
    let request = NetworkRequest(traffic: .peer, direction: .outgoing, transport: .udp, target: .address(address), isPrivate: isPrivate)
    let decision = factory.decide(request)
    switch decision {
    case .direct, .bound, .proxied: return manager.carries(decision.route, to: address)
    // The attempt waits for the route, as TCP's does.
    case .wait: return manager.route(to: address) != nil
    case .refused: return false
    }
  }

  /// How a connection to `address` is tried now.
  func plan(for address: PeerAddress, mode: PeerTransportSettings.Mode, isPrivate: Bool?, factory: NetworkFactory) -> ConnectionPlan {
    ConnectionPlan.make(
      mode, knowledge: book.knowledge(of: address), utpAvailable: mode.usesUTP && utpAvailable(to: address, isPrivate: isPrivate, factory: factory),
      utpSeemsBlocked: book.seemsBlocked)
  }

  /// Makes and opens one connection of this kind. A connection that doesn't open is closed again.
  func open(_ kind: PeerChannelKind, to address: PeerAddress, isPrivate: Bool?, factory: NetworkFactory, timeout: Duration = .seconds(9))
    async throws -> any PeerChannel
  {
    let channel: any PeerChannel
    switch kind {
    case .utp:
      guard let manager else { throw NetworkRefusal.unsupported }
      channel = try await factory.utpChannel(to: address, isPrivate: isPrivate, through: manager)
    case .tcp, .proxied:
      channel = try await factory.peerChannel(to: address, isPrivate: isPrivate)
    }
    do {
      try await channel.open(timeout: timeout)
    } catch {
      channel.close()
      throw error
    }
    return channel
  }

  /// Races the kinds of `plan` and returns the first connection that opens, each waiting `timeout` for its answer. What's
  /// learned goes into the book.
  func race(_ plan: ConnectionPlan, to address: PeerAddress, isPrivate: Bool?, factory: NetworkFactory, timeout: Duration = .seconds(9))
    async throws -> ConnectionRacer.Winner
  {
    let book = self.book
    return try await ConnectionRacer.run(
      plan,
      open: { [self] kind in try await self.open(kind, to: address, isPrivate: isPrivate, factory: factory, timeout: timeout) },
      observe: { kind, outcome in
        switch outcome {
        case .won: book.worked(kind, for: address)
        // Only silence counts: a refusal by the policy says nothing about the peer.
        case .failed(let error):
          if kind == .utp, case ChannelError.timedOut? = error as? ChannelError { book.unanswered(address) }
        case .stopped: break
        }
      })
  }

  // MARK: TCP beside uTP

  /// Applies the rule for this second's load. True while TCP's uploads are held back.
  @discardableResult
  func share(_ load: MixedModeRule.Load, now: ContinuousClock.Instant = .now) -> Bool {
    let (limit, isNew) = state.withLock { s -> (Double?, Bool) in
      if let last = s.lastStep, now - last < .milliseconds(900) { return (s.rule.limit, false) }
      s.lastStep = now
      return (s.rule.next(load), true)
    }
    if isNew { tcpUpload.setRate(limit.map { Int(min($0, Double(Int.max / 2))) }) }
    return limit != nil
  }
}
