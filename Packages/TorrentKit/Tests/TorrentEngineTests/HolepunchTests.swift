import Foundation
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// A home router in front of one end of a simulated line: what's sent goes out as it is, and what comes in only gets
/// through from an address and port that this end sent to before, as routers keep a door open for answers. Nothing is
/// forwarded.
final class ClosedRouter: UTPLink, @unchecked Sendable {
  let end: SimulatedEnd
  private let opened = Mutex<Set<PeerAddress>>([])
  private let droppedCount = Mutex(0)

  init(_ end: SimulatedEnd) { self.end = end }

  var family: AddressFamily { end.family }
  var route: NetworkDecision.Route { end.route }
  func carries(_ route: NetworkDecision.Route) -> Bool { end.carries(route) }

  func sendUTP(_ data: Data, to address: PeerAddress, isPrivate: Bool?) -> DatagramOutcome {
    opened.withLock { _ = $0.insert(address) }
    return end.sendUTP(data, to: address, isPrivate: isPrivate)
  }

  func registerUTP(connectionID: UInt16, from peer: PeerAddress, _ handler: @escaping @Sendable (Data) -> Void) -> Bool {
    end.registerUTP(connectionID: connectionID, from: peer) { [weak self] data in
      guard let self, self.lets(peer) else { return }
      handler(data)
    }
  }

  func unregisterUTP(connectionID: UInt16, from peer: PeerAddress) { end.unregisterUTP(connectionID: connectionID, from: peer) }

  func acceptUTP(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) {
    guard let handler else { return end.acceptUTP(nil) }
    end.acceptUTP { [weak self] data, sender in
      guard let self, self.lets(sender) else { return }
      handler(data, sender)
    }
  }

  /// Datagrams that came without an open door, and were dropped.
  var dropped: Int { droppedCount.withLock { $0 } }

  private func lets(_ sender: PeerAddress) -> Bool {
    guard opened.withLock({ $0.contains(sender) }) else {
      droppedCount.withLock { $0 += 1 }
      return false
    }
    return true
  }
}

/// Peer wire messages over a uTP connection of a simulated line, read as they arrive.
final class LineWire {
  let channel: UTPChannel
  private var buffer = Data()

  init(_ channel: UTPChannel) { self.channel = channel }

  func send(_ message: PeerMessage) { channel.enqueue(message.encoded()) { _ in } }

  /// The messages that arrived whole since the last call.
  func messages() -> [PeerMessage] {
    buffer.append(channel.available(upTo: 1 << 16))
    var messages: [PeerMessage] = []
    while buffer.count >= 4 {
      let length = Int(buffer.uint32BE(at: 0))
      guard buffer.count >= 4 + length else { break }
      let body = buffer.subdata(in: buffer.startIndex + 4..<buffer.startIndex + 4 + length)
      buffer.removeFirst(4 + length)
      if let message = try? PeerMessage.decode(body) { messages.append(message) }
    }
    return messages
  }
}

/// BEP 55: the message format, read strictly; who's introduced to whom; the limits; what's never done; and two closed
/// networks that meet with a third's help, on a simulated line.
@Suite("Holepunching", .timeLimit(.minutes(2)))
struct HolepunchTests {
  // On the internet, from the ranges for documentation.
  let a = PeerAddress(host: "198.51.100.10", port: 6881)
  let b = PeerAddress(host: "203.0.113.20", port: 6881)
  let relay = PeerAddress(host: "192.0.2.30", port: 6881)

  // MARK: The message

  @Test func writesAndReadsTheMessagesOfBEP55() throws {
    let rendezvous = try #require(HolepunchMessage.rendezvous(PeerAddress(host: "1.2.3.4", port: 0x1AE1)))
    #expect(rendezvous.encoded() == Data([0, 0, 1, 2, 3, 4, 0x1A, 0xE1, 0, 0, 0, 0]))
    #expect(try HolepunchMessage(payload: rendezvous.encoded()) == rendezvous)

    let six = try #require(HolepunchMessage.connect(PeerAddress(host: "2001:db8::1", port: 6881)))
    let bytes = [UInt8](six.encoded())
    #expect(bytes.count == 24)
    #expect(Array(bytes[0..<4]) == [1, 1, 0x20, 0x01] && bytes[17] == 1)
    #expect(Array(bytes[18...]) == [0x1A, 0xE1, 0, 0, 0, 0])
    #expect(try HolepunchMessage(payload: six.encoded()).endpoint == PeerAddress(host: "2001:db8::1", port: 6881))

    // libtorrent leaves the code out of rendezvous and connect.
    let short = try HolepunchMessage(payload: Data([1, 0, 9, 8, 7, 6, 0x1A, 0xE1]))
    #expect(short.kind == .connect && short.endpoint == PeerAddress(host: "9.8.7.6", port: 6881) && short.code == 0)

    let refusal = try HolepunchMessage(payload: Data([2, 0, 1, 2, 3, 4, 0, 80, 0, 0, 0, 3]))
    #expect(refusal.kind == .error && refusal.refusal == .noSupport)
    let unknown = try HolepunchMessage(payload: Data([2, 0, 1, 2, 3, 4, 0, 80, 0, 0, 0, 9]))
    #expect(unknown.refusal == nil && unknown.code == 9)
  }

