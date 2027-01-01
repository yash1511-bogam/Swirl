import Foundation
import TorrentCore

/// One client's cells, one after the other. Lanes of different clients run at the same time, each with its own ports.
struct Lane: Sendable {
  let harness: Harness
  let kind: ClientKind
  let number: Int
  let driver: any ClientDriver
  let creator: QBittorrent
  let helper: QBittorrent
  let manifests: [Dataset: Manifest]
  let sandboxUsed: Locked<Bool>
  /// Whether this lane's client is its copy behind the second router (`home(for:)`).
  var isHome = false

  var options: RunOptions { harness.options }
  var gateway: Gateway { harness.gateway }
  var docker: Docker { harness.docker }

  /// What a cell found out while it ran, for its result.
  struct Observation {
    var notes: [String] = []
    var swirlEncryption: Set<Bool> = []
    var clientEncryption: Set<Bool> = []
    var swirlPeers: Set<String> = []
    var swirlPeerAddresses: Set<String> = []
    /// Where Swirl learned of its peers: tracker, dht, pex, lpd, incoming, manual.
    var swirlSources: Set<String> = []
    /// Whether the connections Swirl made, those made to Swirl, and the other client's, were uTP, where they say.
    var swirlOutgoingUTP: Set<Bool> = []
    var swirlIncomingUTP: Set<Bool> = []
    var clientUTP: Set<Bool> = []
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  func run(_ cell: Cell) async -> CellResult {
    if let home = home(for: cell) { return await home.run(cell) }
    let started = ContinuousClock.now
    if let skip = Capabilities.skip(cell, placement: options.placement) {
      return CellResult(cell: cell, verdict: .skipped, reason: skip.reason, skip: skip)
    }
    let dataset = Dataset.suiting(cell)
    guard let manifest = manifests[dataset] else { return CellResult(cell: cell, verdict: .failed, reason: "No data for \(dataset.folder)") }
    let folder = options.work.appending(path: cell.id)
    var observation = Observation()
    var outcome: Result<Void, any Error> = .success(())
    var node: SwirlNodeClient?
    do {
      try prepareFolder(folder, dataset: dataset)
      node = try await transfer(cell, manifest: manifest, folder: folder, observation: &observation)
    } catch let failure as ErrorWithNode {
      node = failure.node
      outcome = .failure(failure.error)
    } catch {
      outcome = .failure(error)
    }
    let passed: Bool
    if case .success = outcome { passed = true } else { passed = false }
    // Before the relay's numbers are read, and before anything is taken apart.
    var corrupted = 0
    if cell.corruption != .none { corrupted = await corruptedCount() }
    if let node {
      let log = await node.recentLog
      if !passed, !log.isEmpty { observation.notes.append("swirl-node: \(log.suffix(3).joined(separator: " | "))") }
      await node.close()
    }
    await cleanUp(cell, folder: folder, passed: passed)
    let seconds = (ContinuousClock.now - started).inSeconds
    let bytes = manifest.entries.reduce(Int64(0)) { $0 + $1.size }
    return verdict(cell, outcome: outcome, corrupted: corrupted, observation: observation, seconds: seconds, bytes: bytes)
  }

  func verdict(_ cell: Cell, outcome: Result<Void, any Error>, corrupted: Int, observation: Observation, seconds: Double, bytes: Int64)
    -> CellResult
  {
    var notes = observation.notes
    if !observation.swirlPeers.isEmpty { notes.append("Swirl's peers: \(observation.swirlPeers.sorted().prefix(3).joined(separator: "; "))") }
    if cell.expectsFailure {
      notes.append("The relay changed \(corrupted) of Swirl's messages.")
      switch outcome {
      case .success where corrupted > 0:
        return CellResult(
          cell: cell, verdict: .missed, reason: "A deliberate \(cell.corruption.rawValue) error went unnoticed: the data arrived whole.",
          notes: notes, seconds: seconds, bytes: bytes)
      case .success:
        return CellResult(
          cell: cell, verdict: .failed, reason: "The relay changed nothing, so this run proves nothing.", notes: notes, seconds: seconds,
          bytes: bytes)
      case .failure(let error) where corrupted > 0:
        return CellResult(cell: cell, verdict: .caught, reason: String(describing: error), notes: notes, seconds: seconds, bytes: bytes)
      case .failure(let error):
        return CellResult(
          cell: cell, verdict: .failed, reason: "The relay changed nothing, and the run failed anyway: \(error)", notes: notes,
          seconds: seconds, bytes: bytes)
      }
    }
    switch outcome {
    case .success:
      return CellResult(cell: cell, verdict: .passed, notes: notes, seconds: seconds, bytes: bytes)
    case .failure(let error):
      return CellResult(cell: cell, verdict: .failed, reason: String(describing: error), notes: notes, seconds: seconds, bytes: bytes)
    }
  }

