import Foundation
import Synchronization
import Testing
@testable import TorrentEngine

/// The DHT on networks that only exist in memory: only IPv4, only IPv6, and both; with a network of liars; after a restart;
/// read-only; and with an ID that follows the outside address. Nothing goes to the internet, and the DHT's clock only
/// moves when a test moves it.
@Suite("DHT networks", .timeLimit(.minutes(1)))
struct DHTNetworkTests {
  @Test func findsPeersOnANetworkWithOnlyIPv4() async throws { try await findsPeers(.ipv4) }

  @Test func findsPeersOnANetworkWithOnlyIPv6() async throws { try await findsPeers(.ipv6) }

  private func findsPeers(_ family: AddressFamily) async throws {
    let sim = SimulatedDHT()
    let nodes = await sim.honest(24, family: family)
    #expect(await sim.eventually { await sim.allKnow(nodes, atLeast: 8) })
    let hash = Data.random(count: 20)
    let seeder = nodes[0]
    _ = await seeder.node.search(hash, announce: DHTAnnouncement(port: 7000, isSeed: true), scrape: false) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: nodes) })
    let found = Found()
    let lookup = await nodes[12].node.search(hash, announce: nil, scrape: true) { found.add($0) }
    let peer = PeerAddress(host: seeder.contact.address.host, port: 7000)
    #expect(found.all.contains(peer))
    #expect(lookup.seeds?.mightContain(peer.host) == true, "the nodes count it as a seed (BEP 33)")
    #expect(found.all.allSatisfy { $0.family == family })
    await sim.stop(nodes)
  }

  @Test func searchesBothKindsOfAddressAndAnnouncesOnEach() async throws {
    let sim = SimulatedDHT()
    let v4 = await sim.honest(16, family: .ipv4)
    let v6 = await sim.honest(16, family: .ipv6, from: 100)
    #expect(await sim.eventually { await sim.allKnow(v4 + v6, atLeast: 8) })
    let (seeder, seederLinks) = await sim.dualStack(200, knowing: v4.prefix(6).map { $0.contact }, v6.prefix(6).map { $0.contact })
    let (searcher, _) = await sim.dualStack(201, knowing: v4.suffix(6).map { $0.contact }, v6.suffix(6).map { $0.contact })
    #expect(await sim.eventually { await searcher.nodeCount >= 16 })
    let hash = Data.random(count: 20)
    let seed = DHTAnnouncement(port: 7000, isSeed: true)
    _ = await seeder.search(infoHash: hash, announcing: [.ipv4: seed, .ipv6: seed]) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: v4) })
    #expect(await sim.eventually { await sim.isStored(hash, on: v6) })
    let found = Found()
    let estimate = await searcher.search(infoHash: hash, scrape: true) { found.add($0) }
    #expect(found.all.contains(PeerAddress(host: seederLinks.v4.address.host, port: 7000)))
    #expect(found.all.contains(PeerAddress(host: seederLinks.v6.address.host, port: 7000)))
    #expect((estimate?.seeds ?? 0) >= 1)
    await seeder.stop()
    await searcher.stop()
    await sim.stop(v4 + v6)
  }

  @Test func eachKindTellsTheOtherAboutNodesWhenAsked() async throws {
    let sim = SimulatedDHT()
    var dual: [(dht: MainlineDHT, v4: DHTContact, v6: DHTContact)] = []
    for i in 1...10 {
      let earlier = dual.suffix(3)
      let (dht, links) = await sim.dualStack(i, knowing: earlier.map { $0.v4 }, earlier.map { $0.v6 })
      let contact4 = await sim.contact(of: dht.ipv4, at: links.v4.address)
      let contact6 = await sim.contact(of: dht.ipv6, at: links.v6.address)
      dual.append((dht, contact4, contact6))
    }
    // It knows only nodes for IPv4. Their answers name nodes for IPv6 too (BEP 32's `want`), which its IPv6 node takes.
    let (newcomer, _) = await sim.dualStack(50, knowing: dual.prefix(4).map { $0.v4 }, [])
    #expect(await sim.eventually { await newcomer.ipv6.nodeCount > 0 })
    await newcomer.stop()
    for entry in dual { await entry.dht.stop() }
    sim.clock.finish()
  }

  @Test func manyHostileNodesInOneNetworkCannotTakeOverASearch() async throws {
    let sim = SimulatedDHT()
    let honest = await sim.honest(20, family: .ipv4)
    #expect(await sim.eventually { await sim.allKnow(honest, atLeast: 8) })
    let hash = Data.random(count: 20)
    _ = await honest[0].node.search(hash, announce: DHTAnnouncement(port: 7000, isSeed: false), scrape: false) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: honest) })

    let liars = HostileNetwork(sim.network, count: 40, near: hash)
    let address = sim.address(150, .ipv4)
    let link = sim.network.link(at: address)
    let searcher = DHTNode(family: .ipv4, nodeID: NodeIdentity.makeID(for: address.host), routers: [], clock: sim.clock.clock)
    let known = honest[5..<11].map { $0.contact } + liars.contacts.prefix(3)
    await searcher.start(on: link, saved: DHTFamilyState(nodes: Array(known)))
    let found = Found()
    _ = await searcher.search(hash, announce: DHTAnnouncement(port: 9000, isSeed: false), scrape: false) { found.add($0) }
    #expect(found.all.contains(PeerAddress(host: honest[0].contact.address.host, port: 7000)), "the real peer is found")
    #expect(await sim.eventually(step: nil) { link.announcements.count >= 5 })
    let targets = link.announcements
    #expect(targets.filter { $0.host.hasPrefix("203.0.113.") }.count <= 1, "at most one liar gets the announcement")
    #expect(link.questions(to: "203.0.113.").count <= 3 * DHTSearch.perNetwork, "a few liars are asked, not all 40")
    await searcher.stop()
    await sim.stop(honest)
  }

  @Test func theFirstPeersArriveRightAfterARestartFromSavedNodes() async throws {
    let sim = SimulatedDHT()
    let honest = await sim.honest(20, family: .ipv4)
    #expect(await sim.eventually { await sim.allKnow(honest, atLeast: 8) })
    let hash = Data.random(count: 20)
    _ = await honest[0].node.search(hash, announce: DHTAnnouncement(port: 7000, isSeed: true), scrape: false) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: honest) })

    // A node that knew the network saved what it knew, and stopped.
    let address = sim.address(150, .ipv4)
    let router = [("router.example", UInt16(6881))]
    let first = DHTNode(family: .ipv4, routers: router, clock: sim.clock.clock)
    await first.start(on: sim.network.link(at: address), saved: DHTFamilyState(nodes: honest.prefix(6).map { $0.contact }))
    #expect(await sim.eventually { await first.nodeCount >= 10 })
    let saved = await first.exportState()
    await first.stop()
    #expect(saved.nodes.count >= 10)
    #expect(saved.id?.count == 20)

    // The public entry point never answers. Anything that waited for it would wait for the clock, which doesn't move now.
    sim.network.name("router.example", [PeerAddress(host: "198.51.100.1", port: 6881)])
    sim.clock.advance(by: .seconds(120))
    let started = sim.clock.now
    let again = DHTNode(family: .ipv4, routers: router, clock: sim.clock.clock)
    await again.start(on: sim.network.link(at: address), saved: saved)
    let found = Found()
    let search = Task { _ = await again.search(hash, announce: nil, scrape: false) { found.add($0) } }
    let peer = PeerAddress(host: honest[0].contact.address.host, port: 7000)
    #expect(await sim.eventually(step: nil) { found.all.contains(peer) })
    #expect(sim.clock.now - started < .seconds(5), "no time had to pass for the first peers")
    await again.stop()
    await search.value
    await sim.stop(honest)
  }

  @Test func aReadOnlyNodeAsksButAnswersNoOne() async throws {
    let sim = SimulatedDHT()
    let honest = await sim.honest(10, family: .ipv4)
    #expect(await sim.eventually { await sim.allKnow(honest, atLeast: 6) })
    let address = sim.address(160, .ipv4)
    let link = sim.network.link(at: address)
    let quiet = DHTNode(family: .ipv4, nodeID: NodeIdentity.makeID(for: address.host), routers: [], clock: sim.clock.clock)
    await quiet.setReadOnly(true)
    await quiet.start(on: link, saved: DHTFamilyState(nodes: honest.prefix(4).map { $0.contact }))
    #expect(await sim.eventually { await quiet.nodeCount >= 6 })
    // Every question says that it only asks (BEP 43), and nobody took it into their table.
    #expect(!link.sentQuestions.isEmpty)
    #expect(link.sentQuestions.allSatisfy { $0.isReadOnly })
    for entry in honest { #expect(!(await entry.node.exportNodes()).contains(address)) }
    // A question to it goes unanswered.
    let before = link.sentAnswers.count
    let ping = KRPC.query(transaction: Data([7, 7]), method: "ping", arguments: [:], id: Data.random(count: 20), readOnly: false, version: nil)
    await quiet.receive(ping, from: honest[1].contact.address)
    #expect(link.sentAnswers.count == before)
    await quiet.stop()
    await sim.stop(honest)
  }

  @Test func theIDFollowsTheOutsideAddressThatManyNetworksReport() async throws {
    let sim = SimulatedDHT()
    let honest = await sim.honest(14, family: .ipv4)
    let address = sim.address(170, .ipv4)
    let node = DHTNode(family: .ipv4, routers: [], clock: sim.clock.clock)
    await node.start(on: sim.network.link(at: address), saved: DHTFamilyState(nodes: honest.prefix(8).map { $0.contact }))
    #expect(await sim.eventually {
      let id = await node.nodeID
      return NodeIdentity.fits(id, address.host)
    })
    #expect(await node.outsideAddress == address.host)
    await node.stop()
    await sim.stop(honest)
  }

  @Test func announcementsNeedAFreshToken() async throws {
    let sim = SimulatedDHT()
    let address = sim.address(1, .ipv4)
    let link = sim.network.link(at: address)
    let node = DHTNode(family: .ipv4, nodeID: NodeIdentity.makeID(for: address.host), routers: [], clock: sim.clock.clock)
    defer { Task { await node.stop() } }
    await node.start(on: link, saved: nil)
    let asker = PeerAddress(host: "45.99.1.1", port: 6881)
    let askerID = Data.random(count: 20)
    let hash = Data.random(count: 20)
    let ask = KRPC.query(transaction: Data([1]), method: "get_peers", arguments: [KRPC.key("info_hash"): .bytes(hash)], id: askerID, readOnly: false, version: nil)
    await node.receive(ask, from: asker)
    let token = try #require(link.sentAnswers.last?.token)
    func announce(_ transaction: UInt8) -> Data {
      KRPC.query(
        transaction: Data([transaction]), method: "announce_peer",
        arguments: [KRPC.key("info_hash"): .bytes(hash), KRPC.key("token"): .bytes(token), KRPC.key("port"): .int(7000)], id: askerID, readOnly: false,
        version: nil)
    }
    sim.clock.advance(by: .seconds(11 * 60))
    await node.receive(announce(2), from: asker)
    #expect(await node.storedPeers(for: hash).isEmpty, "a token from eleven minutes ago is too old")
    await node.receive(ask, from: asker)
    let fresh = try #require(link.sentAnswers.last?.token)
    let accepted = KRPC.query(
      transaction: Data([3]), method: "announce_peer",
      arguments: [KRPC.key("info_hash"): .bytes(hash), KRPC.key("token"): .bytes(fresh), KRPC.key("port"): .int(7000)], id: askerID, readOnly: false,
      version: nil)
    await node.receive(accepted, from: asker)
    #expect(await node.storedPeers(for: hash) == [PeerAddress(host: asker.host, port: 7000)])
    // From another address, the same token is worthless.
    await node.receive(announce(4), from: PeerAddress(host: "45.98.1.1", port: 6881))
    #expect(await node.storedPeers(for: hash).count == 1)
    await node.stop()
    sim.clock.finish()
  }

  @Test func damagedMessagesDontStopANode() async throws {
    let sim = SimulatedDHT()
    let address = sim.address(1, .ipv4)
    let link = sim.network.link(at: address)
    let node = DHTNode(family: .ipv4, nodeID: NodeIdentity.makeID(for: address.host), routers: [], clock: sim.clock.clock)
    await node.start(on: link, saved: nil)
    var random = SplitMix(seed: 7)
    let stranger = PeerAddress(host: "45.50.1.1", port: 6881)
    for _ in 0..<500 {
      let bytes = Data((0..<Int(random.next() % 200)).map { _ in UInt8(truncatingIfNeeded: random.next()) })
      await node.receive(Data("d1:t".utf8) + bytes, from: stranger)
      await node.receive(bytes, from: stranger)
    }
    // Answers that nobody asked for are dropped too.
    let unasked = KRPC.response(transaction: Data([1, 2, 3, 4]), [KRPC.key("id"): .bytes(Data.random(count: 20))], to: address, version: nil)
    await node.receive(unasked, from: stranger)
    #expect(await node.nodeCount == 0)
    let ping = KRPC.query(transaction: Data([5]), method: "ping", arguments: [:], id: Data.random(count: 20), readOnly: false, version: nil)
    await node.receive(ping, from: PeerAddress(host: "45.51.1.1", port: 6881))
    #expect(link.sentAnswers.count == 1, "it still answers")
    await node.stop()
    sim.clock.finish()
  }
}

