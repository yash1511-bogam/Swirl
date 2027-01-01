import Foundation
import Synchronization

/// Every uTP connection (BEP 29) of a session, over the shared UDP sockets of the listening port.
///
/// It's the second kind of `PeerChannel` next to TCP: `channel(to:isPrivate:)` makes an outgoing one (or, asking the policy
/// first, `NetworkFactory.utpChannel`), and `accept` hands over incoming ones once their opener has shown that it got the
/// answer. A session has one manager, and tells it with `use(_:for:)` which socket each kind of address has now.
///
/// - One lock for all connections, and one timer for all of them, which sleeps until the earliest thing to do. What can
///   wait a second, such as keep-alives, waits for the next full second, so that hundreds of idle connections wake the
///   device about once a second at most, and not at all when nothing is due.
/// - Strangers are limited: connections in all, per host, half-open ones, answers to new connections per second, and out of
///   order data. An incoming connection sends nothing but the answer to its `syn` until it's confirmed, and never more
///   than `UTPLimits.amplification` times what it received.
/// - Buffers are counted in the memory budget as `MemoryUse.utp`, in an account of their own. Writers wait while there's no
///   room, and data that doesn't fit is dropped for the peer to send again.
final class UTPManager: Sendable {
  struct Options: Sendable {
    var limits = UTPLimits()
    var clock: any UTPClock = UTPSystemClock()
    /// Whether the manager runs its own timer. Tests call `tick` themselves instead.
    var runsTimer = true
    /// Makes connection IDs and sequence numbers repeat, for tests.
    var seed: UInt64?
    /// The first sequence number of every connection, so that tests can start right before the numbers start over.
    var firstSequence: UInt16?
    var budget: MemoryBudget?

    init() {}
  }

  /// How many there are, and how many strangers were turned away.
  struct Counts: Sendable, Hashable {
    var connections = 0
    var halfOpen = 0
    var connecting = 0
    /// New connections that weren't answered: over a limit, or nobody accepts them.
    var refused = 0
    /// Packets that weren't uTP of version 1, or broke its rules.
    var malformed = 0
  }

  /// Fine deadlines are met within this, and those that can wait within a second.
  static let slack: UTPTime = 1_000
  static let coarseSlack: UTPTime = 1_000_000
  /// The timer never sleeps for less, so that a deadline that's due can never make it spin.
  static let shortestSleep: UTPTime = 500

  private struct Route: Hashable {
    var connectionID: UInt16
    var peer: PeerAddress
  }

  private struct LinkEntry: Sendable {
    let link: any UTPLink
    let generation: Int
  }

  private struct Slot {
    let connection: UTPConnection
    let link: any UTPLink
    let family: AddressFamily
    var isHalfOpen: Bool
    var isConnecting: Bool
    var isAnnounced: Bool
  }

  private struct Outgoing: Sendable {
    let link: any UTPLink
    let datagram: UTPDatagram
  }

  private struct Announcement: Sendable {
    let serial: UInt64
    let peer: PeerAddress
  }

  /// What's left to do once the lock is let go.
  private struct Pending: Sendable {
    var outgoing: [Outgoing] = []
    var actions: [@Sendable () -> Void] = []
    var announcements: [Announcement] = []
    var acceptor: (@Sendable (UTPChannel) -> Void)?
    var poke = false
    var next: UTPTime?
  }

  private struct State {
    var links: [AddressFamily: LinkEntry] = [:]
    var generation = 0
    var connections: [UInt64: Slot] = [:]
    var routes: [Route: UInt64] = [:]
    /// Incoming connections by their `syn`'s connection ID and sender, to answer a `syn` that comes again.
    var syns: [Route: UInt64] = [:]
    var hosts: [String: Int] = [:]
    var halfOpenHosts: [String: Int] = [:]
    var halfOpen = 0
    var connecting = 0
    var next: UInt64 = 1
    var random: UTPRandom
    var answerTokens: Double
    var answersRefilled: UTPTime
    var acceptor: (@Sendable (UTPChannel) -> Void)?
    /// When the timer wakes next, or nil while it waits to be woken.
    var plannedWake: UTPTime?
    var refused = 0
    var malformed = 0
    var isClosed = false
  }