  // MARK: Setting up

  /// The lane as a holepunching cell needs it inside the network: the other side is the client's copy behind the second
  /// router, and Swirl's container is behind the first one (`site(for:)`).
  func home(for cell: Cell) -> Lane? {
    guard !isHome, cell.discovery == .holepunch, options.placement == .network, let home = Addresses.home(kind) else { return nil }
    var lane = Lane(
      harness: harness, kind: kind, number: number, driver: Clients.driver(for: harness.homeEndpoint(kind, home)), creator: creator,
      helper: helper, manifests: manifests, sandboxUsed: sandboxUsed)
    lane.isHome = true
    return lane
  }

  /// Where Swirl's container is for a cell inside the network.
  static func site(for cell: Cell) -> NodeSite {
    if cell.discovery == .holepunch { return .behindRouter }
    // Its IPv4 address goes, so that the other client can only have been found by the DHT over IPv6.
    if cell.discovery == .dht, cell.family == .v6 { return .ipv6Only }
    return .open
  }

  func prepareFolder(_ folder: URL, dataset: Dataset) throws {
    let fm = FileManager.default
    try? fm.removeItem(at: folder)
    for part in ["seed", "receive", "swirl", "helper"] {
      try fm.createDirectory(at: folder.appending(path: part), withIntermediateDirectories: true)
    }
    // On APFS this is a clone: instant, and the sender may change its copy without touching the dataset.
    try fm.copyItem(at: harness.store.payload(of: dataset), to: folder.appending(path: "seed").appending(path: dataset.payloadName))
  }

  /// Paths as a container sees them.
  func inside(_ cell: Cell, _ part: String) -> String { "/work/\(cell.id)/\(part)" }

  /// Paths as Swirl sees them.
  func swirlPath(_ cell: Cell, _ part: String) -> String {
    options.placement == .host ? options.work.appending(path: cell.id).appending(path: part).path : inside(cell, part)
  }

  /// The trackers that the other client is given, inside the network.
  func clientTrackers(_ cell: Cell) -> [String] {
    let host = cell.family == .v6 ? "[\(Addresses.trackerV6)]" : Addresses.trackerV4
    switch cell.discovery {
    case .tracker, .privateTracker: return ["http://\(host):\(Addresses.trackerPort)/announce"]
    case .udpTracker: return ["udp://\(host):\(Addresses.trackerPort)"]
    default: return []
    }
  }

  /// The tracker that Swirl is given. On the Mac it goes through the gateway, which reaches the IPv6 tracker over IPv6.
  func swirlTracker(_ cell: Cell) -> String? {
    guard [.tracker, .udpTracker, .privateTracker].contains(cell.discovery) else { return nil }
    let scheme = cell.discovery == .udpTracker ? "udp" : "http"
    let path = cell.discovery == .udpTracker ? "" : "/announce"
    if options.placement == .host {
      return "\(scheme)://127.0.0.1:\(cell.family == .v6 ? Addresses.doorTrackerV6 : Addresses.doorTrackerV4)\(path)"
    }
    return clientTrackers(cell).first
  }

  /// Web seeds for the other client, inside the network: the sender's own copy of the data, through nginx.
  func clientWebSeeds(_ cell: Cell) -> [String] {
    guard cell.discovery == .webSeed else { return [] }
    let host = cell.family == .v6 ? "[\(Addresses.webSeedV6)]" : Addresses.webSeedV4
    return ["http://\(host)/work/\(cell.id)/seed/"]
  }

  /// The same web seed as Swirl reaches it: through the gateway on the Mac.
  func swirlWebSeeds(_ cell: Cell) -> [String] {
    guard cell.discovery == .webSeed else { return [] }
    guard options.placement == .host else { return clientWebSeeds(cell) }
    return ["http://127.0.0.1:\(Addresses.doorWebSeed)/work/\(cell.id)/seed/"]
  }