// MARK: The simulated network

/// A clock that only moves when the test moves it.
final class ManualClock: Sendable {
  private struct Sleeper: Sendable {
    let id: Int
    let until: Duration
    let continuation: CheckedContinuation<Void, any Error>
  }

  private struct State: Sendable {
    var now: Duration = .zero
    var sleepers: [Sleeper] = []
    var cancelled = Set<Int>()
    var next = 0
  }

  private let state = Mutex(State())

  var now: Duration { state.withLock { $0.now } }
  var clock: DHTClock { DHTClock(now: { self.now }, sleep: { try await self.sleep(for: $0) }) }

  func advance(by duration: Duration) {
    let due = state.withLock { state -> [Sleeper] in
      state.now += duration
      let now = state.now
      let due = state.sleepers.filter { $0.until <= now }
      state.sleepers.removeAll { $0.until <= now }
      return due
    }
    for sleeper in due { sleeper.continuation.resume() }
  }

  /// Ends every sleep, as if their tasks were cancelled, at the end of a test.
  func finish() {
    let all = state.withLock { state -> [Sleeper] in
      defer { state.sleepers = [] }
      return state.sleepers
    }
    for sleeper in all { sleeper.continuation.resume(throwing: CancellationError()) }
  }

  func sleep(for duration: Duration) async throws {
    let id = state.withLock { state -> Int in
      state.next += 1
      return state.next
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let now: Result<Void, any Error>? = state.withLock { state in
          if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
          guard duration > .zero else { return .success(()) }
          state.sleepers.append(Sleeper(id: id, until: state.now + duration, continuation: continuation))
          return nil
        }
        if let now { continuation.resume(with: now) }
      }
    } onCancel: {
      let sleeper = state.withLock { state -> Sleeper? in
        if let index = state.sleepers.firstIndex(where: { $0.id == id }) { return state.sleepers.remove(at: index) }
        state.cancelled.insert(id)
        return nil
      }
      sleeper?.continuation.resume(throwing: CancellationError())
    }
  }
}