  /// An error repeats the address of its rendezvous as it came, even an IPv4 address written as IPv6.
  @Test func answersInTheFormItWasAsked() throws {
    let mapped = Data([0, 1]) + Data(repeating: 0, count: 10) + Data([0xFF, 0xFF, 9, 8, 7, 6, 0x1A, 0xE1])
    let asked = try HolepunchMessage(payload: mapped)
    #expect(asked.kind == .rendezvous && asked.endpoint == PeerAddress(host: "9.8.7.6", port: 6881))
    #expect(asked.refused(.notConnected).encoded() == Data([2]) + mapped.dropFirst() + Data([0, 0, 0, 2]))
    #expect(asked.connectToSame.encoded() == Data([1]) + mapped.dropFirst() + Data([0, 0, 0, 0]))
    // An address that isn't written in numbers can't be named at all.
    #expect(HolepunchMessage.rendezvous(PeerAddress(host: "tracker.example", port: 6881)) == nil)
  }

  /// Payloads that are no message. Their type is stated, because the compiler can't work it out in time from so many values.
  static let damagedMessages: [Data] = [
    Data(), Data([0]), Data([3, 0, 1, 2, 3, 4, 0, 1, 0, 0, 0, 0]), Data([0, 2, 1, 2, 3, 4, 0, 1, 0, 0, 0, 0]), Data([0, 0, 1, 2, 3]),
    Data([0, 0, 1, 2, 3, 4, 0]), Data([0, 0, 1, 2, 3, 4, 0, 1, 0]), Data([0, 0, 1, 2, 3, 4, 0, 1, 0, 0, 0, 0, 0]),
    Data([2, 0, 1, 2, 3, 4, 0, 1]), Data([0, 1] + [UInt8](repeating: 0, count: 15)), Data([0, 1] + [UInt8](repeating: 1, count: 23)),
    Data(repeating: 0, count: 1 << 20),
  ]

  @Test(arguments: HolepunchTests.damagedMessages)
  func refusesDamagedMessages(_ payload: Data) {
    #expect(throws: (any Error).self) { try HolepunchMessage(payload: payload) }
  }

  /// Whatever a peer sends is read without trouble, and what's read is written as BEP 55 writes it.
  @Test func readsAnythingWithoutTrouble() throws {
    var random = UTPRandom(seed: 0xB55)
    var read = 0
    for _ in 0..<5_000 {
      var bytes = (0..<Int(random.next() % 30)).map { _ in UInt8(truncatingIfNeeded: random.next()) }
      if bytes.count >= 2 {
        bytes[0] %= 4
        bytes[1] %= 3
      }
      guard let message = try? HolepunchMessage(payload: Data(bytes)) else { continue }
      read += 1
      #expect(try HolepunchMessage(payload: message.encoded()) == message)
      #expect(message.address.count == (message.address.first == 1 ? 19 : 7) && message.encoded().count == 1 + message.address.count + 4)
    }
    #expect(read > 0)
  }

  @Test func saysItSpeaksItOnlyWhenItDoes() throws {
    let with = ExtensionHandshake.ours(metadataSize: nil, listenPort: 6881, pexEnabled: true, uploadOnly: false, holepunch: true)
    #expect(try ExtensionHandshake(payload: with.encoded()).messageIDs[HolepunchMessage.name] == ExtensionHandshake.ourHolepunchID)
    let without = ExtensionHandshake.ours(metadataSize: nil, listenPort: 6881, pexEnabled: true, uploadOnly: false)
    #expect(try ExtensionHandshake(payload: without.encoded()).messageIDs[HolepunchMessage.name] == nil)
    let ids = [
      ExtensionHandshake.ourMetadataID, ExtensionHandshake.ourPEXID, ExtensionHandshake.ourDontHaveID, ExtensionHandshake.ourUploadOnlyID,
      ExtensionHandshake.ourHolepunchID,
    ]
    #expect(Set(ids).count == ids.count)
  }