  /// Makes the relays of this cell and says where Swirl reaches the other client.
  func connectRelays(_ cell: Cell) async throws -> PeerEndpoint {
    let ports = Addresses.lanePorts(number)
    let swirlPort = Addresses.swirlPort(number)
    for port in [ports.v4, ports.v6, swirlPort] { try await gateway.remove(port: port) }
    let client = Addresses.client(kind)
    let target = cell.family == .v6 ? "[\(client.v6)]:\(Addresses.peerPort)" : "\(client.v4):\(Addresses.peerPort)"
    let port = cell.family == .v6 ? ports.v6 : ports.v4
    switch options.placement {
    case .host:
      try await gateway.relay(port: port, to: target, listen: .door, swirl: .listener, corrupt: cell.corruption)
      // Swirl's face: peers that find it through a tracker connect to the gateway, which leads to Swirl on the Mac.
      try await gateway.relay(port: swirlPort, to: "host.docker.internal:\(swirlPort)", listen: .inside, swirl: .target, corrupt: cell.corruption)
      // uTP goes the same ways, as datagrams on the same ports.
      if cell.transport == .utp {
        try await gateway.relay(port: port, to: target, listen: .door, swirl: .listener, udp: true)
        try await gateway.relay(port: swirlPort, to: "host.docker.internal:\(swirlPort)", listen: .inside, swirl: .target, udp: true)
      }
      return PeerEndpoint(host: "127.0.0.1", port: port)
    case .network:
      guard cell.corruption != .none else { return PeerEndpoint(host: cell.family == .v6 ? client.v6 : client.v4, port: Addresses.peerPort) }
      try await gateway.relay(port: port, to: target, listen: .inside, swirl: .listener, corrupt: cell.corruption)
      return PeerEndpoint(host: cell.family == .v6 ? Addresses.gatewayV6 : Addresses.gatewayV4, port: port)
    }
  }

  func makeTorrent(_ cell: Cell, dataset: Dataset, folder: URL) async throws -> Data {
    let trackers = clientTrackers(cell)
    switch cell.direction {
    case .swirlSends:
      // Who shares makes the torrent: Swirl's own maker, so that the others check it.
      let source = folder.appending(path: "seed").appending(path: dataset.payloadName)
      var creation = TorrentCreator.Options()
      creation.format =
        switch cell.format {
        case .v1: .v1
        case .v2: .v2
        case .hybrid: .hybrid
        }
      creation.pieceLength = cell.pieceLength
      creation.trackerTiers = trackers.isEmpty ? [] : [trackers]
      creation.createdBy = "Swirl interop"
      creation.creationDate = nil
      creation.isPrivate = cell.discovery == .privateTracker
      // Lanes run at the same time, and the same data in two of them mustn't become one swarm.
      creation.source = cell.id
      let options = creation
      let made = try await Task.detached(priority: .utility) { try TorrentCreator().create(from: source, options: options) }.value
      // The web seeds go in outside the info dictionary, as any tool would add them, so the hash stays the cell's.
      return try cell.discovery == .webSeed ? Torrents.withWebSeeds(made, clientWebSeeds(cell)) : made
    case .swirlReceives:
      // libtorrent's, through qBittorrent, so that what Swirl reads wasn't made by Swirl.
      return try await creator.createTorrent(
        sourcePath: "\(inside(cell, "seed"))/\(dataset.payloadName)", format: cell.format, pieceLength: cell.pieceLength, trackers: trackers,
        webSeeds: clientWebSeeds(cell), source: cell.id, isPrivate: cell.discovery == .privateTracker)
    }
  }

  // MARK: The transfer

  /// Everything from the first setting to the data that arrived. Throws what went wrong.
  func transfer(_ cell: Cell, manifest: Manifest, folder: URL, observation: inout Observation) async throws -> SwirlNodeClient {
    try await driver.removeAll()
    try await docker.shape(kind, cell.line)
    if cell.interruption != .none || cell.line == .breaks || (cell.line == .clean && mustBeSeenConnected(cell)) { try await pace(cell) }
    try await driver.apply(ClientSettings(for: cell))
    let swirlConnects: PeerEndpoint
    if cell.proxy == nil {
      swirlConnects = try await connectRelays(cell)
    } else {
      // The other client's own address, which the proxy reaches inside the network (Lane+Proxy.swift).
      swirlConnects = PeerEndpoint(host: Addresses.client(kind).v4, port: Addresses.peerPort)
      if cell.proxy == .https { try await waitForProxyAuthority() }
    }

    let launch: SwirlLaunch =
      options.placement == .host
      ? .host(executable: options.nodeExecutable, sandboxed: options.sandbox)
      : .network(image: options.swirlImage, lane: number, workFolder: options.work, site: Self.site(for: cell))
    let (node, sandboxed) = try await SwirlNodeClient.launch(launch)
    if sandboxed { sandboxUsed.value = true }
    do {
      try await exchange(cell, node: node, manifest: manifest, folder: folder, swirlConnects: swirlConnects, observation: &observation)
    } catch {
      // The node is closed by the caller; the error is what counts.
      throw ErrorWithNode(node: node, error: error)
    }
    return node
  }

  struct ErrorWithNode: Error, CustomStringConvertible {
    let node: SwirlNodeClient
    let error: any Error
    var description: String { String(describing: error) }
  }