/// A network that only exists in memory: a datagram reaches whoever has its address at once, or nobody.
final class SimulatedNetwork: Sendable {
  private let links = Mutex<[PeerAddress: SimulatedLink]>([:])
  private let names = Mutex<[String: [PeerAddress]]>([:])

  func link(at address: PeerAddress) -> SimulatedLink {
    let link = SimulatedLink(address: address, network: self)
    links.withLock { $0[address] = link }
    return link
  }

  func name(_ host: String, _ addresses: [PeerAddress]) { names.withLock { $0[host] = addresses } }
  func addresses(of host: String) -> [PeerAddress] { names.withLock { $0[host] ?? [] } }

  func carry(_ data: Data, from sender: PeerAddress, to receiver: PeerAddress) {
    links.withLock { $0[receiver] }?.arrive(data, from: sender)
  }
}

/// One address on the simulated network, which remembers what it sent.
final class SimulatedLink: DHTLink {
  let address: PeerAddress
  private let network: SimulatedNetwork
  private let handler = Mutex<(@Sendable (Data, PeerAddress) -> Void)?>(nil)
  private let log = Mutex<[(data: Data, to: PeerAddress)]>([])

  init(address: PeerAddress, network: SimulatedNetwork) {
    self.address = address
    self.network = network
  }