  let limits: UTPLimits
  let clock: any UTPClock
  private let options: Options
  private let memory: UTPMemory?
  private let state: Mutex<State>
  private let wakeup: UTPWakeup?
  private let timer = Mutex<Task<Void, Never>?>(nil)

  init(options: Options = Options()) {
    self.options = options
    limits = options.limits
    clock = options.clock
    memory = options.budget.map { UTPMemory(budget: $0) }
    state = Mutex(
      State(random: UTPRandom(seed: options.seed), answerTokens: Double(options.limits.answerBurst), answersRefilled: options.clock.now))
    wakeup = options.runsTimer ? UTPWakeup() : nil
    guard let wakeup else { return }
    let task = Task.detached(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        let pause: Duration?
        do {
          // Held only for the tick, so that a manager nobody uses can go.
          guard let manager = self else { return }
          pause = manager.timerTick()
        }
        await wakeup.wait(atMost: pause)
      }
    }
    timer.withLock { $0 = task }
  }

  deinit {
    timer.withLock { $0?.cancel() }
    wakeup?.poke()
    memory?.close()
  }

  var counts: Counts {
    state.withLock { s in
      Counts(connections: s.connections.count, halfOpen: s.halfOpen, connecting: s.connecting, refused: s.refused, malformed: s.malformed)
    }
  }

  /// Connections with data on the way, and how many of them wait at their target delay: the line is full then, and uTP
  /// gives way (MixedMode.swift).
  func load() -> (sending: Int, atTarget: Int) {
    state.withLock { s in
      var sending = 0
      var atTarget = 0
      for slot in s.connections.values {
        let statistics = slot.connection.statistics
        guard statistics.inFlight > 0 else { continue }
        sending += 1
        if let delay = statistics.queuingDelay, delay >= UTPCongestion.target * 3 / 4 { atTarget += 1 }
      }
      return (sending, atTarget)
    }
  }

  // MARK: Links

  /// Uses `link` for connections with peers of its kind of address from now on. Connections that went through the one
  /// before are closed: they can't move to another port. A proxy's relay, which carries both kinds, is used for both.
  func use(_ link: (any UTPLink)?, for family: AddressFamily) {
    let now = clock.now
    let (pending, old) = state.withLock { s -> (Pending, (any UTPLink)?) in
      let previous = s.links[family]
      if let link, let previous, previous.link === link { return (Pending(), nil) }
      var out = UTPOutput()
      s.generation += 1
      s.links[family] = link.map { LinkEntry(link: $0, generation: s.generation) }
      for slot in s.connections.values where slot.family == family { slot.connection.close(ChannelError.closed, out: &out) }
      if let link, s.acceptor != nil { link.acceptUTP(acceptHandler(for: link)) }
      let isStillUsed = s.links.values.contains { $0.link === previous?.link }
      return (finish(&s, out, now: now, touched: Array(s.connections.keys)), isStillUsed ? nil : previous?.link)
    }
    old?.acceptUTP(nil)
    perform(pending)
  }

  /// Whether connections to `address` may go the way `route` says.
  func carries(_ route: NetworkDecision.Route, to address: PeerAddress) -> Bool {
    state.withLock { $0.links[address.family]?.link.carries(route) ?? false }
  }

  /// The way connections with `address` go, if there's a link for them.
  func route(to address: PeerAddress) -> NetworkDecision.Route? {
    state.withLock { $0.links[address.family]?.link.route }
  }

  /// Incoming connections go to `handler` from now on, once their opener has shown that it got the answer. While it's nil,
  /// nobody's `syn` is answered.
  func accept(_ handler: (@Sendable (UTPChannel) -> Void)?) {
    state.withLock { s in
      s.acceptor = handler
      for entry in s.links.values { entry.link.acceptUTP(handler == nil ? nil : acceptHandler(for: entry.link)) }
    }
  }

  private func acceptHandler(for link: any UTPLink) -> @Sendable (Data, PeerAddress) -> Void {
    { [weak self, weak link] data, sender in
      guard let self, let link else { return }
      self.receiveNew(data, from: sender, via: link)
    }
  }

  /// The device moved to another network, or the way there changed: delays and packet sizes are measured again.
  func networkChanged() {
    let now = clock.now
    state.withLock { s in
      for slot in s.connections.values { slot.connection.routeChanged(now: now) }
    }
  }

  /// Ends every connection at once, with a `reset` to those that are open, and turns away new ones.
  func close() {
    let now = clock.now
    let (pending, links) = state.withLock { s -> (Pending, [any UTPLink]) in
      var out = UTPOutput()
      s.isClosed = true
      s.acceptor = nil
      for slot in s.connections.values { slot.connection.reset(now: now, out: &out) }
      let pending = finish(&s, out, now: now, touched: Array(s.connections.keys))
      let links = s.links.values.map(\.link)
      s.links = [:]
      return (pending, links)
    }
    for link in links { link.acceptUTP(nil) }
    perform(pending)
    timer.withLock { $0?.cancel() }
    wakeup?.poke()
  }

  // MARK: Connections

  /// A connection to `address` that isn't open yet: `open(timeout:)` sends its `syn`.
  func channel(to address: PeerAddress, isPrivate: Bool?) throws -> UTPChannel {
    let now = clock.now
    let limits = self.limits
    let serial = try state.withLock { s throws -> UInt64 in
      guard !s.isClosed, let entry = s.links[address.family] else { throw NetworkRefusal.unsupported }
      guard address.isValidPeer else { throw ChannelError.refused(String(localized: "That isn’t an address a peer can have.")) }
      guard s.connections.count < limits.connections, s.hosts[address.host, default: 0] < limits.perHost, s.connecting < limits.connecting
      else { throw ChannelError.refused(String(localized: "Too many uTP connections at once.")) }
      let serial = s.next
      for _ in 0..<16 {
        let id = UInt16.random(in: .min ... .max, using: &s.random)
        let route = Route(connectionID: id, peer: address)
        guard s.routes[route] == nil, entry.link.registerUTP(connectionID: id, from: address, packetHandler(for: serial)) else { continue }
        let first = options.firstSequence ?? UInt16.random(in: .min ... .max, using: &s.random)
        let connection = UTPConnection(
          outgoing: serial, to: address, receiveID: id, firstSequence: first, isPrivate: isPrivate, limits: limits, memory: memory, now: now)
        s.next += 1
        s.connections[serial] = Slot(
          connection: connection, link: entry.link, family: address.family, isHalfOpen: false, isConnecting: true, isAnnounced: true)
        s.routes[route] = serial
        s.hosts[address.host, default: 0] += 1
        s.connecting += 1
        return serial
      }
      throw ChannelError.refused(String(localized: "Too many uTP connections at once."))
    }
    return UTPChannel(manager: self, serial: serial, peer: address, isOutgoing: true)
  }

  private func packetHandler(for serial: UInt64) -> @Sendable (Data) -> Void {
    { [weak self] data in self?.receive(data, serial: serial) }
  }

  func open(_ serial: UInt64, timeout: Duration) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let now = clock.now
        let pending = state.withLock { s -> Pending in
          var out = UTPOutput()
          guard let slot = s.connections[serial] else {
            out.actions.append { continuation.resume(throwing: ChannelError.closed) }
            return Pending(actions: out.actions)
          }
          slot.connection.start(deadline: now + Self.microseconds(timeout), now: now, out: &out)
          slot.connection.waitUntilOpen(continuation, out: &out)
          return finish(&s, out, now: now, touched: [serial])
        }
        perform(pending)
      }
    } onCancel: {
      close(serial)
    }
  }

  func read(_ serial: UInt64, _ read: UTPRead) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
        let now = clock.now
        let pending = state.withLock { s -> Pending in
          var out = UTPOutput()
          guard let slot = s.connections[serial] else {
            out.actions.append { continuation.resume(throwing: ChannelError.closed) }
            return Pending(actions: out.actions)
          }
          slot.connection.read(read, continuation, now: now, out: &out)
          return finish(&s, out, now: now, touched: [serial])
        }
        perform(pending)
      }
    } onCancel: {
      close(serial)
    }
  }

  func write(_ serial: UInt64, _ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    let now = clock.now
    let pending = state.withLock { s -> Pending in
      var out = UTPOutput()
      guard let slot = s.connections[serial] else {
        out.actions.append { completion(ChannelError.closed) }
        return Pending(actions: out.actions)
      }
      slot.connection.write(data, completion: completion, now: now, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  func close(_ serial: UInt64) {
    let now = clock.now
    let pending = state.withLock { s -> Pending in
      guard let slot = s.connections[serial] else { return Pending() }
      var out = UTPOutput()
      slot.connection.closeByApp(now: now, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  func statistics(of serial: UInt64) -> UTPStatistics? { state.withLock { $0.connections[serial]?.connection.statistics } }

  /// Where the connection is, or nil once it's gone.
  func phase(of serial: UInt64) -> UTPConnection.Phase? { state.withLock { $0.connections[serial]?.connection.phase } }

  func hasReachedEnd(_ serial: UInt64) -> Bool { state.withLock { $0.connections[serial]?.connection.hasReachedEnd ?? true } }

  /// Sends the `syn` without waiting for its answer, for callers that poll.
  func start(_ serial: UInt64, timeout: Duration) {
    let now = clock.now
    let pending = state.withLock { s -> Pending in
      guard let slot = s.connections[serial] else { return Pending() }
      var out = UTPOutput()
      slot.connection.start(deadline: now + Self.microseconds(timeout), now: now, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  /// Takes what arrived, up to `maximum` bytes, without waiting.
  func available(_ serial: UInt64, upTo maximum: Int) -> Data {
    let now = clock.now
    let (data, pending) = state.withLock { s -> (Data, Pending) in
      guard let slot = s.connections[serial] else { return (Data(), Pending()) }
      var out = UTPOutput()
      let data = slot.connection.takeAvailable(upTo: maximum, now: now, out: &out)
      return (data, finish(&s, out, now: now, touched: [serial]))
    }
    perform(pending)
    return data
  }

  // MARK: Datagrams

  /// A packet for the connection with this serial number, which the sorter found by its connection ID and sender.
  private func receive(_ data: Data, serial: UInt64) {
    let now = clock.now
    guard let packet = UTPPacket.parse(data) else {
      state.withLock { $0.malformed += 1 }
      return
    }
    let pending = state.withLock { s -> Pending in
      guard let slot = s.connections[serial] else { return Pending() }
      var out = UTPOutput()
      slot.connection.receive(packet, size: data.count, now: now, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  /// A `syn` with a connection ID nobody registered: a new connection, or one whose answer was lost.
  private func receiveNew(_ data: Data, from peer: PeerAddress, via link: any UTPLink) {
    let now = clock.now
    guard let packet = UTPPacket.parse(data), packet.kind == .syn else {
      state.withLock { $0.malformed += 1 }
      return
    }
    let limits = self.limits
    let pending = state.withLock { s -> Pending in
      guard !s.isClosed, s.acceptor != nil, let entry = s.links[peer.family], entry.link === link, peer.isValidPeer else {
        s.refused += 1
        return Pending()
      }
      var out = UTPOutput()
      let synRoute = Route(connectionID: packet.connectionID, peer: peer)
      if let serial = s.syns[synRoute], let slot = s.connections[serial] {
        guard Self.takeAnswer(&s, now: now, limits: limits) else { return Pending() }
        slot.connection.receive(packet, size: data.count, now: now, out: &out)
        return finish(&s, out, now: now, touched: [serial])
      }
      let route = Route(connectionID: packet.connectionID &+ 1, peer: peer)
      guard s.connections.count < limits.connections, s.hosts[peer.host, default: 0] < limits.perHost, s.halfOpen < limits.halfOpen,
        s.halfOpenHosts[peer.host, default: 0] < limits.halfOpenPerHost, s.routes[route] == nil, Self.takeAnswer(&s, now: now, limits: limits)
      else {
        s.refused += 1
        return Pending()
      }
      let serial = s.next
      guard link.registerUTP(connectionID: route.connectionID, from: peer, packetHandler(for: serial)) else {
        s.refused += 1
        return Pending()
      }
      s.next += 1
      let first = options.firstSequence ?? UInt16.random(in: .min ... .max, using: &s.random)
      let connection = UTPConnection(
        incoming: serial, syn: packet, size: data.count, from: peer, firstSequence: first, limits: limits, memory: memory, now: now)
      s.connections[serial] = Slot(
        connection: connection, link: link, family: peer.family, isHalfOpen: true, isConnecting: false, isAnnounced: false)
      s.routes[route] = serial
      s.syns[synRoute] = serial
      s.hosts[peer.host, default: 0] += 1
      s.halfOpenHosts[peer.host, default: 0] += 1
      s.halfOpen += 1
      connection.answer(now: now, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  /// Answers to new connections come from a bucket that fills at `answersPerSecond`, so that nobody can make this device
  /// answer a flood of forged ones.
  private static func takeAnswer(_ s: inout State, now: UTPTime, limits: UTPLimits) -> Bool {
    let elapsed = Double(now > s.answersRefilled ? now - s.answersRefilled : 0) / 1_000_000
    s.answersRefilled = max(now, s.answersRefilled)
    s.answerTokens = min(Double(limits.answerBurst), s.answerTokens + elapsed * Double(limits.answersPerSecond))
    guard s.answerTokens >= 1 else { return false }
    s.answerTokens -= 1
    return true
  }

  // MARK: The timer

  /// Does what's due for every connection, and returns when something is due next, or nil if nothing is. Tests call it
  /// whenever their clock moved.
  @discardableResult
  func tick() -> UTPTime? {
    let now = clock.now
    let pending = state.withLock { s -> Pending in
      var out = UTPOutput()
      var touched: [UInt64] = []
      for (serial, slot) in s.connections {
        let (soon, later) = slot.connection.deadlines()
        let isDue = soon.map { $0 <= now + Self.slack } ?? false || later.map { $0 <= now + Self.coarseSlack } ?? false
        guard isDue else { continue }
        slot.connection.tick(now: now, out: &out)
        touched.append(serial)
      }
      var pending = finish(&s, out, now: now, touched: touched)
      pending.next = Self.nextDeadline(s, now: now)
      s.plannedWake = pending.next
      pending.poke = false
      return pending
    }
    perform(pending)
    return pending.next
  }

  /// The timer's own tick: how long it may sleep afterwards, or nil to sleep until it's woken.
  private func timerTick() -> Duration? {
    guard let next = tick() else { return nil }
    let now = clock.now
    return .microseconds(Int64(clamping: max(next > now ? next - now : 0, Self.shortestSleep)))
  }

  /// The earliest deadline of all connections.
  private static func nextDeadline(_ s: State, now: UTPTime) -> UTPTime? {
    var next: UTPTime?
    for slot in s.connections.values {
      if let due = deadline(of: slot.connection, now: now) { next = min(next ?? due, due) }
    }
    return next
  }

  /// When a connection has something to do next. What can wait is rounded up to the next full second, so that the
  /// deadlines of many connections fall together.
  private static func deadline(of connection: UTPConnection, now: UTPTime) -> UTPTime? {
    let (soon, later) = connection.deadlines()
    let early = soon.map { max($0, now) }
    let rounded = later.map { ($0 / coarseSlack + 1) * coarseSlack }
    switch (early, rounded) {
    case (let soon?, let later?): return min(soon, later)
    case (let soon?, nil): return soon
    case (nil, let later?): return later
    case (nil, nil): return nil
    }
  }

  // MARK: Working through what's left

  /// Pairs the datagrams with their links, takes stock of the connections that were worked on, announces incoming ones
  /// that were confirmed, removes closed ones, and decides whether the timer has to wake earlier.
  private func finish(_ s: inout State, _ out: UTPOutput, now: UTPTime, touched: [UInt64]) -> Pending {
    var pending = Pending(actions: out.actions)
    for datagram in out.datagrams {
      guard let slot = s.connections[datagram.serial] else { continue }
      pending.outgoing.append(Outgoing(link: slot.link, datagram: datagram))
    }
    var extra = UTPOutput()
    for serial in touched {
      guard var slot = s.connections[serial] else { continue }
      let connection = slot.connection
      let host = connection.peer.host
      if slot.isHalfOpen, !connection.isHalfOpen {
        slot.isHalfOpen = false
        s.halfOpen -= 1
        s.halfOpenHosts[host] = s.halfOpenHosts[host].flatMap { $0 > 1 ? $0 - 1 : nil }
      }
      if slot.isConnecting, connection.phase != .idle, connection.phase != .connecting {
        slot.isConnecting = false
        s.connecting -= 1
      }
      if !slot.isAnnounced, connection.phase == .open {
        slot.isAnnounced = true
        if s.acceptor != nil {
          pending.announcements.append(Announcement(serial: serial, peer: connection.peer))
        } else {
          connection.closeByApp(now: now, out: &extra)
        }
      }
      if connection.isClosed {
        s.connections[serial] = nil
        let route = Route(connectionID: connection.receiveID, peer: connection.peer)
        if s.routes[route] == serial { s.routes[route] = nil }
        if !connection.isOutgoing {
          let synRoute = Route(connectionID: connection.sendID, peer: connection.peer)
          if s.syns[synRoute] == serial { s.syns[synRoute] = nil }
        }
        s.hosts[host] = s.hosts[host].flatMap { $0 > 1 ? $0 - 1 : nil }
        slot.link.unregisterUTP(connectionID: connection.receiveID, from: connection.peer)
        continue
      }
      s.connections[serial] = slot
      if wakeup != nil, let due = Self.deadline(of: connection, now: now), due + Self.slack < s.plannedWake ?? .max {
        s.plannedWake = due
        pending.poke = true
      }
    }
    for datagram in extra.datagrams {
      guard let slot = s.connections[datagram.serial] else { continue }
      pending.outgoing.append(Outgoing(link: slot.link, datagram: datagram))
    }
    pending.actions += extra.actions
    pending.acceptor = s.acceptor
    return pending
  }

  /// Sends, resumes and announces, outside the lock.
  private func perform(_ pending: Pending) {
    var refused: [UInt64: String] = [:]
    for item in pending.outgoing {
      let datagram = item.datagram
      let outcome =
        datagram.isProbe
        ? item.link.sendProbe(datagram.data, to: datagram.peer, isPrivate: datagram.isPrivate)
        : item.link.sendUTP(datagram.data, to: datagram.peer, isPrivate: datagram.isPrivate)
      if case .refused(let why) = outcome { refused[datagram.serial] = why }
    }
    for action in pending.actions { action() }
    for announcement in pending.announcements {
      let channel = UTPChannel(manager: self, serial: announcement.serial, peer: announcement.peer, isOutgoing: false)
      if let acceptor = pending.acceptor { acceptor(channel) } else { channel.close() }
    }
    if pending.poke { wakeup?.poke() }
    for (serial, why) in refused { fail(serial, ChannelError.refused(why)) }
  }

  /// Ends a connection whose datagrams the policy doesn't let go.
  private func fail(_ serial: UInt64, _ error: ChannelError) {
    let now = clock.now
    let pending = state.withLock { s -> Pending in
      guard let slot = s.connections[serial] else { return Pending() }
      var out = UTPOutput()
      slot.connection.close(error, out: &out)
      return finish(&s, out, now: now, touched: [serial])
    }
    perform(pending)
  }

  static func microseconds(_ duration: Duration) -> UTPTime {
    let (seconds, attoseconds) = duration.components
    return UTPTime(max(seconds, 0)) * 1_000_000 + UTPTime(max(attoseconds, 0) / 1_000_000_000_000)
  }
}

/// Wakes the manager's timer early, when something is due before it planned to wake.
final class UTPWakeup: Sendable {
  private struct State {
    var waiter: CheckedContinuation<Void, Never>?
    var isPoked = false
    var serial: UInt64 = 0
    var sleeper: Task<Void, Never>?
  }

  private let state = Mutex(State())

  func poke() {
    let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
      guard let waiter = s.waiter else {
        s.isPoked = true
        return nil
      }
      s.waiter = nil
      s.sleeper?.cancel()
      s.sleeper = nil
      return waiter
    }
    waiter?.resume()
  }

  /// Returns after `limit`, when poked, or at once if it was poked since it last returned.
  func wait(atMost limit: Duration?) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let isPoked = state.withLock { s -> Bool in
        if s.isPoked {
          s.isPoked = false
          return true
        }
        s.serial += 1
        s.waiter = continuation
        if let limit {
          let serial = s.serial
          // A tenth of the time may be added, so that the system can wake for several timers at once.
          let tolerance = min(max(limit / 10, .microseconds(200)), .seconds(1))
          s.sleeper = Task { [weak self] in
            guard (try? await Task.sleep(for: limit, tolerance: tolerance)) != nil else { return }
            self?.fire(serial)
          }
        }
        return false
      }
      if isPoked { continuation.resume() }
    }
  }

  private func fire(_ serial: UInt64) {
    let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
      guard s.serial == serial, let waiter = s.waiter else { return nil }
      s.waiter = nil
      s.sleeper = nil
      return waiter
    }
    waiter?.resume()
  }
}