  func exchange(
    _ cell: Cell, node: SwirlNodeClient, manifest: Manifest, folder: URL, swirlConnects: PeerEndpoint, observation: inout Observation
  ) async throws {
    var start = NodeRequest(id: 0, command: .start)
    // A private torrent has everything else on, which it mustn't use (BEP 27); on the Mac that would reach past the network.
    let others = cell.discovery == .privateTracker && options.placement == .network
    start.configuration = NodeConfiguration(
      listenPort: Addresses.swirlPort(number), encryption: cell.swirlEncryption ?? cell.encryption, dht: cell.discovery == .dht || others,
      pex: cell.discovery == .pex || cell.discovery == .holepunch || others,
      lpd: cell.discovery == .lpd || others, directory: swirlPath(cell, "swirl"), utp: cell.transport == .utp, proxy: nodeProxy(cell))
    let started = try await node.send(start, timeout: .seconds(60))
    // Nothing comes in through a proxy, so Swirl may not listen then.
    if cell.proxy == nil, started.listenPort != Addresses.swirlPort(number) {
      throw Failure("Swirl listens on \(started.listenPort ?? 0), not on \(Addresses.swirlPort(number))")
    }

    let dataset = manifest.dataset
    let torrent = try await makeTorrent(cell, dataset: dataset, folder: folder)
    let metainfo = try Metainfo(data: torrent)
    let key = TorrentKey(metainfo.info.infoHashes)
    // Swirl takes web seeds at private addresses only from people, not from torrents, so it's given the web seed by hand.
    let swirlTorrent = torrent
    let magnet = MagnetLink.magnetURI(for: metainfo.info, trackers: clientTrackers(cell))
    // Some of the files only, for a link to part of the torrent (BEP 53).
    let selection = cell.start == .magnetPart ? Self.selection(of: metainfo.info) : nil
    var partLink = try MagnetLink(magnet)
    partLink.selectedFiles = selection
    let link = selection == nil ? magnet : partLink.uri
    let bytes = manifest.entries.reduce(Int64(0)) { $0 + $1.size }
    let timeout = Self.timeout(for: cell, bytes: bytes, files: manifest.entries.count)

    // The sender first, with its data checked.
    let swirlID: String
    switch cell.direction {
    case .swirlSends:
      var add = NodeRequest(id: 0, command: .addTorrent)
      add.torrent = swirlTorrent
      add.savePath = swirlPath(cell, "seed")
      swirlID = try await node.send(add).torrentID ?? key.hashes.id.rawValue
      try await waitForSwirl(node, swirlID, "to find its data", timeout: timeout) { $0.isComplete && $0.activity == "seeding" }
      try await addSwirlTracker(cell, node: node, id: swirlID)
      try await driver.add(cell.start == .torrentFile ? .file(torrent) : .magnet(link), id: key, savePath: inside(cell, "receive"), paused: false)
    case .swirlReceives:
      try await driver.add(.file(torrent), id: key, savePath: inside(cell, "seed"), paused: false)
      try await waitForSender(key, timeout: timeout)
      try await driver.share(key)
      var add = NodeRequest(id: 0, command: cell.start == .torrentFile ? .addTorrent : .addMagnet)
      if cell.start == .torrentFile { add.torrent = swirlTorrent } else { add.magnet = link }
      add.savePath = swirlPath(cell, "receive")
      swirlID = try await node.send(add).torrentID ?? key.hashes.id.rawValue
      try await addSwirlTracker(cell, node: node, id: swirlID)
    }
    if cell.proxy == .stopped {
      return try await expectNothingAroundTheProxy(node, swirlID: swirlID, swirlConnects: swirlConnects, observation: &observation)
    }
    switch cell.discovery {
    case .direct:
      try await addPeer(node, swirlID, swirlConnects)
    case .webSeed:
      // Swirl receives from the web server alone; as the sender, it joins the web server for the other client.
      if cell.direction == .swirlSends { try await addPeer(node, swirlID, swirlConnects) } else { try await addSwirlWebSeed(cell, node: node, id: swirlID) }
    case .tracker, .udpTracker, .privateTracker:
      // A tracker only tells about those who announced before. Once Swirl did, the other client asks again.
      try await waitForSwirl(node, swirlID, "to reach the tracker", timeout: .seconds(60)) { $0.trackers.contains { $0.state == "working" } }
      try await driver.reannounce(key)
      if options.placement == .host {
        observation.notes.append("Swirl is on the Mac: the other client connects to it through the gateway, not the other way.")
      }
    case .pex:
      // The helper knows both and tells each about the other; neither is told about the other directly.
      try await helper.add(.file(torrent), id: key, savePath: inside(cell, "helper"), paused: false)
      try await addPeer(node, swirlID, PeerEndpoint(host: cell.family == .v6 ? Addresses.helper.v6 : Addresses.helper.v4, port: Addresses.peerPort))
      let client = Addresses.client(kind)
      try await helper.connect(key, to: cell.family == .v6 ? "[\(client.v6)]:\(Addresses.peerPort)" : "\(client.v4):\(Addresses.peerPort)")
    case .holepunch:
      // Both are behind routers that let nothing in. Each reaches the helper by itself, which tells each about the other
      // and introduces them when one asks (BEP 55); the helper can't reach either.
      try await helper.add(.file(torrent), id: key, savePath: inside(cell, "helper"), paused: false)
      try await waitForHelper(key)
      try await addPeer(node, swirlID, PeerEndpoint(host: Addresses.helper.v4, port: Addresses.peerPort))
      try await driver.connect(key, to: "\(Addresses.helper.v4):\(Addresses.peerPort)")
    case .dht, .lpd:
      break
    }

    defer {
      if cell.discovery == .pex || cell.discovery == .holepunch { Task { [helper] in try? await helper.remove(key) } }
    }
    try await watch(cell, node: node, swirlID: swirlID, key: key, timeout: timeout, observation: &observation)
    // Found by what the cell is about, and nothing else: inside the network, Swirl was connected to the other client itself.
    if mustBeSeenConnected(cell) {
      let client = Addresses.client(kind)
      guard observation.swirlPeerAddresses.contains(where: { $0.hasPrefix("\(client.v4):") || $0.hasPrefix("[\(client.v6)]:") }) else {
        throw Failure("Swirl was never connected to \(kind.displayName) itself; \(Capabilities.discoveryName(cell.discovery)) didn't bring them together")
      }
    }
    if cell.discovery == .privateTracker { try await checkPrivacy(observation, key: key) }
    // Neither router lets anything in unasked, so a connection with the other client at its router's address was punched.
    if options.placement == .network, cell.discovery == .holepunch {
      guard observation.swirlPeerAddresses.contains(where: { $0.hasPrefix("\(Addresses.router2WAN):") }) else {
        throw Failure("Swirl was never connected to \(kind.displayName) behind the second router; holepunching didn't bring them together")
      }
    }

    if cell.discovery == .webSeed, cell.direction == .swirlReceives, !observation.swirlPeerAddresses.isEmpty {
      throw Failure("Swirl had peers, so the data didn't come from the web seed alone")
    }

    // The data, file by file, by hash: with a link to part of the torrent, the files it named, and none of the others whole.
    let problems = ContentStore.compare(
      manifest, receivedIn: folder.appending(path: "receive"), only: selection.map { Self.selectedPaths($0, of: metainfo.info) })
    guard problems.isEmpty else { throw Failure("What arrived differs: \(problems.joined(separator: ", "))") }
    try checkEncryption(cell, observation)
    try checkTransport(cell, &observation)
    if observation.swirlEncryption.isEmpty { observation.notes.append("The connection was over before Swirl's status showed it.") }
    if cell.family == .v6, options.placement == .host {
      observation.notes.append("IPv6 between the gateway and \(kind.displayName); Swirl on the Mac reaches the gateway over IPv4.")
    }
    if cell.proxy != nil { try await downloadThroughProxy(cell, node: node, folder: folder, dataset: dataset, observation: &observation) }
  }