  func sendDHT(_ data: Data, to destination: PeerAddress) -> Bool {
    guard destination.family == address.family else { return false }
    log.withLock { if $0.count < 20_000 { $0.append((data, destination)) } }
    network.carry(data, from: address, to: destination)
    return true
  }

  func receiveDHT(_ handler: (@Sendable (Data, PeerAddress) -> Void)?) { self.handler.withLock { $0 = handler } }
  func noteQuery(from address: PeerAddress) {}
  func resolveDHT(_ host: String, port: UInt16, family: AddressFamily) async -> [PeerAddress] {
    network.addresses(of: host).filter { $0.family == family }
  }
  var isThroughProxy: Bool { false }

  func arrive(_ data: Data, from sender: PeerAddress) { handler.withLock { $0 }?(data, sender) }

  private var sent: [(message: KRPCMessage, to: PeerAddress)] {
    log.withLock { $0 }.compactMap { entry in KRPCMessage.parse(entry.data).map { ($0, entry.to) } }
  }

  /// The questions it sent.
  var sentQuestions: [KRPCMessage] {
    sent.compactMap { entry in
      guard case .query = entry.message.body else { return nil }
      return entry.message
    }
  }

  /// The answers it sent.
  var sentAnswers: [KRPCResponse] {
    sent.compactMap { entry in
      guard case .response(let response) = entry.message.body else { return nil }
      return response
    }
  }

