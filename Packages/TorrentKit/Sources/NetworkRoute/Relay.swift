import Foundation
import Network
import OSLog
import Synchronization

/// A small proxy on this device for programs that can't follow the route themselves: yt-dlp, FFmpeg, macOS's ssh, players,
/// and on Android everything that `URLSession` loads. It speaks SOCKS5 and HTTP, and has addresses for players. Only
/// this device can reach it, and only with the password it makes each time it starts. What it carries goes the way the route
/// says for the program's kind of traffic, waits like everything else while that isn't ready, and closes when it changes. It
/// looks names up again, so for web downloads and web seeds it keeps to the internet as their own check does (`expect`).
public final class LocalRelay: Sendable {
  /// The one the apps use, for the shared router.
  public static let shared = LocalRelay(router: .shared)

  public let router: NetworkRouter
  /// Made new at each start, and never written anywhere. Letters, digits, `-` and `_`, so it fits into a URL as it is.
  var secret: String { state.withLock { $0.secret } }
  /// How long a request waits for the route to be ready.
  let waiting: Duration
  private let state = Mutex(State())
  /// Slows down whoever keeps trying passwords, tokens or tickets.
  let guesses = GuessLimit()
  private let logger = Logger(subsystem: "Swirl", category: "Relay")

  private struct State: Sendable {
    var secret = LocalRelay.random(32)
    var listener: NWListener?
    var port: UInt16?
    var starting: Task<UInt16, any Error>?
    /// Counts starts and stops, so that a start that a stop overtook doesn't run on.
    var round = 0
    /// What players have in their addresses, one for each kind of traffic.
    var tokens: [TrafficKind: String] = [:]
    var tickets: [String: Ticket] = [:]
    var connections = 0
    /// What callers that check addresses themselves found about where they're about to connect (`expect`).
    var findings: [Destination: Finding] = [:]
  }

  /// One connection to one place, for a program that can only send bytes, such as ssh's ProxyCommand.
  struct Ticket: Sendable {
    let kind: TrafficKind
    let host: RouteHost
    let port: UInt16
    let expires: ContinuousClock.Instant
  }

  /// A place that a caller which checks addresses itself, such as DownloadKit, is about to reach for one kind of traffic.
  struct Destination: Hashable, Sendable {
    let kind: TrafficKind
    let host: RouteHost
    let port: UInt16
  }

  /// What that caller's check found: whether the person let the place be on this device or in the same network.
  struct Finding: Sendable {
    let mayBeLocal: Bool
    let until: ContinuousClock.Instant
  }

  /// Who asks: a kind of traffic, or on Android everything that `URLSession` loads, which can't say which kind it is.
  enum Access: Sendable, Hashable {
    case kind(TrafficKind)
    case shared
    /// A kind of traffic for what a device that doesn't manage asked for from afar, such as yt-dlp for its video: it only
    /// reaches the internet, whatever the address, its name or a redirect says (`access(for:keepingToTheInternet:)`).
    case internet(TrafficKind)
  }

  /// What the name of an access that keeps to the internet ends with. A kind's own name has no "-".
  static let internetMark = "-internet"

  /// What a program has to say first to use a ticket.
  static let ticketMark = Data("SWIRL ".utf8)
  static let sharedUser = "shared"
  static let connectionLimit = 256
  /// For saying what it wants. Then it's for as long as the connection lasts.
  static let handshakeTime: Duration = .seconds(20)
  static let waitTime: Duration = .seconds(30)
  static let ticketTime: Duration = .seconds(120)
  /// How long a caller's finding holds: enough for a wait for the route on its side and on the relay's.
  static let findingTime: Duration = .seconds(120)

  public init(router: NetworkRouter, waitTime: Duration = .seconds(30)) {
    self.router = router
    waiting = waitTime
  }

  /// Text from 6 random bits in each character, from the system's generator.
  static func random(_ count: Int) -> String {
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
    var generator = SystemRandomNumberGenerator()
    return String((0..<count).map { _ in alphabet[Int(generator.next() % 64)] })
  }

  /// Compares in a time that doesn't depend on where they differ, so that the time a refusal takes says nothing about the password.
  static func same(_ a: String, _ b: String) -> Bool {
    let a = Array(a.utf8), b = Array(b.utf8)
    var difference = UInt8(truncatingIfNeeded: a.count ^ b.count)
    for index in 0..<max(a.count, b.count) {
      difference |= (index < a.count ? a[index] : 0) ^ (index < b.count ? b[index] : 0)
    }
    return difference == 0 && a.count == b.count
  }