  // MARK: Who's introduced

  @Test func passesOnOnlyAddressesTheOtherSideCanReach() {
    let internet = PeerAddress(host: "203.0.113.5", port: 6881)
    let home = PeerAddress(host: "192.168.1.20", port: 6881)
    #expect(HolepunchScope.allows(internet, from: home))
    #expect(HolepunchScope.allows(internet, from: internet))
    // A stranger on the internet can't send Swirl into a home network.
    #expect(!HolepunchScope.allows(home, from: internet))
    #expect(!HolepunchScope.allows(PeerAddress(host: "100.64.1.1", port: 6881), from: internet))
    #expect(!HolepunchScope.allows(PeerAddress(host: "fd00::7", port: 6881), from: internet))
    // On a private network of their own, as in the compatibility tests, both sides are on one.
    #expect(HolepunchScope.allows(PeerAddress(host: "10.66.0.42", port: 6881), from: home))
    #expect(HolepunchScope.allows(PeerAddress(host: "fd00::7", port: 6881), from: PeerAddress(host: "fd00::8", port: 6881)))
    #expect(HolepunchScope.allows(PeerAddress(host: "2001:db8::7", port: 6881), from: internet))
    for host in ["127.0.0.1", "169.254.3.4", "0.0.0.0", "::1", "fe80::1", "fe80::1%en0", "224.0.0.1", "ff02::1", "::"] {
      #expect(!HolepunchScope.allows(PeerAddress(host: host, port: 6881), from: home), "\(host)")
    }
    #expect(!HolepunchScope.allows(PeerAddress(host: "203.0.113.5", port: 0), from: internet))
  }