  /// Where it announced a torrent.
  var announcements: [PeerAddress] {
    sent.compactMap { entry in
      guard case .query(let query) = entry.message.body, query.method == .announcePeer else { return nil }
      return entry.to
    }
  }

  /// The questions that went to addresses starting with `prefix`, other than announcements.
  func questions(to prefix: String) -> [PeerAddress] {
    sent.compactMap { entry in
      guard case .query(let query) = entry.message.body, query.method != .announcePeer, entry.to.host.hasPrefix(prefix) else { return nil }
      return entry.to
    }
  }
}

/// Nodes of one network that lie: each says it's right next to the target, names only the others, and hands out peers
/// that don't exist, with a token so that announcements would go to them. Their IDs don't fit their addresses (BEP 42).
final class HostileNetwork: Sendable {
  let contacts: [DHTContact]

  init(_ network: SimulatedNetwork, count: Int, near target: Data) {
    var contacts: [DHTContact] = []
    for i in 1...count {
      var id = target
      id[id.startIndex + 19] ^= UInt8(i)
      contacts.append(DHTContact(id: id, address: PeerAddress(host: "203.0.113.\(i)", port: 6881)))
    }
    self.contacts = contacts
    let fake: [BencodeValue] = (1...5).compactMap { PeerAddress(host: "203.0.113.\(200 + $0)", port: 1).compact.map(BencodeValue.bytes) }
    for contact in contacts {
      let link = network.link(at: contact.address)
      let others = KRPC.compact(Array(contacts.filter { $0 != contact }.prefix(8)), family: .ipv4)
      link.receiveDHT { data, from in
        guard let message = KRPCMessage.parse(data), case .query = message.body else { return }
        let reply: [Data: BencodeValue] = [
          KRPC.key("id"): .bytes(contact.id), KRPC.key("nodes"): .bytes(others), KRPC.key("token"): .bytes(Data("evil".utf8)),
          KRPC.key("values"): .list(fake),
        ]
        _ = link.sendDHT(KRPC.response(transaction: message.transaction, reply, to: from, version: nil), to: from)
      }
    }
  }
}