  /// Its port, once it runs.
  public var port: UInt16? { state.withLock { $0.port } }

  /// Starts it, unless it runs already, and returns its port.
  public func start() async throws -> UInt16 {
    let (running, starting): (UInt16?, Task<UInt16, any Error>?) = state.withLock { state in
      if let port = state.port { return (port, nil) }
      if let starting = state.starting { return (nil, starting) }
      state.round += 1
      let round = state.round
      let starting = Task { try await self.listen(round) }
      state.starting = starting
      return (nil, starting)
    }
    if let running { return running }
    guard let starting else { throw RouteError.relayUnavailable }
    return try await starting.value
  }

  /// Stops it, and a start that hasn't finished yet. What it carries goes on until it ends. The password, the players'
  /// addresses and the tickets are forgotten, so that the next start has new ones and nothing given out before works anymore.
  /// On Android the relay that became the proxy of the whole process keeps running, because that can't change again.
  public func stop() {
    #if os(Android) || os(Linux)
    if let port, RoutedURLSession.processProxyPort.withLock({ $0 }) == port { return }
    #endif
    let (listener, starting) = state.withLock { state in
      defer { Self.forget(&state) }
      return (state.listener, state.starting)
    }
    listener?.cancel()
    starting?.cancel()
  }

  private static func forget(_ state: inout State) {
    state.listener = nil
    state.port = nil
    state.starting = nil
    state.round += 1
    state.tickets = [:]
    state.tokens = [:]
    state.secret = Self.random(32)
  }

  /// The system can end a listener by itself, such as when iOS takes back the sockets of a suspended app. Then it's as if
  /// it was stopped, and the next start makes a new one instead of handing out a port that nobody answers on.
  private func lost(_ listener: NWListener) {
    let isCurrent = state.withLock { state in
      guard state.listener === listener else { return false }
      Self.forget(&state)
      return true
    }
    guard isCurrent else { return }
    listener.cancel()
    logger.info("Relay ended by the system")
  }