  @Test func introducesOnlyPeersThatAreConnectedAndSpeakIt() throws {
    let asker = HolepunchPeer(key: 1, address: a, connectable: a, speaksHolepunch: true, isUTP: true)
    // Connected here by TCP from a port of its system's choice; it listens at `b`.
    let target = HolepunchPeer(key: 2, address: PeerAddress(host: b.host, port: 50_000), connectable: b, speaksHolepunch: true, isUTP: false)
    let silent = HolepunchPeer(key: 3, address: PeerAddress(host: "198.51.100.77", port: 6881), connectable: nil, speaksHolepunch: false, isUTP: false)
    let peers = [asker, target, silent]
    let own: Set<String> = [relay.host]
    func decide(_ endpoint: PeerAddress, from who: HolepunchPeer) throws -> (HolepunchMessage, HolepunchRelay.Decision) {
      let message = try #require(HolepunchMessage.rendezvous(endpoint))
      return (message, HolepunchRelay.decide(message, from: who, peers: peers, ownHosts: own))
    }

    // Each is told where the other is: the asker the address it asked for, the target where the asker's uTP comes from.
    let (asked, decision) = try decide(b, from: asker)
    let toA = try #require(HolepunchMessage.connect(a))
    #expect(decision == .introduce(asker: asked.connectToSame, target: 2, toTarget: toA))
    if case .introduce(let toAsker, _, _) = decision { #expect(toAsker.kind == .connect && toAsker.endpoint == b) }
    // The address its connection comes from counts as well.
    if case .introduce = try decide(target.address, from: asker).1 {} else { Issue.record("not introduced by its connection's address") }

    for (endpoint, refusal) in [
      (PeerAddress(host: "203.0.113.99", port: 6881), HolepunchMessage.Refusal.notConnected),
      (silent.address, .noSupport),
      (relay, .noSelf),
      (PeerAddress(host: relay.host, port: 7000), .noSelf),
      (a, .noSelf),
      (PeerAddress(host: "203.0.113.99", port: 0), .noSuchPeer),
      (PeerAddress(host: "127.0.0.1", port: 6881), .noSuchPeer),
      (PeerAddress(host: "192.168.1.1", port: 80), .noSuchPeer),
    ] {
      let (message, decision) = try decide(endpoint, from: asker)
      #expect(decision == .refuse(message.refused(refusal)), "\(endpoint)")
    }

    // One that didn't say it speaks it hears nothing, and neither does one that sends something else.
    #expect(try decide(b, from: HolepunchPeer(key: 1, address: a, connectable: a, speaksHolepunch: false, isUTP: true)).1 == .ignore)
    let connect = try #require(HolepunchMessage.connect(b))
    #expect(HolepunchRelay.decide(connect, from: asker, peers: peers, ownHosts: own) == .ignore)
    // An asker in a home network can't be met from the internet, and no code says so.
    let home = HolepunchPeer(key: 4, address: PeerAddress(host: "192.168.1.5", port: 6881), connectable: nil, speaksHolepunch: true, isUTP: true)
    let message = try #require(HolepunchMessage.rendezvous(b))
    #expect(HolepunchRelay.decide(message, from: home, peers: peers + [home], ownHosts: own) == .ignore)
    // An asker connected by TCP is met where it listens.
    let tcp = HolepunchPeer(
      key: 5, address: PeerAddress(host: "198.51.100.11", port: 40_000), connectable: PeerAddress(host: "198.51.100.11", port: 6881),
      speaksHolepunch: true, isUTP: false)
    let toListener = try #require(HolepunchMessage.connect(PeerAddress(host: "198.51.100.11", port: 6881)))
    let expected = HolepunchRelay.Decision.introduce(asker: message.connectToSame, target: 2, toTarget: toListener)
    #expect(HolepunchRelay.decide(message, from: tcp, peers: peers + [tcp], ownHosts: own) == expected)
  }

  /// Never for private torrents, never through a proxy, and never to this device or a home network at a stranger's word.
  @Test func refusesWhatMustNotBeDone() {
    let internet = PeerAddress(host: "203.0.113.5", port: 6881)
    var conditions = HolepunchConditions(isPrivate: false, usesUTP: true, way: .direct, socketCarries: true, ownHosts: [a.host])
    #expect(conditions.speaks && conditions.allows(internet, from: relay))
    #expect(!conditions.allows(PeerAddress(host: a.host, port: 7000), from: relay))
    #expect(!conditions.allows(PeerAddress(host: "192.168.1.1", port: 80), from: relay))
    // Through the VPN it goes the VPN's way.
    conditions.way = .bound(NetworkInterface(name: "utun4", index: 21, kind: .other))
    #expect(conditions.speaks && conditions.allows(internet, from: relay))
    conditions.way = .proxied(UnusedProxy())
    #expect(!conditions.speaks && !conditions.allows(internet, from: relay))
    conditions.way = .wait
    #expect(!conditions.speaks)
    conditions.way = .refused("Off")
    #expect(!conditions.speaks)
    conditions.way = .direct
    conditions.isPrivate = true
    #expect(!conditions.speaks && !conditions.allows(internet, from: relay))
    conditions.isPrivate = false
    conditions.usesUTP = false
    #expect(!conditions.speaks)
    conditions.usesUTP = true
    conditions.socketCarries = false
    #expect(conditions.speaks && !conditions.allows(internet, from: relay))
  }

  // MARK: Limits

  @Test func letsAFewAskAtOnceAndThenOnceInAWhile() {
    let start = ContinuousClock.now
    var bucket = HolepunchBucket(burst: 3, every: .seconds(10))
    var taken = (0..<5).filter { _ in bucket.take(at: start) }.count
    #expect(taken == 3)
    let early = bucket.take(at: start + .seconds(5))
    let due = bucket.take(at: start + .seconds(10))
    let soon = bucket.take(at: start + .seconds(11))
    #expect(!early && due && !soon)
    // A clock that goes back gives nothing back, and a long pause fills it to its burst and no more.
    let back = bucket.take(at: start)
    taken = (0..<10).filter { _ in bucket.take(at: start + .seconds(3600)) }.count
    #expect(!back && taken == 3)

    // Each peer has its own, which goes with its connection.
    var state = ControllerHolepunch()
    let rendezvous = (0..<10).filter { _ in state.takeRendezvous(from: 7, at: start) }.count
    let connects = (0..<10).filter { _ in state.takeConnect(from: 7, at: start) }.count
    let other = state.takeRendezvous(from: 8, at: start)
    let later = state.takeRendezvous(from: 7, at: start + .seconds(10))
    #expect(rendezvous == 4 && connects == 4 && other && later)
    state.lost(7)
    #expect(state.limits[7] == nil)
  }

  @Test func limitsWhatAllTransfersDoTogether() {
    let now = Locked(ContinuousClock.now)
    let gate = HolepunchGate(clock: { now.withLock { $0 } })
    let introduced = (0..<40).filter { _ in gate.mayIntroduce() }.count
    // Punches that nobody here asked for start a few at a time, and only so many run at once.
    let started = (0..<20).filter { _ in gate.begin(asked: false) }.count
    let answer = gate.begin(asked: true)
    let ask = gate.mayAsk()
    #expect(introduced == 16 && started == HolepunchGate.runningLimit && !answer && !ask)
    gate.finished(connected: true)
    let freed = gate.begin(asked: true)
    gate.release()
    gate.finished(connected: false)
    #expect(freed && gate.running == HolepunchGate.runningLimit - 2)
    #expect(gate.counts.connected == 1 && gate.counts.failed == 1 && gate.counts.introduced == 16)
    // Time gives back what may start.
    now.withLock { $0 += .seconds(60) }
    let asksAgain = gate.mayAsk()
    let introducesAgain = gate.mayIntroduce()
    #expect(asksAgain && introducesAgain)
  }

  @Test func asksThePeerThatPassedTheTargetOn() {
    let now = ContinuousClock.now
    var state = ControllerHolepunch()
    // A peer that can't introduce leaves nothing to keep, and neither does one that passes on a peer that doesn't speak it.
    state.learn(added: [b], dropped: [], flags: [b: PEXMessage.holepunch], from: 1, introduces: false, at: now)
    #expect(state.hints[b] == nil)
    state.learn(added: [b], dropped: [], flags: [b: PEXMessage.utp], from: 2, introduces: true, at: now)
    #expect(state.hints[b] == nil)
    state.learn(added: [b], dropped: [], flags: [b: PEXMessage.holepunch | PEXMessage.utp], from: 2, introduces: true, at: now)
    state.learn(added: [b], dropped: [], flags: [:], from: 3, introduces: true, at: now + .seconds(1))
    #expect(state.hints[b]?.flags == PEXMessage.holepunch | PEXMessage.utp)
    let peers: [PeerKey: HolepunchPeer] = [
      2: HolepunchPeer(key: 2, address: relay, connectable: relay, speaksHolepunch: true, isUTP: true),
      3: HolepunchPeer(key: 3, address: PeerAddress(host: "192.0.2.31", port: 6881), connectable: nil, speaksHolepunch: true, isUTP: false),
    ]
    // The one that passed it on last.
    #expect(state.relay(for: b, among: peers) == 3)
    #expect(state.mayAsk(about: b, at: now))
    state.sent(b, to: 3, at: now)
    #expect(!state.mayAsk(about: b, at: now))
    // A refusal from another peer than the one asked changes nothing.
    state.refused(b, by: 2, .noSupport, at: now)
    #expect(state.asked[b] != nil && state.hints[b] != nil)
    // Not connected after all: the other may be asked at the next failure.
    state.refused(b, by: 3, .notConnected, at: now)
    #expect(state.relay(for: b, among: peers) == 2)
    #expect(state.mayAsk(about: b, at: now))
    state.sent(b, to: 2, at: now)
    // An answer that doesn't come is over after a while, and the address rests.
    state.expire(at: now + ControllerHolepunch.answerTime)
    #expect(state.asked[b] == nil)
    #expect(!state.mayAsk(about: b, at: now + .seconds(60)))
    #expect(state.mayAsk(about: b, at: now + ControllerHolepunch.askAgainAfter))
    // One that doesn't speak it rests much longer.
    state.sent(b, to: 2, at: now)
    state.refused(b, by: 2, .noSupport, at: now)
    #expect(state.hints[b] == nil)
    #expect(!state.mayAsk(about: b, at: now + ControllerHolepunch.askAgainAfter))
    // Dropped by the relay, or its connection ended: it introduces nobody anymore.
    state.learn(added: [b], dropped: [], flags: [b: PEXMessage.holepunch], from: 2, introduces: true, at: now)
    state.learn(added: [a], dropped: [], flags: [a: PEXMessage.holepunch], from: 2, introduces: true, at: now)
    state.learn(added: [], dropped: [b], flags: [:], from: 2, introduces: true, at: now)
    #expect(state.hints[b] == nil && state.hints[a] != nil)
    state.lost(2)
    #expect(state.hints.isEmpty)
  }

  @Test func keepsWhatItLearnsWithinBounds() {
    let now = ContinuousClock.now
    var state = ControllerHolepunch()
    let many = (0..<(ControllerHolepunch.hintLimit + 500)).map { PeerAddress(host: "198.51.\($0 / 250).\($0 % 250 + 1)", port: 6881) }
    for (index, address) in many.enumerated() {
      state.learn(added: [address], dropped: [], flags: [address: PEXMessage.holepunch], from: PeerKey(index % 9), introduces: true, at: now)
    }
    #expect(state.hints.count <= ControllerHolepunch.hintLimit)
    for key in 0..<9 { state.learn(added: [b], dropped: [], flags: [b: PEXMessage.holepunch], from: PeerKey(key), introduces: true, at: now + .seconds(Int64(key))) }
    #expect(state.hints[b]?.relays.count == ControllerHolepunch.relaysPerHint)
    #expect(state.hints[b]?.relays[8] != nil && state.hints[b]?.relays[0] == nil)
  }

  // MARK: On a line

  private func manager(_ line: SimulatedLine, at address: PeerAddress, seed: UInt64, closed: Bool) -> (UTPManager, ClosedRouter?) {
    var options = UTPManager.Options()
    options.clock = line.clock
    options.runsTimer = false
    options.seed = seed
    let manager = UTPManager(options: options)
    guard closed else {
      manager.use(line.end(address), for: address.family)
      return (manager, nil)
    }
    let router = ClosedRouter(line.end(address))
    manager.use(router, for: address.family)
    return (manager, router)
  }

  private var greeting: PeerMessage {
    .extended(id: 0, payload: ExtensionHandshake.ours(metadataSize: nil, listenPort: 6881, pexEnabled: true, uploadOnly: false, holepunch: true).encoded())
  }

  /// Two peers behind closed routers: neither reaches the other, until the relay, which both reach, introduces them. Then
  /// both send their `syn` at once, the first of them is lost to the router that hadn't seen its own go out yet, and the
  /// later ones get through both ways.
  @Test func twoClosedNetworksMeetWithAThirdsHelp() throws {
    let line = SimulatedLine(seed: 55)
    line.standard = LineConditions(delay: 20_000...20_000)
    let (ma, _) = manager(line, at: a, seed: 1, closed: true)
    let (mb, routerB) = manager(line, at: b, seed: 2, closed: true)
    let (mr, _) = manager(line, at: relay, seed: 3, closed: false)
    let closedB = try #require(routerB)
    let managers = [ma, mb, mr]
    let atRelay = Locked<[UTPChannel]>([]), atA = Locked<[UTPChannel]>([]), atB = Locked<[UTPChannel]>([])
    mr.accept { channel in atRelay.withLock { $0.append(channel) } }
    ma.accept { channel in atA.withLock { $0.append(channel) } }
    mb.accept { channel in atB.withLock { $0.append(channel) } }

    // Both reach the relay, which is on the internet, and say that they speak ut_holepunch.
    let aToRelay = try ma.channel(to: relay, isPrivate: false), bToRelay = try mb.channel(to: relay, isPrivate: false)
    aToRelay.connect(timeout: .seconds(10))
    bToRelay.connect(timeout: .seconds(10))
    let wireA = LineWire(aToRelay), wireB = LineWire(bToRelay)
    var relayWires: [PeerAddress: LineWire] = [:]
    var speaks: [PeerAddress: Bool] = [:]
    var greeted = false
    let joined = line.run(managers, for: 10_000_000) {
      if !greeted, aToRelay.phase == .open, bToRelay.phase == .open {
        wireA.send(greeting)
        wireB.send(greeting)
        greeted = true
      }
      for channel in atRelay.withLock({ $0 }) where relayWires[channel.peer] == nil { relayWires[channel.peer] = LineWire(channel) }
      for (peer, wire) in relayWires {
        for case .extended(0, let payload) in wire.messages() {
          speaks[peer] = (try? ExtensionHandshake(payload: payload))?.messageIDs[HolepunchMessage.name] != nil
        }
      }
      return speaks.count == 2
    }
    #expect(joined && speaks[a] == true && speaks[b] == true)

    // A can't reach B: B's router drops every syn, and nothing arrives.
    let direct = try ma.channel(to: b, isPrivate: false)
    direct.connect(timeout: .seconds(4))
    line.run(managers, for: 6_000_000) { direct.phase == nil || direct.phase == .closed }
    #expect(direct.phase == nil || direct.phase == .closed)
    let nothingAtB = atB.withLock { $0.isEmpty }
    #expect(closedB.dropped > 0 && nothingAtB)

    // A asks the relay, which decides as a transfer does.
    let ask = try #require(HolepunchMessage.rendezvous(b))
    wireA.send(.extended(id: ExtensionHandshake.ourHolepunchID, payload: ask.encoded()))
    let known = [
      HolepunchPeer(key: 1, address: a, connectable: a, speaksHolepunch: speaks[a] == true, isUTP: true),
      HolepunchPeer(key: 2, address: b, connectable: b, speaksHolepunch: speaks[b] == true, isUTP: true),
    ]
    var decision: HolepunchRelay.Decision?
    line.run(managers, for: 2_000_000) {
      for case .extended(ExtensionHandshake.ourHolepunchID, let payload) in relayWires[a]?.messages() ?? [] {
        guard let message = try? HolepunchMessage(payload: payload) else { continue }
        decision = HolepunchRelay.decide(message, from: known[0], peers: known, ownHosts: [relay.host])
      }
      return decision != nil
    }
    guard case .introduce(let toAsker, let target, let toTarget)? = decision, target == 2 else {
      Issue.record("The relay didn't introduce them: \(String(describing: decision))")
      return
    }

    // The connect reaches A at once and B a little later, as on a longer way. Each starts its uTP connection when it's there.
    relayWires[a]?.send(.extended(id: ExtensionHandshake.ourHolepunchID, payload: toAsker.encoded()))
    let introduced = line.clock.now
    let droppedBefore = closedB.dropped
    var toldB = false
    var punchA: UTPChannel?, punchB: UTPChannel?
    var pumps: [PeerAddress: LinePump] = [:]
    var incoming: [PeerAddress: LinePump] = [:]
    let fromA = lineBytes(40_000), fromB = lineBytes(30_000, salt: 7)
    let met = line.run(managers, for: 20_000_000) {
      if !toldB, line.clock.now >= introduced + 200_000 {
        relayWires[b]?.send(.extended(id: ExtensionHandshake.ourHolepunchID, payload: toTarget.encoded()))
        toldB = true
      }
      for case .extended(ExtensionHandshake.ourHolepunchID, let payload) in wireA.messages() {
        guard let message = try? HolepunchMessage(payload: payload), message.kind == .connect, punchA == nil else { continue }
        punchA = try? ma.channel(to: message.endpoint, isPrivate: false)
        punchA?.connect(timeout: TorrentController.punchTimeout)
      }
      for case .extended(ExtensionHandshake.ourHolepunchID, let payload) in wireB.messages() {
        guard let message = try? HolepunchMessage(payload: payload), message.kind == .connect, punchB == nil else { continue }
        punchB = try? mb.channel(to: message.endpoint, isPrivate: false)
        punchB?.connect(timeout: TorrentController.punchTimeout)
      }
      if let punchA, punchA.phase == .open, pumps[a] == nil { pumps[a] = LinePump(punchA, sending: fromA, expecting: 0) }
      if let punchB, punchB.phase == .open, pumps[b] == nil { pumps[b] = LinePump(punchB, sending: fromB, expecting: 0) }
      if incoming[a] == nil, let channel = atA.withLock({ $0.first { $0.peer == b } }) { incoming[a] = LinePump(channel, sending: Data(), expecting: fromB.count) }
      if incoming[b] == nil, let channel = atB.withLock({ $0.first { $0.peer == a } }) { incoming[b] = LinePump(channel, sending: Data(), expecting: fromA.count) }
      let sent = pumps.values.map { $0.step() }
      let received = incoming.values.map { $0.step() }
      return sent.count == 2 && received.count == 2 && !sent.contains(false) && !received.contains(false)
    }
    #expect(met)
    // Both connections opened, each through both routers, and the data arrived whole both ways.
    #expect(punchA?.phase == .open && punchB?.phase == .open)
    #expect(incoming[a]?.received == fromB && incoming[b]?.received == fromA)
    // A's first syn was lost to B's router, which hadn't sent anything to A yet.
    #expect(closedB.dropped > droppedBefore)
  }
}

/// A proxy for the route that nothing goes through: what matters is only that the route names one.
private struct UnusedProxy: PeerChannelMaker {
  var identity: String { "test proxy" }
  func channel(to address: PeerAddress, for request: NetworkRequest) throws -> any PeerChannel { throw NetworkRefusal.unsupported }
}

/// A session plays the relay for a peer played by the test: it answers a rendezvous it can't do with BEP 55's code, drops
/// damaged ones, and says nothing at all for a private torrent.
@Suite("Holepunching in a session", .serialized, .timeLimit(.minutes(2)))
struct HolepunchSessionTests {
  private let workspace = LoopbackTransferTests.Workspace()