/// Peers that a search found.
final class Found: Sendable {
  private let peers = Mutex<[PeerAddress]>([])
  func add(_ found: [PeerAddress]) { peers.withLock { $0 += found } }
  var all: [PeerAddress] { peers.withLock { $0 } }
}

/// Honest nodes on the simulated network, with a clock of their own.
struct SimulatedDHT {
  let network = SimulatedNetwork()
  let clock = ManualClock()

  typealias Honest = (node: DHTNode, link: SimulatedLink, contact: DHTContact)

  /// An address of its own small network for each number.
  func address(_ number: Int, _ family: AddressFamily) -> PeerAddress {
    family == .ipv4
      ? PeerAddress(host: "45.\(number % 250 + 1).\(number / 250 + 17).\(number % 200 + 1)", port: 6881)
      : PeerAddress(host: "2001:db8:\(String(number, radix: 16))::1", port: 6881)
  }

  /// Nodes whose IDs fit their addresses, each knowing the next few to start with.
  func honest(_ count: Int, family: AddressFamily, from first: Int = 1) async -> [Honest] {
    var made: [Honest] = []
    for number in first..<(first + count) {
      let place = address(number, family)
      let id = NodeIdentity.makeID(for: place.host)!
      made.append((DHTNode(family: family, nodeID: id, routers: [], clock: clock.clock), network.link(at: place), DHTContact(id: id, address: place)))
    }
    for (index, entry) in made.enumerated() {
      let known = (1...4).map { made[(index + $0) % made.count].contact }
      await entry.node.start(on: entry.link, saved: DHTFamilyState(nodes: known))
    }
    return made
  }

  /// A device with both kinds of address, knowing these nodes.
  func dualStack(_ number: Int, knowing v4: [DHTContact], _ v6: [DHTContact]) async -> (MainlineDHT, (v4: SimulatedLink, v6: SimulatedLink)) {
    let links = (v4: network.link(at: address(number, .ipv4)), v6: network.link(at: address(number, .ipv6)))
    let dht = MainlineDHT(routers: [], clock: clock.clock)
    await dht.start(ipv4: links.v4, ipv6: links.v6, saved: DHTState(ipv4: DHTFamilyState(nodes: v4), ipv6: DHTFamilyState(nodes: v6)))
    return (dht, links)
  }

  func contact(of node: DHTNode, at address: PeerAddress) async -> DHTContact { DHTContact(id: await node.nodeID, address: address) }

  func allKnow(_ nodes: [Honest], atLeast count: Int) async -> Bool {
    for entry in nodes {
      if await entry.node.nodeCount < count { return false }
    }
    return true
  }

  func isStored(_ hash: Data, on nodes: [Honest]) async -> Bool {
    for entry in nodes {
      if await !entry.node.storedPeers(for: hash).isEmpty { return true }
    }
    return false
  }

  /// Waits for `condition`. With a `step`, the clock moves on a little every few rounds, so that questions nobody answers
  /// time out. The real time limit only ends a test that failed.
  func eventually(step: Duration? = .seconds(1), _ condition: () async -> Bool) async -> Bool {
    for round in 0..<1500 {
      if await condition() { return true }
      try? await Task.sleep(for: .milliseconds(10))
      if let step, round % 5 == 4 { clock.advance(by: step) }
    }
    return await condition()
  }

  func stop(_ nodes: [Honest]) async {
    for entry in nodes { await entry.node.stop() }
    clock.finish()
  }
}