  func addPeer(_ node: SwirlNodeClient, _ id: String, _ address: PeerEndpoint) async throws {
    var peer = NodeRequest(id: 0, command: .addPeer)
    peer.torrentID = id
    peer.host = address.host
    peer.port = address.port
    try await node.send(peer)
  }

  func addSwirlTracker(_ cell: Cell, node: SwirlNodeClient, id: String) async throws {
    guard let url = swirlTracker(cell) else { return }
    // Swirl takes trackers at private addresses only from people, not from torrents: like this.
    var tracker = NodeRequest(id: 0, command: .addTracker)
    tracker.torrentID = id
    tracker.url = url
    try await node.send(tracker)
  }

  /// The web seed as Swirl reaches it, given the way a person gives it, since it's at a private address.
  func addSwirlWebSeed(_ cell: Cell, node: SwirlNodeClient, id: String) async throws {
    guard let url = swirlWebSeeds(cell).first else { return }
    var seed = NodeRequest(id: 0, command: .addWebSeed)
    seed.torrentID = id
    seed.url = url
    try await node.send(seed)
  }

  /// Waits for the receiver, pausing one side on the way or breaking the line, as the cell says.
  func watch(_ cell: Cell, node: SwirlNodeClient, swirlID: String, key: TorrentKey, timeout: Duration, observation: inout Observation)
    async throws
  {
    let deadline = ContinuousClock.now + timeout
    var paused = false
    var broken = false
    var severed = false
    var lastProgress = -1.0
    var lastChange = ContinuousClock.now
    while ContinuousClock.now < deadline {
      let swirl = try await swirlStatus(node, swirlID)
      for peer in swirl.peers {
        observation.swirlPeerAddresses.insert(peer.address)
        observation.swirlSources.insert(peer.source)
        observation.swirlEncryption.insert(peer.isEncrypted)
        if let isUTP = peer.isUTP {
          if peer.isIncoming { observation.swirlIncomingUTP.insert(isUTP) } else { observation.swirlOutgoingUTP.insert(isUTP) }
        }
        observation.swirlPeers.insert("\(peer.address) \(peer.client) via \(peer.source)\(peer.isIncoming ? ", incoming" : "")")
      }
      if let error = swirl.errorMessage { throw Failure("Swirl: \(error)") }
      let client = try await driver.status(key)
      for peer in client?.peers ?? [] {
        if let encrypted = peer.isEncrypted { observation.clientEncryption.insert(encrypted) }
        if let isUTP = peer.isUTP { observation.clientUTP.insert(isUTP) }
      }
      if let error = client?.error { throw Failure(error) }

      let progress: Double
      let done: Bool
      switch cell.direction {
      case .swirlSends:
        progress = client?.progress ?? 0
        done = client?.isComplete == true
      case .swirlReceives:
        progress = swirl.progress
        done = swirl.isComplete
        if swirl.hashFailures > 0, cell.corruption == .none {
          observation.notes.append("Swirl found \(swirl.hashFailures) pieces that failed their check.")
        }
      }
      if done {
        // A pause or a break that never came would make a pass that measured nothing.
        if cell.interruption != .none, !paused { throw Failure("The transfer was over before the pause at a third") }
        if cell.line == .breaks, !severed { throw Failure("The transfer was over before the line broke") }
        return
      }
      if progress > lastProgress {
        lastProgress = progress
        lastChange = .now
      } else if cell.expectsFailure, ContinuousClock.now - lastChange > .seconds(45) {
        throw Failure("Nothing moved for 45 seconds, at \(Int(progress * 100)) %")
      }

      if cell.interruption != .none, !paused, progress >= 1.0 / 3 {
        paused = true
        try await pauseAndContinue(cell, node: node, swirlID: swirlID, key: key, observation: &observation)
      }
      if cell.line == .breaks, !broken, progress >= 0.2 {
        broken = true
        // The cable is out for a while; connections stall and have to recover.
        try await docker.shape(kind, .breaks)
        for command in Lines.cut { _ = try await docker.exec(Addresses.linkService(kind), command) }
        try await Task.sleep(for: .seconds(8))
        try await docker.shape(kind, .breaks)
        try await pace(cell)
        observation.notes.append("The line was cut for 8 seconds at \(Int(progress * 100)) %.")
      }
      if cell.line == .breaks, !severed, progress >= 0.6 {
        severed = true
        // Every connection between them is reset at once: by the gateway where its relays carry them, and inside the network
        // from the other client's side, where the kernel closes connections on request (CONFIG_INET_DIAG_DESTROY).
        let ports = Addresses.lanePorts(number)
        for port in [ports.v4, ports.v6, Addresses.swirlPort(number)] { try await gateway.sever(port: port) }
        var reset = options.placement == .host
        if options.placement == .network {
          let addresses = Addresses.swirlInside(number)
          for address in [addresses.v4, "[\(addresses.v6)]"] {
            // A kernel without the means to close them answers with an error, which only means that nothing was reset.
            let closed = (try? await docker.exec(Addresses.linkService(kind), Lines.reset(address))) ?? ""
            if !closed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reset = true }
          }
        }
        observation.notes.append(
          reset
            ? "All connections were reset at \(Int(progress * 100)) %."
            : "No connection could be reset at \(Int(progress * 100)) %: none was open, or this kernel doesn't close them on request.")
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("The transfer didn't finish in \(Int(timeout.inSeconds)) seconds; it got to \(Int(max(lastProgress, 0) * 100)) %")
  }

  func pauseAndContinue(_ cell: Cell, node: SwirlNodeClient, swirlID: String, key: TorrentKey, observation: inout Observation) async throws {
    let swirlPauses = (cell.interruption == .receiverPauses) == (cell.direction == .swirlReceives)
    var request = NodeRequest(id: 0, command: .pause)
    request.torrentID = swirlID
    if swirlPauses { try await node.send(request) } else { try await driver.pause(key) }
    func receiverProgress() async throws -> Double {
      switch cell.direction {
      case .swirlReceives: try await swirlStatus(node, swirlID).progress
      case .swirlSends: try await driver.status(key)?.progress ?? 0
      }
    }
    try await Task.sleep(for: .seconds(3))
    let before = try await receiverProgress()
    try await Task.sleep(for: .seconds(4))
    let after = try await receiverProgress()
    // Blocks that were on their way may still land; more than that means the pause didn't stop anything.
    if after - before > 0.05 {
      throw Failure("The transfer went on while \(swirlPauses ? "Swirl" : kind.displayName) was paused: \(Int(before * 100)) % to \(Int(after * 100)) %")
    }
    request.command = .resume
    if swirlPauses { try await node.send(request) } else { try await driver.resume(key) }
    observation.notes.append("\(swirlPauses ? "Swirl" : kind.displayName) paused at \(Int(before * 100)) % and continued.")
  }

  /// Swirl connects only the cell's way (`NodeConfiguration.utp`), and with TCP alone it answers no uTP. The other client is
  /// only told to allow uTP, so a TCP connection that it made is noted, not failed.
  func checkTransport(_ cell: Cell, _ observation: inout Observation) throws {
    guard cell.transport == .utp else {
      if observation.swirlOutgoingUTP.contains(true) || observation.swirlIncomingUTP.contains(true) {
        throw Failure("Swirl had a uTP connection, although it uses TCP alone in this cell")
      }
      return
    }
    if observation.swirlOutgoingUTP.contains(false) { throw Failure("Swirl connected by TCP, although the cell is about uTP") }
    if !observation.swirlOutgoingUTP.contains(true), !observation.swirlIncomingUTP.contains(true) {
      observation.notes.append("The connection was over before Swirl's status showed uTP.")
    }
    if observation.swirlIncomingUTP.contains(false) || observation.clientUTP.contains(false) {
      observation.notes.append("\(kind.displayName) also connected by TCP.")
    }
  }

  func checkEncryption(_ cell: Cell, _ observation: Observation) throws {
    let swirl = cell.swirlEncryption ?? cell.encryption
    if swirl == .required || cell.encryption == .required {
      if observation.swirlEncryption.contains(false) || observation.clientEncryption.contains(false) {
        let who = swirl == cell.encryption ? "both require it" : swirl == .required ? "Swirl requires it" : "\(kind.displayName) requires it"
        throw Failure("A connection wasn't encrypted, although \(who)")
      }
    }
    if swirl == .off, observation.swirlEncryption.contains(true) { throw Failure("Swirl's connection was encrypted, although it's off") }
  }

  /// A private torrent's peers come from its tracker alone (BEP 27): none from the DHT, peer exchange or Local Peer
  /// Discovery, which are all on, and Swirl asks the DHT nothing about it, which the network's router writes down.
  func checkPrivacy(_ observation: Observation, key: TorrentKey) async throws {
    let elsewhere = observation.swirlSources.intersection(["dht", "pex", "lpd"])
    guard elsewhere.isEmpty else {
      throw Failure("Swirl took peers of a private torrent from \(elsewhere.sorted().joined(separator: " and ")) (BEP 27)")
    }
    guard options.placement == .network else { return }
    let swirl = Addresses.swirlInside(number)
    let hosts = ["\"host\": \"\(swirl.v4)\"", "\"host\": \"\(swirl.v6)\""]
    let hashes = key.names.map { "\"info_hash\": \"\($0)\"" }
    let asked = await docker.logs("dht-router", tail: 5_000).split(separator: "\n").contains { line in
      hosts.contains { line.contains($0) } && hashes.contains { line.contains($0) }
    }
    if asked { throw Failure("Swirl asked the DHT about a private torrent (BEP 27)") }
  }

  // MARK: Waiting

  func swirlStatus(_ node: SwirlNodeClient, _ id: String) async throws -> NodeStatus {
    var request = NodeRequest(id: 0, command: .status)
    request.torrentID = id
    guard let status = try await node.send(request, timeout: .seconds(30)).status else { throw Failure("Swirl sent no status") }
    return status
  }

  func waitForSwirl(_ node: SwirlNodeClient, _ id: String, _ what: String, timeout: Duration, _ ready: (NodeStatus) -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    var last: NodeStatus?
    while ContinuousClock.now < deadline {
      let status = try await swirlStatus(node, id)
      if let error = status.errorMessage { throw Failure("Swirl: \(error)") }
      if ready(status) { return }
      last = status
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("Swirl took too long \(what) (\(last?.activity ?? "?"), \(Int((last?.progress ?? 0) * 100)) %)")
  }

  /// Waits until the helper has the torrent, so that a client that connects to it for the torrent isn't turned away.
  func waitForHelper(_ key: TorrentKey) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while ContinuousClock.now < deadline {
      if try await helper.status(key) != nil { return }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("The helper took too long to take the torrent")
  }

  /// Waits until the other client found its data. One that didn't start checking by itself is asked to.
  func waitForSender(_ key: TorrentKey, timeout: Duration) async throws {
    do {
      try await waitForClient(key, "to find its data", timeout: .seconds(20)) { $0.isComplete }
    } catch is Failure {
      if let status = try await driver.status(key), status.isChecking {
        try await waitForClient(key, "to check its data", timeout: timeout) { $0.isComplete }
        return
      }
      try await driver.verify(key)
      try await waitForClient(key, "to check its data again", timeout: timeout) { $0.isComplete }
    }
  }

  func waitForClient(_ key: TorrentKey, _ what: String, timeout: Duration, _ ready: (ClientTorrent) -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    var last: ClientTorrent?
    while ContinuousClock.now < deadline {
      if let status = try await driver.status(key) {
        if let error = status.error { throw Failure(error) }
        if ready(status) { return }
        last = status
      }
      try await Task.sleep(for: .milliseconds(250))
    }
    throw Failure("\(kind.displayName) took too long \(what) (\(last?.state ?? "doesn't know the torrent"), \(Int((last?.progress ?? 0) * 100)) %)")
  }

  /// Enough for the data at a slow pace, and more for a bad line or many files.
  static func timeout(for cell: Cell, bytes: Int64, files: Int) -> Duration {
    if cell.expectsFailure { return .seconds(90) }
    let perSecond: Double =
      switch cell.line {
      case .clean: cell.interruption == .none ? 4_000_000 : 1_000_000
      case .loss, .delay, .reorder: 400_000
      case .slow: 150_000
      case .breaks: 250_000
      }
    var seconds = 120 + Double(bytes) / perSecond + Double(files) / 50
    if cell.line == .breaks { seconds += 300 }
    // Peer exchange goes once a minute, Local Peer Discovery and the DHT announce every few minutes, and a punch waits for
    // both sides to give up on the direct way first.
    if [.dht, .pex, .lpd, .holepunch].contains(cell.discovery) { seconds += 300 }
    return .seconds(min(seconds, 3_600))
  }

  /// For a link to part of the torrent: every seventh of its files, counted as the torrent lists them (BEP 53).
  static func selection(of info: TorrentInfo) -> Set<Int> {
    Set(info.files.filter { !$0.isPadding }.enumerated().compactMap { $0.offset % 7 == 0 ? $0.element.index : nil })
  }

  /// The paths of the files a selection names, and of those that share no piece with them, which mustn't arrive whole.
  static func selectedPaths(_ selection: Set<Int>, of info: TorrentInfo) -> (named: Set<String>, apart: Set<String>) {
    let layout = StorageLayout(info: info), content = info.files.filter { !$0.isPadding }
    var shared = Set<Int>()
    for file in content where selection.contains(file.index) {
      if let range = layout.pieceRange(ofFile: file.index) { shared.formUnion(range) }
    }
    var named = Set<String>(), apart = Set<String>()
    for file in content {
      if selection.contains(file.index) {
        named.insert(file.relativePath)
      } else if let range = layout.pieceRange(ofFile: file.index), !range.contains(where: { shared.contains($0) }) {
        apart.insert(file.relativePath)
      }
    }
    return (named, apart)
  }

  /// Whether the cell is about how the two find each other, which only shows while they're connected: on a line at full speed,
  /// it's all over between two looks at Swirl's status.
  func mustBeSeenConnected(_ cell: Cell) -> Bool {
    options.placement == .network && [.tracker, .udpTracker, .dht, .pex, .lpd, .privateTracker].contains(cell.discovery)
  }

  /// Slows a clean line just enough, both ways, that a pause or a break lands in the middle of the transfer, or that it's seen.
  func pace(_ cell: Cell) async throws {
    for command in Lines.paced(cell.line == .breaks ? "4mbit" : "16mbit") {
      let result = try await Command.run(
        ["docker", "compose", "--project-name", Docker.project, "--file", docker.composeFile.path, "exec", "-T", Addresses.linkService(kind)]
          + command, environment: docker.environment, timeout: .seconds(30))
      if result.status != 0, !command.contains("del") { throw Failure("\(command.joined(separator: " ")) failed: \(result.errors)") }
    }
  }

  // MARK: Afterwards

  func corruptedCount() async -> Int {
    let ports = Addresses.lanePorts(number)
    let mine = Set([Int(ports.v4), Int(ports.v6), Int(Addresses.swirlPort(number))])
    let relays = (try? await gateway.relays()) ?? []
    return relays.filter { mine.contains($0.port) }.reduce(0) { $0 + ($1.corrupted ?? 0) }
  }

  func cleanUp(_ cell: Cell, folder: URL, passed: Bool) async {
    _ = try? await driver.removeAll()
    let ports = Addresses.lanePorts(number)
    for port in [ports.v4, ports.v6, Addresses.swirlPort(number)] { try? await gateway.remove(port: port) }
    try? await docker.shape(kind, .clean)
    // A failure's files stay for a look, except the data, which is the dataset's anyway.
    if passed && !options.keepWork {
      try? FileManager.default.removeItem(at: folder)
    } else if !options.keepWork {
      try? FileManager.default.removeItem(at: folder.appending(path: "seed"))
    }
  }
}

extension Duration {
  var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
