import Foundation
import Synchronization
import Testing
@testable import TorrentCore
@testable import TorrentEngine

/// Port forwarding against simulated routers on this device: PCP, NAT-PMP and UPnP IGD 1 and 2, with short leases,
/// restarts, ports that other devices have, refusals, damaged answers and two routers in a row. Nothing stays open after
/// quitting, and nothing is opened while only a proxy or a VPN may be used.
@Suite("Port mapping", .serialized, .timeLimit(.minutes(3)))
struct PortMappingTests {
  // MARK: PCP and NAT-PMP

  @Test func pcpOpensTCPAndUDPAndQuittingRemovesThem() async throws {
    let router = try SimulatedPCPRouter()
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41000))
    #expect(await Self.eventually { mapper.status.phase == .open })
    let status = mapper.status
    #expect(status.method == .pcp)
    #expect(status.hasTCP && status.hasUDP)
    #expect(status.outsideAddress == "203.0.113.5")
    #expect(status.outsideEndpoint == "203.0.113.5:41000")
    #expect(status.renewsAt != nil)
    #expect(Set(router.mappings.map(\.transport)) == [.tcp, .udp])
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41000) == 41000)
    await mapper.shutdown()
    #expect(router.mappings.isEmpty)
    #expect(mapper.status.phase == .off)
  }

  @Test func natPMPWhenTheRouterDoesntKnowPCP() async throws {
    let router = try SimulatedPCPRouter(.init(speaks: .onlyNATPMP))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41010))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.method == .natPMP)
    #expect(router.mappings.count == 2)
    await mapper.shutdown()
    #expect(router.mappings.isEmpty)
  }

  @Test func shortLeasesAreRenewedAndARestartMapsAgainAtOnce() async throws {
    let router = try SimulatedPCPRouter(.init(lifetime: 2))
    defer { router.close() }
    var environment = Self.environment(pcp: router)
    environment.announcePort = try Self.freeUDPPort()
    let mapper = await Self.mapper(environment)
    await mapper.want(Self.wish(port: 41020))
    #expect(await Self.eventually { mapper.status.phase == .open })
    // Renewed at half the lease, well before it runs out.
    #expect(await Self.eventually { router.renewals >= 2 })
    #expect(router.mappings.count == 2)
    // The router forgets everything and says so; its epoch starting again tells the same.
    router.restart()
    router.announce(to: environment.announcePort)
    #expect(await Self.eventually { router.mappings.count == 2 })
    // It hears the router's answers a moment later.
    #expect(await Self.eventually { mapper.status.phase == .open })
    await mapper.shutdown()
    #expect(router.mappings.isEmpty)
  }

  @Test func anotherDevicesPortIsNeverTakenAndTheOutsidePortIsAnnounced() async throws {
    let router = try SimulatedPCPRouter(.init(taken: [41030]))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41030))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.outsidePort == 41031)
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41030) == 41031)
    #expect(mapper.announcedPort(.udp, over: .ipv4, local: 41030) == 41031)
    // Over IPv6 the router only opens its firewall, for the local port, which is what's announced there.
    #expect(mapper.announcedPort(.tcp, over: .ipv6, local: 41030) == 41030)
    #expect(mapper.announcedPort(.udp, over: .ipv6, local: 41030) == 41030)
    // Another local port isn't forwarded, so it's announced as it is.
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41999) == 41999)
    await mapper.shutdown()
  }

  @Test func aRefusalSaysWhyAndOpensNothing() async throws {
    let router = try SimulatedPCPRouter(.init(refuses: true))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41040))
    #expect(await Self.eventually { mapper.status.phase == .failed })
    #expect(mapper.status.problem == .refused(.pcp) || mapper.status.problem == .refused(.natPMP))
    #expect(mapper.status.details?.isEmpty == false)
    #expect(router.mappings.isEmpty)
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41040) == 41040)
    await mapper.shutdown()
  }

  @Test func damagedAnswersAreSkipped() async throws {
    let router = try SimulatedPCPRouter(.init(sendsGarbageFirst: true))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41050))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.method == .pcp)
    await mapper.shutdown()
    #expect(router.mappings.isEmpty)
  }

  @Test(arguments: [("192.168.0.10", "another"), ("100.64.1.2", "shared"), ("203.0.113.9", "")])
  func twoRoutersInARowAreSaid(_ outside: String, _ expected: String) async throws {
    let router = try SimulatedPCPRouter(.init(outsideAddress: outside))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41060))
    #expect(await Self.eventually { mapper.status.phase == .open })
    switch (mapper.status.notice, expected) {
    case (.anotherRouter(let address)?, "another"): #expect(address == outside)
    case (.sharedAddress(let address, _)?, "shared"): #expect(address == outside)
    case (nil, ""): break
    default: Issue.record("Wrong notice for \(outside): \(String(describing: mapper.status.notice))")
    }
    await mapper.shutdown()
  }

  @Test func theLastTransferStoppingRemovesEverything() async throws {
    let router = try SimulatedPCPRouter()
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41070))
    #expect(await Self.eventually { router.mappings.count == 2 })
    var idle = Self.wish(port: 41070)
    idle.isRunning = false
    await mapper.want(idle)
    #expect(await Self.eventually { router.mappings.isEmpty })
    #expect(mapper.status.phase == .idle)
    // Another port: the old one goes, the new one comes.
    await mapper.want(Self.wish(port: 41071))
    #expect(await Self.eventually { router.mappings.count == 2 && router.mappings.allSatisfy { $0.internalPort == 41071 } })
    var off = Self.wish(port: 41071)
    off.settings.isEnabled = false
    await mapper.want(off)
    #expect(await Self.eventually { router.mappings.isEmpty })
    #expect(mapper.status.phase == .off)
    await mapper.shutdown()
  }

  // MARK: UPnP

  @Test func upnpIGD2OpensBothAndRemovesSwirlsLeftovers() async throws {
    let leftover = SimulatedIGD.Mapping(externalPort: 45000, transport: "TCP", client: "127.0.0.1", internalPort: 45000, description: "Swirl", lease: 7200)
    let strangers = SimulatedIGD.Mapping(externalPort: 45001, transport: "TCP", client: "192.168.1.99", internalPort: 45001, description: "Swirl", lease: 0)
    let igd = try await SimulatedIGD.start(mappings: [leftover, strangers])
    defer { igd.close() }
    let mapper = await Self.mapper(Self.environment(igd: igd))
    await mapper.want(Self.wish(port: 41100))
    #expect(await Self.eventually { mapper.status.phase == .open })
    let status = mapper.status
    #expect(status.method == .upnp)
    #expect(status.upnpVersion == 2)
    #expect(status.foundBy == .search)
    #expect(status.routerName == "Simulated Router")
    #expect(status.outsideAddress == "198.51.100.20")
    #expect(igd.actions.contains("AddAnyPortMapping"))
    // Swirl's own from before goes; another device's stays, even with the same name.
    #expect(!igd.mappings.contains(leftover))
    #expect(igd.mappings.contains(strangers))
    #expect(igd.mappings.filter { $0.client == "127.0.0.1" }.count == 2)
    await mapper.shutdown()
    #expect(igd.mappings == [strangers])
  }

  @Test func upnpIGD1NeverTakesAnotherDevicesPort() async throws {
    let other = SimulatedIGD.Mapping(externalPort: 41110, transport: "TCP", client: "192.168.1.50", internalPort: 8080, description: "Camera", lease: 0)
    let igd = try await SimulatedIGD.start(.init(version: 1), mappings: [other])
    defer { igd.close() }
    let mapper = await Self.mapper(Self.environment(igd: igd))
    defer { Task { await mapper.shutdown() } }
    await mapper.want(Self.wish(port: 41110))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.upnpVersion == 1)
    #expect(igd.mappings.contains(other))
    let outside = try #require(mapper.status.outsidePort)
    #expect(outside != 41110)
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41110) == outside)
    #expect(mapper.announcedPort(.tcp, over: .ipv6, local: 41110) == 41110)
    await mapper.shutdown()
    #expect(igd.mappings == [other])
  }

  @Test func routersThatOnlyKeepMappingsForGoodGetOneUntilQuitting() async throws {
    let igd = try await SimulatedIGD.start(.init(version: 1, onlyPermanent: true))
    defer { igd.close() }
    let mapper = await Self.mapper(Self.environment(igd: igd))
    await mapper.want(Self.wish(port: 41120))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.isPermanent)
    #expect(igd.mappings.allSatisfy { $0.lease == 0 } && igd.mappings.count == 2)
    await mapper.shutdown()
    #expect(igd.mappings.isEmpty)
  }

  @Test func theRouterIsAskedDirectlyWhenNobodyAnswersTheSearch() async throws {
    let igd = try await SimulatedIGD.start(.init(answersSearch: false))
    defer { igd.close() }
    var environment = Self.environment(igd: igd)
    environment.knownDescriptions = [(port: igd.httpPort, path: "/rootDesc.xml")]
    let mapper = await Self.mapper(environment)
    await mapper.want(Self.wish(port: 41130))
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.foundBy == .direct)
    await mapper.shutdown()
  }

  @Test func ipv6PinholesOfIGD2() async throws {
    let igd = try await SimulatedIGD.start(.init(hasFirewall: true))
    defer { igd.close() }
    var environment = Self.environment(igd: igd)
    environment.findRouter = { _, _, _ in
      RouterChoice(address: "127.0.0.1", localAddress: "127.0.0.1", interface: nil, ipv6Router: "::1", ipv6Address: "2001:db8::5")
    }
    let mapper = await Self.mapper(environment)
    await mapper.want(Self.wish(port: 41140))
    #expect(await Self.eventually { mapper.status.phase == .open && mapper.status.ipv6 == .open })
    #expect(igd.pinholes.count == 2)
    #expect(igd.pinholes.values.allSatisfy { $0.hasPrefix("2001:db8::5/41140/") })
    await mapper.shutdown()
    #expect(igd.pinholes.isEmpty)
  }

  @Test func aDamagedRouterOpensNothingAndSaysSo() async throws {
    let igd = try await SimulatedIGD.start(.init(isDamaged: true))
    defer { igd.close() }
    let mapper = await Self.mapper(Self.environment(igd: igd))
    await mapper.want(Self.wish(port: 41150))
    #expect(await Self.eventually { mapper.status.phase == .failed })
    #expect(mapper.announcedPort(.tcp, over: .ipv4, local: 41150) == 41150)
    await mapper.shutdown()
  }

  // MARK: What may be opened

  @Test func nothingIsOpenedThroughAProxyOrWhileOnlyTheVPNMayBeUsed() async throws {
    let router = try SimulatedPCPRouter()
    defer { router.close() }
    let tunnel = NetworkInterface(name: "utun7", index: 77, kind: .other)
    for decision in [NetworkDecision.refused("Off in the privacy settings."), .bound(tunnel), .wait, .proxied(NoProxy())] {
      let factory = NetworkFactory(policy: FixedPolicy(decision))
      let mapper = PortMapper(factory: factory)
      await mapper.use(Self.environment(pcp: router))
      await mapper.want(Self.wish(port: 41200))
      #expect(await Self.eventually { mapper.status.phase == .blocked })
      if case .bound = decision { #expect(mapper.status.problem == .onlyThroughVPN) }
      await mapper.shutdown()
    }
    #expect(router.requests == 0)
    #expect(router.mappings.isEmpty)
  }

  @Test func insideTheVPNOnlyNATPMPAndOnlyWhenAllowed() async throws {
    let router = try SimulatedPCPRouter()
    defer { router.close() }
    let tunnel = NetworkInterface(name: "utun8", index: 78, kind: .other)
    // The route says: only through the VPN. There's no real tunnel here, so the sockets themselves go straight to the simulated server.
    let factory = NetworkFactory(
      policy: FixedPolicy { request in
        if case .port = request.target, request.direction != .listening || request.traffic == .peer { return .bound(tunnel) }
        return .direct
      })
    let mapper = PortMapper(factory: factory)
    await mapper.use(Self.environment(pcp: router))
    var wish = Self.wish(port: 41210)
    wish.settings.allowsInsideVPN = true
    let moved = Locked<[UInt16?]>([])
    await mapper.setHandlers(portChanged: {}, follow: { port in moved.withLock { $0.append(port) } }, save: { _ in })
    await mapper.want(wish)
    #expect(await Self.eventually { mapper.status.phase == .open })
    #expect(mapper.status.isInsideVPN)
    #expect(mapper.status.method == .natPMP)
    #expect(router.mappings.allSatisfy { $0.nonce == nil })
    // The VPN forwarded the port Swirl asked for, so Swirl stays on it.
    #expect(moved.withLock { $0 }.isEmpty)
    await mapper.shutdown()
    #expect(router.mappings.isEmpty)
  }

  // MARK: The session

  @Test func trackersHearThePortOnTheRouterAndQuittingRemovesIt() async throws {
    let local = UInt16.random(in: 42000...48000)
    let router = try SimulatedPCPRouter(.init(taken: [local]))
    defer { router.close() }
    let tracker = try PortTracker()
    defer { tracker.close() }
    let workspace = LoopbackTransferTests.Workspace()
    defer { try? FileManager.default.removeItem(at: workspace.root) }
    var configuration = SessionConfiguration(downloadDirectory: workspace.seedDirectory)
    configuration.listenPort = local
    configuration.dhtEnabled = false
    configuration.lpdEnabled = false
    configuration.portMapping = PortMappingSettings(isEnabled: true)
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "mapping.sqlite"))
    defer { Task { await session.shutdown() } }
    let network = await session.network
    await network.portMapper.use(Self.environment(pcp: router))
    await session.start()
    // Another device has the port on the router, so the router hands out the next one.
    let listening = await session.listeningPort
    router.change { $0.taken = [listening] }
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    let id = try await session.add(torrentFile: torrent)
    // Added by hand: trackers on this device aren't taken from torrent files, which strangers make.
    await session.addTracker(id, url: "udp://127.0.0.1:\(tracker.port)/announce")
    let outside = listening + 1
    #expect(await Self.eventually(within: .seconds(30)) { tracker.ports.contains(outside) })
    #expect(network.portMapper.status.outsidePort == outside)
    await session.shutdown()
    #expect(router.mappings.isEmpty)
  }

  // MARK: Each kind of address

  /// The router hands out another outside port than the local one, and forwards it over IPv4 only: over IPv6 it opens its
  /// firewall for the local port. Trackers, peers and the connection check each hear the port of the kind of address they're
  /// reached over.
  @Test func eachKindOfAddressIsToldItsOwnPort() async throws {
    // Without IPv6 on this machine, such as in some containers, only IPv4's part can be seen.
    let hasIPv6 = await TrackerFamilyTests.hasBothLoopbacks()
    let local = UInt16.random(in: 42000...48000)
    let router = try SimulatedPCPRouter(.init(taken: [local]))
    defer { router.close() }
    let v4 = try PortTracker()
    defer { v4.close() }
    let v6: PortTracker? = try hasIPv6 ? PortTracker(family: .ipv6) : nil
    defer { v6?.close() }
    let workspace = LoopbackTransferTests.Workspace()
    defer { workspace.cleanup() }
    var configuration = SessionConfiguration(downloadDirectory: workspace.seedDirectory)
    configuration.listenPort = local
    configuration.dhtEnabled = true
    configuration.lpdEnabled = false
    configuration.portMapping = PortMappingSettings(isEnabled: true)
    let session = TorrentSession(configuration: configuration, databaseURL: workspace.root.appending(path: "families.sqlite"))
    defer { Task { await session.shutdown() } }
    let network = await session.network
    // The DHT is on, so that peers hear its port, but knows nobody: nothing goes to the internet.
    network.dhtRouters.withLock { $0 = [] }
    await network.portMapper.use(Self.environment(pcp: router))
    await session.start()
    let listening = await session.listeningPort
    router.change { $0.taken = [listening] }
    let torrent = try TorrentCreator().create(from: try workspace.makeContent(), options: TorrentCreator.Options())
    let id = try await session.add(torrentFile: torrent)
    // Added by hand: trackers on this device aren't taken from torrent files, which strangers make.
    await session.addTracker(id, url: "udp://127.0.0.1:\(v4.port)/announce")
    if let v6 { await session.addTracker(id, url: "udp://[::1]:\(v6.port)/announce") }
    let hash = try Metainfo(data: torrent).info.infoHashes.wire
    let outside = listening + 1

    // Trackers: IPv4's hears the router's port once that's open, IPv6's only ever the local one.
    #expect(await Self.eventually(within: .seconds(30)) { v4.ports.contains(outside) })
    if let v6 {
      // Asked again now that the router's port is known, so that IPv6's hears an announcement made with it.
      let before = v6.ports.count
      var heard = false
      for _ in 0..<5 where !heard {
        await session.reannounce([id])
        heard = await Self.eventually(within: .seconds(5)) { v6.ports.count > before }
      }
      #expect(heard)
      #expect(v6.ports.allSatisfy { $0 == listening }, "IPv6's tracker heard \(v6.ports)")
    }

    // Peers: the extension handshake (BEP 10's `p`) and the DHT's PORT message say the port of the connection's kind.
    try await LoopbackTransferTests.waitForCompletion(session, id: id)
    let overIPv4 = try await Self.toldPorts(at: PeerAddress(host: "127.0.0.1", port: listening), hash)
    #expect(overIPv4.handshake == outside && overIPv4.dht == outside)
    if hasIPv6 {
      let overIPv6 = try await Self.toldPorts(at: PeerAddress(host: "::1", port: listening), hash)
      #expect(overIPv6.handshake == listening && overIPv6.dht == listening)
    }

    // The connection check asks its service to try the same ones.
    let checkedIPv4 = session.checkedPorts(over: .ipv4), checkedIPv6 = session.checkedPorts(over: .ipv6)
    #expect(checkedIPv4.tcp == outside && checkedIPv4.udp == outside)
    #expect(checkedIPv6.tcp == listening && checkedIPv6.udp == listening)
    await session.shutdown()
    #expect(router.mappings.isEmpty)
  }

  /// The DHT announces on each kind of address the port that the router left it: the outside one over IPv4, the local one
  /// over IPv6.
  @Test func theDHTAnnouncesEachKindsOwnPort() async throws {
    let router = try SimulatedPCPRouter(.init(taken: [41300]))
    defer { router.close() }
    let mapper = await Self.mapper(Self.environment(pcp: router))
    await mapper.want(Self.wish(port: 41300))
    #expect(await Self.eventually { mapper.status.phase == .open })
    let v4Port = mapper.announcedPort(.tcp, over: .ipv4, local: 41300), v6Port = mapper.announcedPort(.tcp, over: .ipv6, local: 41300)
    #expect(v4Port == 41301 && v6Port == 41300)
    await mapper.shutdown()

    let sim = SimulatedDHT()
    let v4 = await sim.honest(16, family: .ipv4)
    let v6 = await sim.honest(16, family: .ipv6, from: 100)
    #expect(await sim.eventually { await sim.allKnow(v4 + v6, atLeast: 8) })
    let (seeder, links) = await sim.dualStack(200, knowing: v4.prefix(6).map { $0.contact }, v6.prefix(6).map { $0.contact })
    let (searcher, _) = await sim.dualStack(201, knowing: v4.suffix(6).map { $0.contact }, v6.suffix(6).map { $0.contact })
    #expect(await sim.eventually { await searcher.nodeCount >= 16 })
    let hash = Data.random(count: 20)
    let announcements = [AddressFamily.ipv4: DHTAnnouncement(port: v4Port, isSeed: true), .ipv6: DHTAnnouncement(port: v6Port, isSeed: true)]
    _ = await seeder.search(infoHash: hash, announcing: announcements) { _ in }
    #expect(await sim.eventually { await sim.isStored(hash, on: v4) })
    #expect(await sim.eventually { await sim.isStored(hash, on: v6) })
    let found = Found()
    _ = await searcher.search(infoHash: hash) { found.add($0) }
    #expect(found.all.contains(PeerAddress(host: links.v4.address.host, port: 41301)))
    #expect(found.all.contains(PeerAddress(host: links.v6.address.host, port: 41300)))
    #expect(!found.all.contains(PeerAddress(host: links.v6.address.host, port: 41301)))
    await seeder.stop()
    await searcher.stop()
    await sim.stop(v4 + v6)
  }

  // MARK: Hostile answers

  @Test(arguments: [
    [], [2], [2, 0x81], [2, 0x01] + [UInt8](repeating: 0, count: 58), [3, 0x81] + [UInt8](repeating: 0, count: 58),
    [2, 0x81] + [UInt8](repeating: 0, count: 23), [2, 0x81] + [UInt8](repeating: 0, count: 1200), [0, 0x81, 0, 0],
  ] as [[UInt8]])
  func pcpRefusesWhatIsntAnAnswer(_ bytes: [UInt8]) {
    #expect(PCP.parse(Data(bytes)) == nil)
  }

  @Test func pcpReadsAnswersAndNATPMPsRefusal() throws {
    let request = try #require(
      PCP.mapRequest(
        nonce: Data(repeating: 7, count: 12), transport: .tcp, internalPort: 51413, suggestedPort: 51413, lifetime: 7200, client: "192.168.1.20",
        family: .ipv4))
    #expect(request.count == PCP.headerSize + PCP.mapSize)
    #expect(PCP.mapRequest(nonce: Data(count: 5), transport: .tcp, internalPort: 1, suggestedPort: 1, lifetime: 1, client: "192.168.1.20", family: .ipv4) == nil)
    #expect(PCP.parse(Data([0, 0x81, 0, 1, 0, 0, 0, 9])) == .onlyNATPMP)
    #expect(PCP.text([UInt8](repeating: 0, count: 10) + [0xFF, 0xFF, 192, 0, 2, 1]) == "192.0.2.1")
    #expect(PCP.sixteenBytes("fe80::1%en0")?.count == 16)
  }

  @Test(arguments: [[], [0], [0, 128, 0], [1, 128, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0], [0, 128, 0, 0, 0, 0, 0, 1, 1], [0, 130, 0, 0, 0, 0, 0, 1]] as [[UInt8]])
  func natPMPRefusesWhatIsntAnAnswer(_ bytes: [UInt8]) {
    #expect(NATPMP.parse(Data(bytes)) == nil)
  }

  @Test func theEpochTellsARestart() {
    var watch = EpochWatch()
    let start = ContinuousClock.now
    let first = watch.lostState(epoch: 1000, at: start)
    #expect(!first)
    let aMinuteOn = watch.lostState(epoch: 1060, at: start + .seconds(60))
    #expect(!aMinuteOn)
    // Its clock went back, or ran far slower than this device's.
    let wentBack = watch.lostState(epoch: 3, at: start + .seconds(61))
    #expect(wentBack)
    let afterRestart = watch.lostState(epoch: 13, at: start + .seconds(71))
    #expect(!afterRestart)
    let ranSlow = watch.lostState(epoch: 20, at: start + .seconds(400))
    #expect(ranSlow)
  }

  @Test(arguments: [
    "", "HTTP/1.1 404 Not Found\r\nLOCATION: http://192.168.1.1/x\r\n\r\n", "NOTIFY * HTTP/1.1\r\nLOCATION: http://192.168.1.1/x\r\n\r\n",
    "HTTP/1.1 200 OK\r\nST: x\r\n\r\n", "HTTP/1.1 200 OK\r\nLOCATION:\r\n\r\n", String(repeating: "A", count: 3000),
  ])
  func ssdpRefusesWhatIsntAnAnswer(_ text: String) {
    #expect(SSDP.location(in: Data(text.utf8)) == nil)
  }

  @Test func routerAddressesAreOnlyNumericAndPlainHTTP() {
    let base = RouterURL(host: "192.168.1.1", port: 5000, path: "/desc/root.xml")
    #expect(RouterURL("http://192.168.1.1:5000/rootDesc.xml") == RouterURL(host: "192.168.1.1", port: 5000, path: "/rootDesc.xml"))
    #expect(RouterURL("/ctl/IPConn", relativeTo: base)?.description == "http://192.168.1.1:5000/ctl/IPConn")
    #expect(RouterURL("ctl", relativeTo: base)?.path == "/desc/ctl")
    for hostile in [
      "https://192.168.1.1/x", "http://router.local/x", "http://user@192.168.1.1/x", "http://192.168.1.1:0/x", "http://192.168.1.1:99999/x",
      "ftp://192.168.1.1/x", "http://192.168.1.1/a b", "//192.168.1.2/x", "file:///etc/passwd",
    ] {
      #expect(RouterURL(hostile, relativeTo: base) == nil, "\(hostile)")
    }
  }

  @Test func descriptionsLoadNothingFromOutsideAndKeepToTheirRouter() {
    let entity = #"<?xml version="1.0"?><!DOCTYPE r [<!ENTITY a "aaaa">]><root>&a;</root>"#
    #expect(RouterXML.parse(Data(entity.utf8), limit: 65536) == nil)
    #expect(RouterXML.parse(Data(#"<!doctype html><root/>"#.utf8), limit: 65536) == nil)
    let deep = String(repeating: "<a>", count: 64) + String(repeating: "</a>", count: 64)
    #expect(RouterXML.parse(Data(deep.utf8), limit: 65536) == nil)
    let many = "<r>" + String(repeating: "<a/>", count: 5000) + "</r>"
    #expect(RouterXML.parse(Data(many.utf8), limit: 65536) == nil)
    #expect(RouterXML.parse(Data("<root><a>".utf8), limit: 65536) == nil)
    #expect(RouterXML.parse(Data(repeating: 0x41, count: 200_000), limit: 128 * 1024) == nil)

    let description = """
      <root><URLBase>http://192.0.2.50:80/</URLBase><device><friendlyName>  Box  </friendlyName><serviceList>
      <service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>http://192.0.2.9/ctl</controlURL></service>
      <service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:2</serviceType><controlURL>/ctl/IP2</controlURL></service>
      </serviceList></device></root>
      """
    let location = RouterURL(host: "192.168.1.1", port: 5000, path: "/rootDesc.xml")
    let device = RouterXML.parse(Data(description.utf8), limit: 65536).flatMap { IGDDevice(description: $0, location: location) }
    // URLBase and control addresses elsewhere than the router that sent it are left out.
    #expect(device?.connections.map(\.control) == [RouterURL(host: "192.168.1.1", port: 5000, path: "/ctl/IP2")])
    #expect(device?.name == "Box")
    let none = "<root><device><serviceList><service><serviceType>urn:x</serviceType><controlURL>/c</controlURL></service></serviceList></device></root>"
    #expect(RouterXML.parse(Data(none.utf8), limit: 65536).flatMap { IGDDevice(description: $0, location: location) } == nil)
  }

  @Test func httpAnswersHaveLimits() throws {
    let ok = Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8)
    #expect(try RouterHTTP.complete(ok, limit: 100, isClosed: false)?.body == Data("hello".utf8))
    #expect(try RouterHTTP.complete(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhel".utf8), limit: 100, isClosed: false) == nil)
    #expect(throws: RouterHTTP.Problem.tooLarge) {
      _ = try RouterHTTP.complete(Data("HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n".utf8), limit: 100, isClosed: false)
    }
    let chunked = Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6;x=y\r\n world\r\n0\r\n\r\n".utf8)
    #expect(try RouterHTTP.complete(chunked, limit: 100, isClosed: false)?.body == Data("hello world".utf8))
    #expect(throws: RouterHTTP.Problem.malformed) { _ = try RouterHTTP.dechunk(Array("zz\r\nhello\r\n".utf8), limit: 100) }
    #expect(throws: RouterHTTP.Problem.tooLarge) { _ = try RouterHTTP.dechunk(Array("FFFFFF\r\n".utf8), limit: 100) }
    #expect(throws: RouterHTTP.Problem.malformed) { _ = try RouterHTTP.complete(Data("SSH-2.0-x\r\n\r\n".utf8), limit: 100, isClosed: true) }
    #expect(throws: RouterHTTP.Problem.tooLarge) {
      _ = try RouterHTTP.complete(Data(repeating: 0x41, count: RouterHTTP.headLimit + 10), limit: 100, isClosed: false)
    }
    // Without a length, the end of the connection ends it.
    #expect(try RouterHTTP.complete(Data("HTTP/1.0 200 OK\r\n\r\nabc".utf8), limit: 100, isClosed: true)?.body == Data("abc".utf8))
  }

  @Test func gatewaysAreOnlyLocalRouters() {
    #expect(Gateways.isLocalRouter("192.168.1.1"))
    #expect(Gateways.isLocalRouter("10.0.0.1"))
    #expect(Gateways.isLocalRouter("172.16.0.1"))
    for outside in ["100.64.0.1", "8.8.8.8", "172.32.0.1", "169.254.1.1", "127.0.0.1", "fe80::1", "router"] {
      #expect(!Gateways.isLocalRouter(outside), "\(outside)")
    }
    #expect(Gateways.isGlobalIPv6("2001:db8::1"))
    #expect(!Gateways.isGlobalIPv6("fd00::1"))
    #expect(!Gateways.isGlobalIPv6("fe80::1"))
    #expect(Gateways.notice(forOutside: "203.0.113.1") == nil)
  }

  #if canImport(Darwin)
  @Test func routingTableEntriesAreReadAndDamagedOnesSkipped() {
    // A default route through 192.168.1.1 on interface 4, as XNU writes it: rt_msghdr, then the destination, gateway and mask.
    var message = [UInt8](repeating: 0, count: 92)
    message[2] = 5
    message[4] = 4
    message[8] = 0x03
    message[12] = 0x07
    let destination: [UInt8] = [16, 2] + [UInt8](repeating: 0, count: 14)
    let gateway: [UInt8] = [16, 2, 0, 0, 192, 168, 1, 1] + [UInt8](repeating: 0, count: 8)
    let mask: [UInt8] = [0, 0, 0, 0]
    message += destination + gateway + mask
    message[0] = UInt8(message.count & 0xFF)
    message[1] = UInt8(message.count >> 8)
    #expect(SystemRoutes.parse(message, family: .ipv4) == [SystemRoutes.Route(gateway: "192.168.1.1", interfaceIndex: 4, isScoped: false)])
    // Too short, another version, a length that points past the end.
    #expect(SystemRoutes.parse(Array(message.prefix(50)), family: .ipv4).isEmpty)
    var other = message
    other[2] = 9
    #expect(SystemRoutes.parse(other, family: .ipv4).isEmpty)
    var long = message
    long[0] = 0xFF
    long[1] = 0x0F
    #expect(SystemRoutes.parse(long, family: .ipv4).isEmpty)
  }
  #endif

  // MARK: Helpers

  private static func mapper(_ environment: PortMappingEnvironment) async -> PortMapper {
    let mapper = PortMapper(factory: NetworkFactory())
    await mapper.use(environment)
    return mapper
  }

  private static func wish(port: UInt16) -> PortMapper.Wish {
    PortMapper.Wish(settings: PortMappingSettings(isEnabled: true), localPort: port, isListening: true, isRunning: true)
  }

  /// Routers on this device, with short waits. Whatever isn't simulated is a port where nothing answers.
  private static func environment(pcp: SimulatedPCPRouter? = nil, igd: SimulatedIGD? = nil) -> PortMappingEnvironment {
    var environment = PortMappingEnvironment()
    environment.serverPort = pcp?.port ?? (try? freeUDPPort()) ?? 9
    environment.announcePort = (try? freeUDPPort()) ?? 9
    environment.announceGroup = nil
    environment.ssdpPort = igd?.ssdpPort ?? (try? freeUDPPort()) ?? 9
    // Searches go to this device instead of the network's group, so that nothing leaves it.
    environment.ssdpGroup = "127.0.0.1"
    environment.knownDescriptions = []
    var timing = PortMappingEnvironment.Timing()
    timing.firstWait = .milliseconds(150)
    timing.attempts = 3
    timing.searchTime = .seconds(2)
    timing.httpTimeout = .seconds(4)
    timing.retries = [.seconds(1)]
    timing.renewalRetry = .seconds(1)
    timing.shortestRenewal = .milliseconds(500)
    timing.idleGrace = .zero
    timing.announcementGap = .zero
    environment.timing = timing
    environment.findRouter = { _, _, _ in RouterChoice(address: "127.0.0.1", localAddress: "127.0.0.1", interface: nil) }
    environment.findTunnelServer = { _, interface, _ in
      RouterChoice(address: "127.0.0.1", localAddress: "127.0.0.1", interface: interface, isInsideVPN: true)
    }
    environment.readsDeviceInterfaces = false
    return environment
  }

  /// A UDP port that nothing listens on now.
  private static func freeUDPPort() throws -> UInt16 {
    let socket = try UDPSocket(port: 0, queue: DispatchQueue(label: "free")) { _, _ in }
    defer { socket.close() }
    return socket.localPort
  }

  private static func eventually(within limit: Duration = .seconds(20), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
  }

  /// Says hello to the session at `address` like a peer that speaks the extension protocol and the DHT, and returns the port
  /// its extension handshake gives (BEP 10's `p`) and the one its PORT message says (BEP 5).
  private static func toldPorts(at address: PeerAddress, _ hash: Data) async throws -> (handshake: UInt16?, dht: UInt16?) {
    let channel = TCPChannel(to: address)
    defer { channel.close() }
    // What hasn't come by then isn't coming.
    let limit = channel.closeAfter(.seconds(15))
    defer { limit.cancel() }
    try await channel.open()
    try await channel.send(Handshake.ours(infoHash: hash, peerID: Data.random(count: 20), supportsV2: true).encoded())
    _ = try Handshake.decode(try await channel.receive(exactly: Handshake.length))
    var handshake: UInt16?, dht: UInt16?
    for _ in 0..<32 where handshake == nil || dht == nil {
      let length = Int(try await channel.receive(exactly: 4).uint32BE(at: 0))
      guard length > 0 else { continue }
      guard length <= PeerMessage.maximumLength else { break }
      switch try PeerMessage.decode(try await channel.receive(exactly: length)) {
      case .extended(let id, let payload) where id == 0: handshake = try ExtensionHandshake(payload: payload).listenPort
      case .port(let port): dht = port
      default: break
      }
    }
    return (handshake, dht)
  }
}

/// A policy that gives the same answer to everything, or what `answer` says.
private struct FixedPolicy: NetworkPolicy {
  let answer: @Sendable (NetworkRequest) -> NetworkDecision

  init(_ answer: @escaping @Sendable (NetworkRequest) -> NetworkDecision) { self.answer = answer }
  init(_ decision: NetworkDecision) { answer = { _ in decision } }

  func decide(_ request: NetworkRequest) -> NetworkDecision { answer(request) }
}

/// A proxy that nobody gets through, for a route that only allows a proxy.
private struct NoProxy: PeerChannelMaker {
  var identity: String { "test proxy" }
  func channel(to address: PeerAddress, for request: NetworkRequest) throws -> any PeerChannel { throw NetworkRefusal.unsupported }
}