  private func seed(isPrivate: Bool) async throws -> (TorrentSession, Metainfo) {
    var options = TorrentCreator.Options()
    options.isPrivate = isPrivate
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: options)
    let session = workspace.session("seed", directory: workspace.seedDirectory, encryption: .disabled)
    await session.start()
    do {
      let id = try await session.add(torrentFile: torrent)
      try await LoopbackTransferTests.waitForCompletion(session, id: id)
      return (session, try Metainfo(data: torrent))
    } catch {
      await session.shutdown()
      throw error
    }
  }

  /// Connects as a peer that speaks ut_holepunch, and returns the session's extension handshake.
  private func join(_ session: TorrentSession, _ hash: Data) async throws -> (TCPChannel, ExtensionHandshake) {
    let channel = TCPChannel(to: PeerAddress(host: "127.0.0.1", port: await session.listeningPort))
    do {
      try await channel.open()
      try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: true).encoded())
      _ = try Handshake.decode(try await channel.receive(exactly: Handshake.length))
      let ours = ExtensionHandshake.ours(metadataSize: nil, listenPort: 6881, pexEnabled: true, uploadOnly: false, holepunch: true)
      try await channel.send(PeerMessage.extended(id: 0, payload: ours.encoded()).encoded())
      let theirs = try await next(channel, among: [0])
      return (channel, try ExtensionHandshake(payload: theirs.payload))
    } catch {
      channel.close()
      throw error
    }
  }

  /// The next extension message with one of these IDs.
  private func next(_ channel: TCPChannel, among ids: Set<UInt8>) async throws -> (id: UInt8, payload: Data) {
    while true {
      let length = Int(try await channel.receive(exactly: 4).uint32BE(at: 0))
      guard length > 0 else { continue }
      let body = try await channel.receive(exactly: length)
      if case .extended(let id, let payload)? = try? PeerMessage.decode(body), ids.contains(id) { return (id, payload) }
    }
  }

  @Test func answersARendezvousItCantDo() async throws {
    defer { workspace.cleanup() }
    let (session, metainfo) = try await seed(isPrivate: false)
    defer { Task { await session.shutdown() } }
    let (channel, theirs) = try await join(session, metainfo.info.infoHashes.wire)
    defer { channel.close() }
    let id = try #require(theirs.messageIDs[HolepunchMessage.name])
    // Damaged ones are dropped, and the connection stays.
    try await channel.send(PeerMessage.extended(id: id, payload: Data([0, 7, 1])).encoded())
    let stranger = try #require(HolepunchMessage.rendezvous(PeerAddress(host: "203.0.113.9", port: 6881)))
    try await channel.send(PeerMessage.extended(id: id, payload: stranger.encoded()).encoded())
    let answer = try HolepunchMessage(payload: try await next(channel, among: [ExtensionHandshake.ourHolepunchID]).payload)
    #expect(answer == stranger.refused(.notConnected))
    // A device of a home network isn't passed on at the word of a peer that isn't in one.
    let home = try #require(HolepunchMessage.rendezvous(PeerAddress(host: "192.168.1.1", port: 80)))
    try await channel.send(PeerMessage.extended(id: id, payload: home.encoded()).encoded())
    let refusal = try HolepunchMessage(payload: try await next(channel, among: [ExtensionHandshake.ourHolepunchID]).payload)
    #expect(refusal == home.refused(.noSuchPeer))
    channel.close()
    await session.shutdown()
  }

  @Test func saysNothingForAPrivateTorrent() async throws {
    defer { workspace.cleanup() }
    let (session, metainfo) = try await seed(isPrivate: true)
    defer { Task { await session.shutdown() } }
    let (channel, theirs) = try await join(session, metainfo.info.infoHashes.wire)
    defer { channel.close() }
    #expect(theirs.messageIDs[HolepunchMessage.name] == nil)
    let stranger = try #require(HolepunchMessage.rendezvous(PeerAddress(host: "203.0.113.9", port: 6881)))
    try await channel.send(PeerMessage.extended(id: ExtensionHandshake.ourHolepunchID, payload: stranger.encoded()).encoded())
    // Messages are handled in order: once the answer to the next one is there, nothing came for the rendezvous.
    let metadata = try #require(theirs.messageIDs["ut_metadata"])
    try await channel.send(PeerMessage.extended(id: metadata, payload: MetadataMessage.request(piece: 0).encoded()).encoded())
    let first = try await next(channel, among: [ExtensionHandshake.ourMetadataID, ExtensionHandshake.ourHolepunchID])
    #expect(first.id == ExtensionHandshake.ourMetadataID)
    channel.close()
    await session.shutdown()
  }
}
