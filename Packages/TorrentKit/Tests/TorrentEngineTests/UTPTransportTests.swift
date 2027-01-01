import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// A connection that's open at once and carries nothing, for races.
final class RaceChannel: PeerChannel {
  let kind: PeerChannelKind
  private let closed = Mutex(false)

  init(kind: PeerChannelKind) { self.kind = kind }

  var remoteAddress: PeerAddress? { PeerAddress(host: "192.0.2.7", port: 6881) }
  var localAddress: PeerAddress? { nil }
  var isClosed: Bool { closed.withLock { $0 } }

  func open(timeout: Duration) async throws {}
  func receive(exactly count: Int) async throws -> Data { throw ChannelError.closed }
  func receive(upTo maximum: Int) async throws -> Data { throw ChannelError.closed }
  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { completion(ChannelError.closed) }
  func close() { closed.withLock { $0 = true } }
}

/// Holds an attempt until the test lets it go, or its task is cancelled.
final class RaceGate: Sendable {
  private let stream: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation

  init() { (stream, continuation) = AsyncStream<Void>.makeStream() }

  func wait() async {
    for await _ in stream { return }
  }

  func open() {
    continuation.yield()
    continuation.finish()
  }
}

@Suite("TCP and uTP side by side", .timeLimit(.minutes(3)))
struct UTPTransportTests {
  static let both = ConnectionPlan(attempts: [ConnectionPlan.utpNow, .init(kind: .tcp, delay: ConnectionPlan.offset)])
  static let now = ContinuousClock.now

  /// Waits for something that's bound to happen, however slow the computer is.
  private static func eventually(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
  }

  // MARK: Plans