  private func listen(_ round: Int) async throws -> UInt16 {
    let parameters = NWParameters.tcp
    // Only this device can reach it.
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener: NWListener
    do {
      listener = try NWListener(using: parameters)
    } catch {
      state.withLock { state in
        if state.round == round { state.starting = nil }
      }
      throw RouteError.relayUnavailable
    }
    listener.newConnectionHandler = { [weak self] connection in
      guard let self else { return connection.cancel() }
      self.accept(connection)
    }
    let ready = AsyncStream<UInt16?>.makeStream()
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      switch state {
      case .ready: ready.continuation.yield(listener?.port?.rawValue)
      // A start mustn't hang on a listener that waits, so waiting counts as failing.
      case .failed, .cancelled, .waiting:
        ready.continuation.yield(nil)
        if let self, let listener { self.lost(listener) }
      default: break
      }
    }
    listener.start(queue: DispatchQueue(label: "Swirl.relay", qos: .userInitiated))
    var found: UInt16?
    for await port in ready.stream {
      found = port
      break
    }
    // A stop since this start began wins, and so does a start after that stop.
    let isRunning = state.withLock { state in
      guard state.round == round else { return false }
      state.starting = nil
      guard let found, found != 0 else { return false }
      state.listener = listener
      state.port = found
      return true
    }
    guard isRunning, let found else {
      listener.cancel()
      throw RouteError.relayUnavailable
    }
    // It may have ended between being ready and being taken, when `lost` couldn't know it yet.
    guard case .ready = listener.state else {
      lost(listener)
      throw RouteError.relayUnavailable
    }
    logger.info("Relay on port \(found, privacy: .public)")
    return found
  }

  /// What a program needs to come through, starting the relay if it isn't running.
  public func access(for kind: TrafficKind) async throws -> RelayAccess {
    let port = try await start()
    return RelayAccess(kind: kind, port: port, username: kind.rawValue, password: secret, playerToken: token(for: kind))
  }

  /// The same for what a device that doesn't manage asked for from afar: every connection has to reach the internet, not this
  /// device or its network, and the relay checks where each one went, after the lookups of names and every redirect.
  public func access(for kind: TrafficKind, keepingToTheInternet: Bool) async throws -> RelayAccess {
    guard keepingToTheInternet else { return try await access(for: kind) }
    let port = try await start()
    return RelayAccess(kind: kind, port: port, username: kind.rawValue + Self.internetMark, password: secret, playerToken: token(for: kind))
  }

  /// On Android, for everything `URLSession` loads, which goes through one proxy for the whole process.
  func sharedAccess() async throws -> RelayAccess {
    let port = try await start()
    return RelayAccess(kind: .web, port: port, username: Self.sharedUser, password: secret, playerToken: token(for: .web))
  }

  /// One connection to `host`, for a program that can only send bytes. It's good for one use within two minutes.
  public func ticket(for kind: TrafficKind, to host: String, port: UInt16) async throws -> RelayTicket {
    guard let destination = RouteHost(host), port != 0 else { throw RouteError.badDestination }
    let relayPort = try await start()
    let token = Self.random(32)
    state.withLock { state in
      let now = ContinuousClock.now
      state.tickets = state.tickets.filter { $0.value.expires > now }
      state.tickets[token] = Ticket(kind: kind, host: destination, port: port, expires: now + Self.ticketTime)
    }
    return RelayTicket(port: relayPort, token: token)
  }

  /// Hears what a caller that checks addresses itself found right before it connects through the relay, such as DownloadKit
  /// for every request: whether the person let this place be on this device or in the same network. The relay looks the name
  /// up once more, so for the kinds that keep to the internet (`TrafficKind.keepsToTheInternet`) it only lets a connection
  /// reach such an address when that was found. It's said inside the app and never over a connection, so no page or server
  /// can let itself in.
  public func expect(_ kind: TrafficKind, to host: String, port: UInt16, mayBeLocal: Bool) {
    guard kind.keepsToTheInternet, let destination = RouteHost(host), port != 0 else { return }
    let now = ContinuousClock.now
    state.withLock { state in
      if state.findings.count >= 256 { state.findings = state.findings.filter { $0.value.until > now } }
      state.findings[Destination(kind: kind, host: destination, port: port)] = Finding(mayBeLocal: mayBeLocal, until: now + Self.findingTime)
    }
  }

  /// Whether what `access` connects to at `host` has to be on the internet: for a kind that keeps to it, unless its caller found
  /// that the person let this place be nearby. On Android everything `URLSession` loads signs in as one and can't say its kind,
  /// so there what DownloadKit found about the place decides, and what it didn't speak for goes as it is.
  func mustStayOnTheInternet(_ access: Access, to host: RouteHost, port: UInt16) -> Bool {
    let findings = state.withLock { $0.findings }, now = ContinuousClock.now
    func found(_ kind: TrafficKind) -> Bool? {
      guard let finding = findings[Destination(kind: kind, host: host, port: port)], finding.until > now else { return nil }
      return finding.mayBeLocal
    }
    switch access {
    case .kind(let kind): return kind.keepsToTheInternet && found(kind) != true
    case .shared: return TrafficKind.allCases.contains { $0.keepsToTheInternet && found($0) == false }
    case .internet: return true
    }
  }

  func token(for kind: TrafficKind) -> String {
    state.withLock { state in
      if let token = state.tokens[kind] { return token }
      let token = Self.random(24)
      state.tokens[kind] = token
      return token
    }
  }

  /// Who has this name and password, if anyone.
  func access(user: String, password: String) -> Access? {
    guard Self.same(password, secret) else {
      guesses.wrong()
      return nil
    }
    if user == Self.sharedUser { return .shared }
    if user.hasSuffix(Self.internetMark) { return TrafficKind(rawValue: String(user.dropLast(Self.internetMark.count))).map(Access.internet) }
    return TrafficKind(rawValue: user).map(Access.kind)
  }

  func player(token: String) -> TrafficKind? {
    let kind = state.withLock { state in state.tokens.first { Self.same($0.value, token) }?.key }
    if kind == nil { guesses.wrong() }
    return kind
  }

  private func takeTicket(_ token: String) -> Ticket? {
    let ticket = state.withLock { state -> Ticket? in
      guard let ticket = state.tickets.removeValue(forKey: token), ticket.expires > .now else { return nil }
      return ticket
    }
    if ticket == nil { guesses.wrong() }
    return ticket
  }

  // MARK: Connections

  /// What a connection turned out to be once it said what it wants.
  enum Next: Sendable {
    /// Bytes both ways.
    case pipe(any ByteStream, RoutedStream)
    case player(PlayerRequest)
    case done
  }

  private func accept(_ connection: NWConnection) {
    // It only listens on 127.0.0.1, and this makes sure: nobody else may use the way out.
    guard Self.isLoopback(connection.endpoint) else { return connection.cancel() }
    let isAllowed = state.withLock { state in
      guard state.connections < Self.connectionLimit else { return false }
      state.connections += 1
      return true
    }
    guard isAllowed else { return connection.cancel() }
    Task.detached(priority: .userInitiated) { [self] in
      await serve(NWStream(connection))
      state.withLock { $0.connections -= 1 }
    }
  }

  static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
    guard case .hostPort(let host, _) = endpoint, let address = NumericAddress(endpointHost: host) else { return false }
    return address.isLoopback
  }

  private func serve(_ client: NWStream) async {
    defer { client.close() }
    let next: Next
    do {
      // Saying what it wants has a limit, and so does waiting for the route, which comes on top.
      next = try await withDeadline(Self.handshakeTime + waiting, closing: client, timeout: RouteError.timedOut) { () async throws -> Next in
        try await client.open(timeout: .seconds(5))
        return try await self.handshake(client)
      }
    } catch {
      return
    }
    switch next {
    case .pipe(let program, let server):
      defer { server.close() }
      await Self.pipe(program, server)
    case .player(let request):
      await servePlayer(client, request)
    case .done:
      break
    }
  }

  /// What the first bytes say: SOCKS5 starts with its version, a ticket with its mark, and anything else is HTTP.
  private func handshake(_ client: NWStream) async throws -> Next {
    var buffer = Data()
    while true {
      buffer += try await client.receive(upTo: 8_192)
      if buffer.first == 5 { return try await serveSOCKS5(PrefixedStream(client, prefix: buffer)) }
      let mark = Self.ticketMark
      if buffer.starts(with: mark) {
        let end = Data("\r\n".utf8)
        if let range = buffer.range(of: end) {
          let token = String(decoding: buffer[buffer.startIndex + mark.count..<range.lowerBound], as: UTF8.self)
          return try await serveTicket(client, token: token, rest: Data(buffer[range.upperBound...]))
        }
        guard buffer.count < 256 else { return .done }
      } else if !mark.starts(with: buffer.prefix(mark.count)) {
        return try await serveHTTP(client, after: buffer)
      }
    }
  }

  private func serveTicket(_ client: NWStream, token: String, rest: Data) async throws -> Next {
    await guesses.pause()
    guard let ticket = takeTicket(token) else { return .done }
    // A program that can only send bytes learns nothing from an answer: the connection just ends.
    guard let server = try? await open(.kind(ticket.kind), to: ticket.host, port: ticket.port) else { return .done }
    return .pipe(rest.isEmpty ? client : PrefixedStream(client, prefix: rest), server)
  }

  /// SOCKS5's server side, with a name and password only (RFC 1928, RFC 1929). Only CONNECT: programs that need the relay
  /// don't send UDP.
  private func serveSOCKS5(_ client: any ByteStream) async throws -> Next {
    let hello = [UInt8](try await client.receive(exactly: 2))
    guard hello[0] == 5, hello[1] > 0 else { return .done }
    let methods = [UInt8](try await client.receive(exactly: Int(hello[1])))
    guard methods.contains(2) else {
      try? await client.send(Data([5, 0xFF]))
      return .done
    }
    try await client.send(Data([5, 2]))
    let version = [UInt8](try await client.receive(exactly: 2))
    guard version[0] == 1, version[1] > 0 else { return .done }
    let user = String(decoding: try await client.receive(exactly: Int(version[1])), as: UTF8.self)
    let length = Int([UInt8](try await client.receive(exactly: 1))[0])
    var password = ""
    if length > 0 { password = String(decoding: try await client.receive(exactly: length), as: UTF8.self) }
    await guesses.pause()
    guard let access = self.access(user: user, password: password) else {
      try? await client.send(Data([1, 1]))
      return .done
    }
    try await client.send(Data([1, 0]))
    let request = [UInt8](try await client.receive(exactly: 4))
    guard request[0] == 5, request[2] == 0 else { return .done }
    let target: SOCKS5.Bound
    do {
      target = try await SOCKS5.readAddress(type: request[3], from: client)
    } catch {
      try? await client.send(SOCKS5.reply(8))
      return .done
    }
    guard request[1] == SOCKS5.Command.connect.rawValue else {
      try? await client.send(SOCKS5.reply(7))
      return .done
    }
    guard let host = target.host, target.port != 0 else {
      try? await client.send(SOCKS5.reply(4))
      return .done
    }
    do {
      let server = try await open(access, to: host, port: target.port)
      try await client.send(SOCKS5.reply(0))
      return .pipe(client, server)
    } catch {
      try? await client.send(SOCKS5.reply(Self.socksCode(for: error)))
      return .done
    }
  }

  /// The way out for one who asks: the route of its kind, waited for if it has to be, and closed once that changes.
  func open(_ access: Access, to host: RouteHost, port: UInt16) async throws -> RoutedStream {
    switch access {
    case .kind(let kind):
      let route = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: waiting)
      return try await reach(route, to: host, port: port, keepingToTheInternet: mustStayOnTheInternet(access, to: host, port: port))
    case .internet(let kind):
      let route = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: waiting)
      return try await reach(route, to: host, port: port, keepingToTheInternet: true)
    case .shared:
      let kinds = TrafficKind.allCases.filter(\.usesSharedWebStack)
      let deadline = ContinuousClock.now + waiting
      while true {
        // Noted before the way is chosen: one of them that changes while this opens makes it close at once.
        let generations = Dictionary(uniqueKeysWithValues: kinds.map { ($0, router.generation(of: $0)) })
        guard let chosen = router.decide(forAll: kinds, host: host) else { throw RouteError.off(.chosen) }
        let kind = chosen.0
        guard case .waiting = chosen.1 else {
          let route = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: max(deadline - .now, .zero))
          let stream = try await reach(route, to: host, port: port, keepingToTheInternet: mustStayOnTheInternet(access, to: host, port: port))
          // The way of the others counts too: if one of them changes, this may not be the way anymore.
          let watches = kinds.filter { $0 != kind }.map { other in
            router.watch(NetworkRouter.Key(kind: other, transport: .tcp), generation: generations[other] ?? 0) { stream.close() }
          }
          stream.keep(watches)
          return stream
        }
        let left = deadline - .now
        guard left > .zero else { throw RouteError.timedOut }
        do {
          _ = try await router.route(for: kind, host: host, transport: .tcp, waitingAtMost: left)
        } catch RouteError.off {
          continue
        }
      }
    }
  }

  /// Connects the way `route` says. Where it has to keep to the internet, an address in numbers that isn't there is refused
  /// before anything goes out, and for a name, which may lead somewhere else now than for its caller's check a moment ago,
  /// what counts is where the connection went, before a byte goes through. Through a proxy the proxy looks the name up, and
  /// only its own network is reachable from there, so that's left to it.
  private func reach(_ route: Route, to host: RouteHost, port: UInt16, keepingToTheInternet: Bool) async throws -> RoutedStream {
    let checks = keepingToTheInternet && route.proxy == nil
    if checks, let address = host.numeric { try refuseNearby(address) }
    let stream = try await router.open(route, to: host, port: port)
    guard checks else { return stream }
    do {
      try refuseNearby(stream.remoteAddress)
    } catch {
      stream.close()
      throw error
    }
    return stream
  }

  /// Refuses an address that isn't on the internet, or that's one of this device's own, and one that isn't known.
  private func refuseNearby(_ address: NumericAddress?) throws {
    guard let address, address.isPublic, !router.interfaces.contains(where: { $0.addresses.contains(address) }) else {
      throw RouteError.localDestination
    }
  }

  /// SOCKS5's word for what went wrong (RFC 1928, section 6).
  static func socksCode(for error: any Error) -> UInt8 {
    switch error as? RouteError {
    case .off?, .localDestination?: 2
    case .notReady?: 3
    case .proxy(.destinationRefused)?: 5
    case .proxy(.destinationUnreachable)?, .timedOut?, .proxy(.timedOut)?: 4
    case .failed(let why)? where why.localizedCaseInsensitiveContains("refused"): 5
    case .failed?: 4
    default: 1
    }
  }

  /// Copies both ways until one side is done. A program that's done sending may still wait for the answer, so that side gets
  /// a while longer, but not forever.
  static func pipe(_ program: any ByteStream, _ server: RoutedStream) async {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await copy(from: program, to: server)
        return false
      }
      group.addTask {
        await copy(from: server, to: program)
        return true
      }
      while let serverIsDone = await group.next() {
        if serverIsDone { break }
        group.addTask {
          try? await Task.sleep(for: .seconds(120))
          return true
        }
      }
      program.close()
      server.close()
      group.cancelAll()
    }
  }

  static func copy(from source: any ByteStream, to target: any ByteStream) async {
    while let data = try? await source.receive(upTo: 65_536) {
      guard (try? await target.send(data)) != nil else { return }
    }
  }
}