  @Test func unknownPeersAreTriedByUTPFirstAndTCPAShortWhileLater() {
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: nil, utpAvailable: true) == Self.both)
    #expect(ConnectionPlan.make(.preferUTP, knowledge: nil, utpAvailable: true).attempts == [ConnectionPlan.utpNow, .init(kind: .tcp, delay: ConnectionPlan.patientOffset)])
  }

  @Test func whatWorkedBeforeGoesFirst() {
    let tcpWon = TransportKnowledge(worked: .tcp, until: Self.now + .seconds(150))
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: tcpWon, utpAvailable: true).attempts.map(\.kind) == [.tcp, .utp])
    let silent = TransportKnowledge(utpUnanswered: ConnectionPlan.unansweredLimit, until: Self.now + .seconds(150))
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: silent, utpAvailable: true).attempts.map(\.kind) == [.tcp])
    // Nothing answers uTP on this network: TCP first, unless the peer is known to speak it.
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: nil, utpAvailable: true, utpSeemsBlocked: true).attempts.map(\.kind) == [.tcp, .utp])
    let says = TransportKnowledge(saysUTP: true, until: Self.now + .seconds(150))
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: says, utpAvailable: true, utpSeemsBlocked: true).attempts.map(\.kind) == [.utp, .tcp])
  }

  @Test func onlyTCPNeverPlansUTP() {
    let utpWon = TransportKnowledge(worked: .utp, saysUTP: true, until: Self.now + .seconds(150))
    for knowledge in [nil, utpWon] {
      #expect(ConnectionPlan.make(.onlyTCP, knowledge: knowledge, utpAvailable: true).attempts.map(\.kind) == [.tcp])
    }
    // Where uTP can't go, such as through a proxy without UDP, TCP alone.
    #expect(ConnectionPlan.make(.tcpAndUTP, knowledge: utpWon, utpAvailable: false).attempts.map(\.kind) == [.tcp])
    #expect(ConnectionPlan.make(.onlyUTP, knowledge: nil, utpAvailable: false).attempts.isEmpty)
  }

  // MARK: The race, event by event

  @Test func theSecondStartsAtItsTime() {
    var race = ConnectionRace(plan: Self.both)
    #expect(race.begin() == [.start(0), .schedule(1, ConnectionPlan.offset)])
    #expect(race.due(1) == [.start(1)])
    #expect(race.opened(1) == [.win(1), .cancel(0)])
    #expect(race.isOver)
    #expect(race.winner == 1)
    // What comes after that changes nothing.
    #expect(race.opened(0) == [])
    #expect(race.failed(0) == [])
  }

  @Test func oneThatOpensBeforeTheOthersTimeLeavesItUnstarted() {
    var race = ConnectionRace(plan: Self.both)
    _ = race.begin()
    #expect(race.opened(0) == [.win(0)])
    #expect(race.due(1) == [])
    #expect(race.startedAttempts == [0])
  }

  @Test func oneThatFailsSoonerLetsTheNextStartAtOnce() {
    var race = ConnectionRace(plan: Self.both)
    _ = race.begin()
    #expect(race.failed(0) == [.start(1)])
    // Its timer comes later and finds it started.
    #expect(race.due(1) == [])
    #expect(race.failed(1) == [.fail])
    #expect(race.isOver)
    #expect(race.winner == nil)
  }

  @Test func aFailureWhileAnotherTriesWaitsForThatOne() {
    var race = ConnectionRace(plan: Self.both)
    _ = race.begin()
    _ = race.due(1)
    #expect(race.failed(1) == [])
    #expect(race.opened(0) == [.win(0)])
  }

  @Test func givingUpStopsWhatsTrying() {
    var race = ConnectionRace(plan: Self.both)
    _ = race.begin()
    _ = race.due(1)
    #expect(race.stop() == [.cancel(0), .cancel(1)])
    #expect(race.opened(0) == [])
  }

  @Test func anEmptyPlanFailsAtOnce() {
    var race = ConnectionRace(plan: ConnectionPlan(attempts: []))
    #expect(race.begin() == [.fail])
    #expect(race.isOver)
  }

  // MARK: The race with tasks

  @Test func theFasterKindWinsAndTheSlowerClosesItsConnection() async throws {
    let gate = RaceGate()
    let late = RaceChannel(kind: .utp)
    let outcomes = Locked<[String]>([])
    // TCP's time comes at once; uTP waits for the gate.
    let winner = try await ConnectionRacer.run(
      Self.both, sleep: { _ in },
      open: { kind in
        guard kind == .utp else { return RaceChannel(kind: .tcp) }
        await gate.wait()
        return late
      },
      observe: { kind, outcome in
        let word =
          switch outcome {
          case .won: "won"
          case .failed: "failed"
          case .stopped: "stopped"
          }
        outcomes.withLock { $0.append("\(kind.rawValue) \(word)") }
      })
    #expect(winner.kind == .tcp)
    #expect(outcomes.withLock { $0 } == ["tcp won", "utp stopped"])
    gate.open()
    try await Self.eventually { late.isClosed }
  }

  @Test func aKindThatOpensFirstKeepsTheOtherFromStarting() async throws {
    let started = Locked<[PeerChannelKind]>([])
    let winner = try await ConnectionRacer.run(
      Self.both, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
      open: { kind in
        started.withLock { $0.append(kind) }
        return RaceChannel(kind: kind)
      })
    #expect(winner.kind == .utp)
    #expect(started.withLock { $0 } == [.utp])
  }

  @Test func aKindThatFailsLetsTheOtherStartWithoutWaiting() async throws {
    // TCP's time never comes: only uTP's failure can start it.
    let winner = try await ConnectionRacer.run(
      Self.both, sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
      open: { kind in
        if kind == .utp { throw ChannelError.timedOut }
        return RaceChannel(kind: .tcp)
      })
    #expect(winner.kind == .tcp)
  }

  @Test func whenBothFailTCPsReasonIsTheOneThatsTold() async throws {
    do {
      _ = try await ConnectionRacer.run(
        Self.both, sleep: { _ in },
        open: { kind in throw kind == .tcp ? ChannelError.refused("no") : ChannelError.timedOut })
      Issue.record("The race should have failed")
    } catch let error as ChannelError {
      guard case .refused = error else {
        Issue.record("Not TCP's reason: \(error)")
        return
      }
    }
  }

  @Test func onlyUTPWithoutAWayForUTPFailsAtOnce() async throws {
    await #expect(throws: NetworkRefusal.self) {
      _ = try await ConnectionRacer.run(ConnectionPlan(attempts: []), open: { kind in RaceChannel(kind: kind) })
    }
  }

  // MARK: What's remembered

  @Test func theBookRemembersForAWhile() {
    let time = Locked(ContinuousClock.now)
    let book = TransportBook(clock: { time.withLock { $0 } })
    let address = PeerAddress(host: "198.51.100.4", port: 6881)
    book.worked(.tcp, for: address)
    #expect(book.knowledge(of: address)?.worked == .tcp)
    book.unanswered(address)
    book.unanswered(address)
    #expect(book.knowledge(of: address)?.utpUnanswered == 2)
    book.worked(.utp, for: address)
    #expect(book.knowledge(of: address)?.utpUnanswered == 0)
    #expect(book.knowledge(of: address)?.saysUTP == true)
    time.withLock { $0 = $0 + TransportBook.lifetime + .seconds(1) }
    #expect(book.knowledge(of: address) == nil)
  }

  @Test func silenceEverywhereUntilTheNetworkChanges() {
    let book = TransportBook()
    for index in 0..<TransportBook.blockedAfter { book.unanswered(PeerAddress(host: "198.51.100.\(index + 1)", port: 6881)) }
    #expect(book.seemsBlocked)
    book.networkChanged()
    #expect(!book.seemsBlocked)
    #expect(book.knowledge(of: PeerAddress(host: "198.51.100.1", port: 6881))?.utpUnanswered == 0)
  }

  @Test func theBookStaysWithinItsSize() {
    let book = TransportBook()
    for index in 0..<(TransportBook.capacity + 100) {
      book.saysUTP(PeerAddress(host: "10.\(index / 65536 % 256).\(index / 256 % 256).\(index % 256)", port: 6881))
    }
    let last = TransportBook.capacity + 99
    #expect(book.knowledge(of: PeerAddress(host: "10.\(last / 65536 % 256).\(last / 256 % 256).\(last % 256)", port: 6881)) != nil)
    #expect(book.knowledge(of: PeerAddress(host: "10.0.0.0", port: 6881)) == nil)
  }

  // MARK: Connected both ways

  @Test func bothSidesKeepTheSameConnection() {
    let a = Data(repeating: 1, count: 20)
    let b = Data(repeating: 2, count: 20)
    // X: A connected to B. Y: B connected to A. Each side may hear of either one first.
    for xFirstAtA in [true, false] {
      for xFirstAtB in [true, false] {
        // At A, X goes out and Y comes in.
        let atA = TwinRule.keep(existingIsIncoming: !xFirstAtA, newIsIncoming: xFirstAtA, ours: a, theirs: b)
        let keptAtA = (atA == .existing) == xFirstAtA ? "X" : "Y"
        // At B, X comes in and Y goes out.
        let atB = TwinRule.keep(existingIsIncoming: xFirstAtB, newIsIncoming: !xFirstAtB, ours: b, theirs: a)
        let keptAtB = (atB == .existing) == xFirstAtB ? "X" : "Y"
        #expect(keptAtA == keptAtB)
        // The one opened by the side with the smaller peer ID.
        #expect(keptAtA == "X")
      }
    }
  }

  @Test func twoConnectionsTheSameWayKeepTheOlderUnlessItWentSilent() {
    let a = Data(repeating: 1, count: 20)
    let b = Data(repeating: 2, count: 20)
    #expect(TwinRule.keep(existingIsIncoming: true, newIsIncoming: true, ours: a, theirs: b) == .existing)
    #expect(TwinRule.keep(existingIsIncoming: false, newIsIncoming: false, ours: b, theirs: a) == .existing)
    #expect(TwinRule.keep(existingIsIncoming: true, newIsIncoming: true, ours: a, theirs: b, existingSilentFor: .seconds(120)) == .new)
    // Someone with this side's own ID gets nothing new.
    #expect(TwinRule.keep(existingIsIncoming: false, newIsIncoming: true, ours: a, theirs: a) == .existing)
  }

  // MARK: TCP beside uTP

  @Test func tcpIsHeldToItsShareWhileUTPWaitsAtItsTarget() throws {
    var rule = MixedModeRule()
    let full = MixedModeRule.Load(tcpRate: 900_000, utpRate: 100_000, tcpPeers: 1, utpPeers: 3, utpSending: 3, utpAtTarget: 2)
    // One full second isn't enough.
    #expect(rule.next(full) == nil)
    // One peer in four: a quarter of the megabyte a second that the line carries.
    let second = rule.next(full)
    let limit = try #require(second)
    #expect(abs(limit - 250_000) < 1)
  }

  @Test func tcpAlwaysKeepsALittle() throws {
    var rule = MixedModeRule()
    let full = MixedModeRule.Load(tcpRate: 500_000, utpRate: 500_000, tcpPeers: 1, utpPeers: 99, utpSending: 99, utpAtTarget: 99)
    _ = rule.next(full)
    let second = rule.next(full)
    let limit = try #require(second)
    #expect(abs(limit - 1_000_000 * MixedModeRule.floorShare) < 1)
  }

  @Test func theLimitFallsByHalfAtMostAndGoesOnceThereIsRoom() throws {
    var rule = MixedModeRule()
    let full = MixedModeRule.Load(tcpRate: 900_000, utpRate: 100_000, tcpPeers: 1, utpPeers: 3, utpSending: 3, utpAtTarget: 1)
    _ = rule.next(full)
    let second = rule.next(full)
    var limit = try #require(second)
    // The line carries much less all at once: the limit comes down by half, not to the new share.
    let quiet = MixedModeRule.Load(tcpRate: 20_000, utpRate: 20_000, tcpPeers: 1, utpPeers: 3, utpSending: 3, utpAtTarget: 1)
    #expect(rule.next(quiet) == limit / 2)
    limit /= 2
    let roomy = MixedModeRule.Load(tcpRate: 125_000, utpRate: 400_000, tcpPeers: 1, utpPeers: 3, utpSending: 3, utpAtTarget: 0)
    for _ in 1..<MixedModeRule.releaseAfter { #expect(rule.next(roomy) == limit) }
    var seconds = 0
    while let raised = rule.next(roomy) {
      #expect(raised > limit)
      limit = raised
      seconds += 1
      if seconds > 20 {
        Issue.record("The limit never went")
        return
      }
    }
  }

  @Test func nothingIsHeldBackWithoutBothKinds() {
    var rule = MixedModeRule()
    let onlyUTP = MixedModeRule.Load(tcpRate: 0, utpRate: 1_000_000, tcpPeers: 0, utpPeers: 5, utpSending: 5, utpAtTarget: 5)
    for _ in 0..<5 { #expect(rule.next(onlyUTP) == nil) }
    // The line has room: uTP doesn't wait at its target.
    let room = MixedModeRule.Load(tcpRate: 900_000, utpRate: 100_000, tcpPeers: 1, utpPeers: 3, utpSending: 3, utpAtTarget: 0)
    for _ in 0..<5 { #expect(rule.next(room) == nil) }
  }

  // MARK: Peer exchange

  @Test func peerExchangeCarriesTheFlags() throws {
    let a = PeerAddress(host: "198.51.100.1", port: 6881)
    let b = PeerAddress(host: "2001:db8::1", port: 51413)
    let c = PeerAddress(host: "198.51.100.2", port: 6882)
    let message = PEXMessage(added: [a, b, c], dropped: [], flags: [a: PEXMessage.utp | PEXMessage.reachable, b: PEXMessage.utp])
    let read = try PEXMessage(payload: message.encoded())
    #expect(Set(read.added) == [a, b, c])
    #expect(read.flags == [a: PEXMessage.utp | PEXMessage.reachable, b: PEXMessage.utp])
    // Without flags, nothing is claimed.
    #expect(try PEXMessage(payload: PEXMessage(added: [a], dropped: []).encoded()).flags.isEmpty)
  }

  @Test func damagedFlagsClaimNothingElse() throws {
    let a = PeerAddress(host: "198.51.100.1", port: 6881)
    let c = PeerAddress(host: "198.51.100.2", port: 6882)
    let compactA = try #require(a.compact)
    let compactC = try #require(c.compact)
    // Fewer flags than peers, flags for peers that aren't there, and flags that aren't a string.
    let payload = Bencode.encode([
      "added": .bytes(compactA + compactC), "added.f": .bytes(Data([PEXMessage.utp])),
      "added6.f": .bytes(Data(repeating: 0xFF, count: 40)), "dropped.f": .int(7),
    ])
    let read = try PEXMessage(payload: payload)
    #expect(read.added == [a, c])
    #expect(read.flags == [a: PEXMessage.utp])
  }
}

/// Whole transfers between two sessions on this computer, over uTP, and none over it with "Only TCP".
@Suite("uTP between sessions", .serialized, .timeLimit(.minutes(5)))
struct UTPSessionTests {
  static func session(
    _ workspace: LoopbackTransferTests.Workspace, _ name: String, directory: URL, encryption: EncryptionMode, mode: PeerTransportSettings.Mode
  ) -> TorrentSession {
    var configuration = SessionConfiguration(downloadDirectory: directory)
    configuration.listenPort = UInt16.random(in: 40000...60000)
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.encryption = encryption
    configuration.transports = PeerTransportSettings(mode: mode)
    return TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "\(name).sqlite"))
  }

  /// Waits until the transfer is complete, and notes every kind of connection its peers had on the way.
  static func waitForCompletion(_ session: TorrentSession, id: TorrentID, seen: inout Set<PeerChannelKind>) async throws {
    let deadline = ContinuousClock.now + .seconds(150)
    while ContinuousClock.now < deadline {
      if let details = await session.details(for: id) {
        for peer in details.peers { seen.insert(peer.transport) }
        if details.snapshot.isComplete, details.snapshot.activity == .seeding { return }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    Issue.record("Transfer did not complete in time")
  }

  @Test(arguments: [EncryptionMode.disabled, .require])
  func transfersOverUTP(encryption: EncryptionMode) async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    var options = TorrentCreator.Options()
    options.pieceLength = 32 * 1024
    let torrent = try TorrentCreator().create(from: content, options: options)
    // Neither may connect by TCP, so whatever arrives came by uTP.
    let seeder = Self.session(workspace, "seed", directory: workspace.seedDirectory, encryption: encryption, mode: .onlyUTP)
    let leecher = Self.session(workspace, "leech", directory: workspace.leechDirectory, encryption: encryption, mode: .onlyUTP)
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    await seeder.start()
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    _ = try await leecher.add(torrentFile: torrent)
    let seederAddress = PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort)
    await leecher.addPeer(id, address: seederAddress)
    var seen: Set<PeerChannelKind> = []
    try await Self.waitForCompletion(leecher, id: id, seen: &seen)
    try LoopbackTransferTests.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))
    #expect(seen.isSubset(of: [.utp]))
    let details = try #require(await leecher.details(for: id))
    #expect(details.hashFailures == 0)
    // The race that opened it was won by uTP, and the seeder took a uTP connection.
    let leecherNetwork = await leecher.network
    #expect(leecherNetwork.transports.book.knowledge(of: seederAddress)?.worked == .utp)
    let seederNetwork = await seeder.network
    #expect(seederNetwork.factory.recorder.signals.datagrams.utp > 0)
    await seeder.shutdown()
    await leecher.shutdown()
  }

  @Test func onlyTCPNeverMakesUTP() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let content = try workspace.makeContent()
    let torrent = try TorrentCreator().create(from: content, options: TorrentCreator.Options())
    // The seeder would take uTP; the leecher mustn't make any.
    let seeder = Self.session(workspace, "seed", directory: workspace.seedDirectory, encryption: .prefer, mode: .tcpAndUTP)
    let leecher = Self.session(workspace, "leech", directory: workspace.leechDirectory, encryption: .prefer, mode: .onlyTCP)
    defer { Task { await seeder.shutdown() } }
    defer { Task { await leecher.shutdown() } }
    await seeder.start()
    await leecher.start()
    let id = try await seeder.add(torrentFile: torrent)
    try await LoopbackTransferTests.waitForCompletion(seeder, id: id)
    _ = try await leecher.add(torrentFile: torrent)
    await leecher.addPeer(id, address: PeerAddress(host: "127.0.0.1", port: await seeder.listeningPort))
    var seen: Set<PeerChannelKind> = []
    try await Self.waitForCompletion(leecher, id: id, seen: &seen)
    try LoopbackTransferTests.assertIdentical(content, workspace.leechDirectory.appending(path: "Holiday Album"))
    #expect(!seen.contains(.utp))
    let seederNetwork = await seeder.network
    #expect(seederNetwork.factory.recorder.signals.datagrams.utp == 0)
    #expect(!seederNetwork.factory.recorder.signals.lastContact.keys.contains { $0.way == .utp })
    await seeder.shutdown()
    await leecher.shutdown()
  }

  @Test func onlyTCPAnswersNobodysUTP() async throws {
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    let session = Self.session(workspace, "only-tcp", directory: workspace.seedDirectory, encryption: .prefer, mode: .onlyTCP)
    defer { Task { await session.shutdown() } }
    await session.start()
    let port = await session.listeningPort
    // A uTP opener of its own, on a socket of the system's choice.
    let socket = try UDPMultiplexer(port: 0, family: .ipv4, factory: NetworkFactory.standalone)
    defer { socket.close() }
    let manager = UTPManager()
    defer { manager.close() }
    manager.use(socket, for: .ipv4)
    let channel = try manager.channel(to: PeerAddress(host: "127.0.0.1", port: port), isPrivate: nil)
    await #expect(throws: ChannelError.self) { try await channel.open(timeout: .seconds(2)) }
    manager.close()
    socket.close()
    await session.shutdown()
  }
}
