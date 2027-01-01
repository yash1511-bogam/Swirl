import Foundation
import OSLog
import Synchronization

/// What a node keeps for its next start: its ID, the outside address the ID was made for, and the nodes it knew.
struct DHTFamilyState: Sendable, Codable, Hashable {
  var id: Data?
  var address: String?
  var nodes: [DHTContact]
  /// Addresses without an ID, as earlier versions saved them. The first search starts from them.
  var seeds: [PeerAddress]

  init(id: Data? = nil, address: String? = nil, nodes: [DHTContact] = [], seeds: [PeerAddress] = []) {
    self.id = id
    self.address = address
    self.nodes = nodes
    self.seeds = seeds
  }

  private enum CodingKeys: String, CodingKey { case id, address, nodes, seeds }

  /// What's missing or unreadable is empty: a damaged save only costs a slower start.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? container.decodeIfPresent(Data.self, forKey: .id)) ?? nil
    address = (try? container.decodeIfPresent(String.self, forKey: .address)) ?? nil
    nodes = (try? container.decodeIfPresent([DHTContact].self, forKey: .nodes)) ?? []
    seeds = (try? container.decodeIfPresent([PeerAddress].self, forKey: .seeds)) ?? []
  }
}

/// A node of the Mainline DHT (BEP 5) for one kind of address: it finds peers for info hashes without trackers, and answers
/// other nodes so that the network stays healthy. `MainlineDHT` runs one for IPv4 and one for IPv6 (BEP 32).
///
/// Its parts each have a file: the routing table (`RoutingTable.swift`), searches (`DHTSearch.swift`), the peers it keeps
/// for others (`PeerStore.swift`), IDs, votes, tokens and limits (`NodeSecurity.swift`), and the messages (`KRPC.swift`).
actor DHTNode {
  enum Reply: Sendable {
    case answer(KRPCResponse)
    /// An error came back: the node is there, but didn't answer.
    case refused
    case silence
  }

  struct Pending {
    var continuation: CheckedContinuation<Reply, Never>
    var address: PeerAddress
  }

  static let bootstrapHosts: [(String, UInt16)] = [
    ("router.bittorrent.com", 6881), ("dht.transmissionbt.com", 6881),
    ("router.utorrent.com", 6881), ("dht.libtorrent.org", 25401),
  ]
  /// How many nodes a search asks at once.
  static let alpha = 8
  static let queryTimeout: Duration = .seconds(3)
  static let maintenanceInterval: Duration = .seconds(60)
  /// Messages that may wait to be read. More are dropped, as if they had been lost: a flood mustn't pile up.
  static let inboxLimit = 512
  /// Good nodes below which the table is filled again.
  static let wantedNodes = 8
  /// Unanswered questions only count against a node while others answered lately. Otherwise the way out is more likely
  /// gone than the node (BEP 45).
  static let silence: Duration = .seconds(60)
  /// The ID follows the outside address at most this often, so that nobody can make it change again and again.
  static let idChangeInterval: Duration = .seconds(10 * 60)
  /// Addresses asked whether they're nodes, such as from PORT messages: at once, and each how often.
  static let pingLimit = 16
  static let pingInterval: Duration = .seconds(10 * 60)
  /// Answers that wait for the other node's contacts at once (BEP 32's `want`).
  static let siblingLimit = 32
  static let cachedTargets = 64

  let family: AddressFamily
  let clock: DHTClock
  let routers: [(String, UInt16)]
  /// Whether it was given its ID, which then never changes.
  let hasFixedID: Bool
  /// Its own ID, which follows the outside address (BEP 42).
  private(set) var nodeID: Data
  var table: RoutingTable
  var link: (any DHTLink)?
  /// Whether it took the link's messages itself, rather than having them handed over.
  var receivesItself = false
  var pending: [Data: Pending] = [:]
  var store = PeerStore()
  var tokens: TokenKeeper
  var limiter = QueryLimiter()
  var votes = AddressVotes()
  /// The outside address the ID was made for, and when the ID last changed.
  var idAddress: String?
  var idChanged: Duration?
  var showsVersion = true
  private(set) var isReadOnly = false
  private(set) var isRunning = false
  weak var sibling: DHTNode?
  var nearestCache: [Data: [DHTContact]] = [:]
  var cacheOrder: [Data] = []
  var pinged: [PeerAddress: Duration] = [:]
  var pings = 0
  var siblingAnswers = 0
  var lastAnswer: Duration?
  /// Saved addresses without an ID, which the first search starts from.
  var seeds: [PeerAddress] = []
  var nextFill: Duration = .zero
  var fillPause: Duration = .seconds(60)
  var filling: Task<Void, Never>?
  var maintenance: Task<Void, Never>?
  var inbox: Task<Void, Never>?
  let feed = Mutex<AsyncStream<(Data, PeerAddress)>.Continuation?>(nil)
  let logger = Logger(subsystem: "Swirl", category: "DHT")

  init(family: AddressFamily = .ipv4, nodeID: Data? = nil, routers: [(String, UInt16)] = DHTNode.bootstrapHosts, clock: DHTClock = .continuous) {
    let id = nodeID.flatMap { $0.count == 20 ? Data($0) : nil } ?? Data.random(count: 20)
    self.family = family
    self.clock = clock
    self.routers = routers
    hasFixedID = nodeID?.count == 20
    self.nodeID = id
    table = RoutingTable(ownID: id, family: family)
    tokens = TokenKeeper(now: clock.now())
  }

  var nodeCount: Int { table.count }
  func goodNodeCount() -> Int { table.goodCount(at: clock.now()) }

  // MARK: Starting and stopping

  /// Starts the node from bare addresses, such as for the fuzzer.
  func start(on link: any DHTLink, knownNodes: [PeerAddress]) {
    start(on: link, saved: DHTFamilyState(seeds: knownNodes))
  }

  /// Starts the node on `link`, or without one until it has one. What it knew before goes into the table at once, to be
  /// checked: searches can start from it right away, long before any public entry point answered.
  func start(on link: (any DHTLink)?, saved: DHTFamilyState?, receivesItself: Bool = true) {
    guard !isRunning else { return move(to: link, receivesItself: receivesItself) }
    isRunning = true
    let now = clock.now()
    if let saved {
      if !hasFixedID, let id = saved.id, id.count == 20 { adopt(id, madeFor: saved.address) }
      for contact in saved.nodes.prefix(RoutingTable.saveLimit) where contact.address.family == family {
        table.heard(contact.id, at: contact.address, answered: false, now: now, fits: NodeIdentity.fits(contact.id, contact.address.host))
      }
      seeds = Array(saved.seeds.filter { $0.family == family && $0.isValidPeer }.prefix(64))
    }
    // With its own address public, as IPv6 usually is, the ID fits it from the start.
    if !hasFixedID, idAddress == nil, let outgoing = LocalAddresses.outgoing(family), !NodeIdentity.isExempt(outgoing) {
      follow(outsideAddress: outgoing, counts: false)
    }
    let (messages, continuation) = AsyncStream<(Data, PeerAddress)>.makeStream(bufferingPolicy: .bufferingNewest(Self.inboxLimit))
    feed.withLock { $0 = continuation }
    inbox = Task { [weak self] in
      for await (data, from) in messages {
        guard let self else { return }
        await self.receive(data, from: from)
      }
    }
    move(to: link, receivesItself: receivesItself)
    let clock = self.clock
    maintenance = Task { [weak self] in
      await self?.fill()
      while !Task.isCancelled {
        try? await clock.sleep(Self.maintenanceInterval)
        guard !Task.isCancelled, let self else { return }
        await self.tidy()
      }
    }
  }

  /// Sends and receives on `link` from now on, or nowhere while it's nil, such as when the port changed and the new socket
  /// isn't there yet. Questions on the old one go unanswered. With `receivesItself` false, whoever made the node hands it
  /// what arrives, as `MainlineDHT` does for a proxy's relay that both nodes share.
  func move(to link: (any DHTLink)?, receivesItself: Bool = true) {
    let hadNone = self.link == nil
    if self.receivesItself { self.link?.receiveDHT(nil) }
    self.link = link
    self.receivesItself = receivesItself && link != nil
    guard let link else { return }
    if receivesItself { link.receiveDHT { [weak self] data, from in self?.deliver(data, from: from) } }
    // A node that had nowhere to go fills its table as soon as it has.
    if hadNone, isRunning, table.goodCount(at: clock.now()) < Self.wantedNodes { Task { await self.fill() } }
  }

  /// Hands over a message that arrived. Those beyond `inboxLimit` that wait are dropped, as if lost.
  nonisolated func deliver(_ data: Data, from address: PeerAddress) {
    _ = feed.withLock { $0?.yield((data, address)) }
  }

  /// Says from now on whether questions tell which app and version asks.
  func showVersion(_ shows: Bool) { showsVersion = shows }

  /// BEP 43: a read-only node asks, but answers no one, and its questions say so, so that nobody puts it into a table.
  func setReadOnly(_ readOnly: Bool) { isReadOnly = readOnly }

  /// The other kind of address's node, which this one asks for contacts when a question wants them (BEP 32).
  func setSibling(_ node: DHTNode?) { sibling = node }

  /// This device has other addresses now. Asking around from them tells nodes where it is, finds those that still answer,
  /// and hears again where others see it.
  func networkChanged() {
    guard isRunning, link != nil else { return }
    votes.removeAll()
    // Questions that went out just before didn't fail because of the nodes.
    lastAnswer = nil
    Task { await self.fill() }
  }

  func stop() {
    maintenance?.cancel()
    maintenance = nil
    filling?.cancel()
    filling = nil
    if receivesItself { link?.receiveDHT(nil) }
    link = nil
    receivesItself = false
    feed.withLock { continuation in
      continuation?.finish()
      continuation = nil
    }
    inbox?.cancel()
    inbox = nil
    isRunning = false
    let waiting = pending
    pending.removeAll()
    for (_, entry) in waiting { entry.continuation.resume(returning: .silence) }
  }

  // MARK: Filling the table

  /// Fills the table: first from what it knew before, and only if too few of those answer, from the public entry points.
  /// One runs at a time, and whoever asks while it runs waits for the same one.
  func fill() async {
    if let running = filling { return await running.value }
    let task = Task { await self.fillOnce() }
    filling = task
    await task.value
    filling = nil
  }

  private func fillOnce() async {
    guard isRunning, link != nil else { return }
    let wantsBoth = sibling != nil
    if !table.isEmpty || !seeds.isEmpty {
      _ = await lookup(nodeID, .findNode, seeds: seeds, wantsBoth: wantsBoth)
      seeds = []
    }
    guard table.goodCount(at: clock.now()) < Self.wantedNodes else { return }
    let entryPoints = await resolveRouters()
    guard !entryPoints.isEmpty else { return }
    _ = await lookup(nodeID, .findNode, seeds: entryPoints, wantsBoth: wantsBoth)
  }

  private func resolveRouters() async -> [PeerAddress] {
    // Through a proxy, only the IPv4 node goes to names: the proxy decides which kind of address they lead to.
    guard let link, family == .ipv4 || !link.isThroughProxy else { return [] }
    let routers = self.routers
    let family = self.family
    let found = await withTaskGroup(of: [PeerAddress].self) { group in
      for (host, port) in routers { group.addTask { await link.resolveDHT(host, port: port, family: family) } }
      return await group.reduce(into: [PeerAddress]()) { $0 += $1 }
    }
    return found.filter { $0.family == family || Self.isName($0) }
  }

  /// Every minute: forgets what's old, fills the table again if it has too few good nodes, waiting longer each time that
  /// doesn't help, and, unless read-only, asks a few uncertain nodes whether they're there and refreshes one quiet bucket.
  func tidy() async {
    let now = clock.now()
    store.expire(at: now)
    if pinged.count > 512 { pinged = pinged.filter { now - $0.value < Self.pingInterval } }
    if table.goodCount(at: now) < Self.wantedNodes {
      guard now >= nextFill else { return }
      await fill()
      let after = clock.now()
      if table.goodCount(at: after) < Self.wantedNodes {
        nextFill = after + fillPause
        fillPause = min(fillPause * 2, .seconds(30 * 60))
      } else {
        fillPause = .seconds(60)
      }
      return
    }
    fillPause = .seconds(60)
    // Read-only, it costs as little as it can: searches keep the table fresh enough.
    guard !isReadOnly else { return }
    for node in table.questionable(at: now, limit: 4) { askIfThere(node.address) }
    if let bucket = table.staleBuckets(at: now).first {
      _ = await lookup(table.randomID(inBucket: bucket), .findNode)
      table.refreshed(bucket, at: clock.now())
    }
  }

  // MARK: Searching

  /// Finds peers for an info hash, and announces this device for it if `announcePort` says where peers reach it. Peers are
  /// handed over as they're found: a whole search can take most of a minute.
  func getPeers(infoHash: Data, announcePort: UInt16?, found: @Sendable ([PeerAddress]) async -> Void) async {
    _ = await search(infoHash, announce: announcePort.map { DHTAnnouncement(port: $0, isSeed: false) }, scrape: false, found: found)
  }

  /// The same, also as a seed (BEP 33), and with `scrape`, the bloom filters of the nodes nearest to the torrent.
  func search(_ infoHash: Data, announce: DHTAnnouncement?, scrape: Bool, found: @Sendable ([PeerAddress]) async -> Void) async -> DHTLookup {
    guard link != nil, infoHash.count == 20 else { return DHTLookup() }
    // Saved nodes are in the table at once, so only a node that knows nobody at all waits.
    if table.isEmpty { await fill() }
    return await lookup(infoHash, .getPeers(announce: announce, scrape: scrape), found: found)
  }

  // MARK: Messages

  /// Can't be guessed, so nobody can answer in someone else's name.
  func nextTransaction() -> Data {
    while true {
      let id = Data.random(count: 4)
      if pending[id] == nil { return id }
    }
  }

  /// Asks `address` and waits for its answer, at most `queryTimeout`. Nil if none came, or the question couldn't go.
  func query(_ address: PeerAddress, _ method: String, _ arguments: [Data: BencodeValue]) async -> KRPCResponse? {
    // A name only through a proxy that looks it up, for the first nodes.
    guard let link, address.isValidPeer || (link.isThroughProxy && Self.isName(address)) else { return nil }
    guard Self.isName(address) || address.family == family else { return nil }
    let transaction = nextTransaction()
    let message = KRPC.query(
      transaction: transaction, method: method, arguments: arguments, id: nodeID, readOnly: isReadOnly, version: showsVersion ? KRPC.version : nil)
    let clock = self.clock
    var wasSent = true
    let reply = await withCheckedContinuation { (continuation: CheckedContinuation<Reply, Never>) in
      pending[transaction] = Pending(continuation: continuation, address: address)
      guard link.sendDHT(message, to: address) else {
        // It never left, so it says nothing about the node: no way there from here, or not allowed now.
        wasSent = false
        pending[transaction] = nil
        return continuation.resume(returning: .silence)
      }
      Task { [weak self] in
        try? await clock.sleep(Self.queryTimeout)
        await self?.timeOut(transaction)
      }
    }
    switch reply {
    case .answer(let response): return response
    case .refused: return nil
    case .silence:
      if wasSent { noteSilence(of: address) }
      return nil
    }
  }

  func timeOut(_ transaction: Data) {
    pending.removeValue(forKey: transaction)?.continuation.resume(returning: .silence)
  }

  /// A question went unanswered.
  func noteSilence(of address: PeerAddress) {
    guard let lastAnswer, clock.now() - lastAnswer < Self.silence else { return }
    table.failed(address)
  }

  func receive(_ data: Data, from address: PeerAddress) {
    guard isRunning, link != nil, let message = KRPCMessage.parse(data) else { return }
    let now = clock.now()
    switch message.body {
    case .response(let response):
      // A question to a name is answered from wherever the proxy found it, which only the transaction can tell.
      guard let entry = pending[message.transaction], entry.address == address || Self.isName(entry.address) else { return }
      pending[message.transaction] = nil
      lastAnswer = now
      // BEP 43: a node that only asks doesn't go into the table.
      if !message.isReadOnly { heard(response.id, at: address, answered: true) }
      if let seen = message.seenAt { vote(seen.host, from: address) }
      entry.continuation.resume(returning: .answer(response))
    case .error:
      guard let entry = pending[message.transaction], entry.address == address || Self.isName(entry.address) else { return }
      pending[message.transaction] = nil
      lastAnswer = now
      // Nodes that check IDs (BEP 42) answer one that doesn't fit with an error, which also says where they saw it.
      if let seen = message.seenAt { vote(seen.host, from: address) }
      entry.continuation.resume(returning: .refused)
    case .query(let query):
      link?.noteQuery(from: address)
      // BEP 43: a read-only node answers no one.
      guard !isReadOnly, address.isValidPeer, address.family == family, limiter.allows(address.host, at: now) else { return }
      answer(query, transaction: message.transaction, from: address, askerIsReadOnly: message.isReadOnly)
    }
  }

  /// Puts what was heard from a node into the table. When its bucket is full, the bucket's least certain node is asked
  /// whether it's still there: if it isn't, the newcomer, which waits as a spare, takes its place.
  func heard(_ id: Data, at address: PeerAddress, answered: Bool) {
    let outcome = table.heard(id, at: address, answered: answered, now: clock.now(), fits: NodeIdentity.fits(id, address.host))
    if case .full(let check?) = outcome { askIfThere(check) }
  }

  func answer(_ query: KRPCQuery, transaction: Data, from address: PeerAddress, askerIsReadOnly: Bool) {
    if !askerIsReadOnly { heard(query.id, at: address, answered: false) }
    let now = clock.now()
    var reply: [Data: BencodeValue] = [KRPC.key("id"): .bytes(nodeID)]
    var target: Data?
    switch query.method {
    case .ping:
      break
    case .findNode:
      guard let goal = query.target else { return sendError(transaction, to: address, code: 203, "Protocol Error") }
      target = goal
    case .getPeers:
      guard let infoHash = query.infoHash else { return sendError(transaction, to: address, code: 203, "Protocol Error") }
      target = infoHash
      // BEP 33: no token while there's no room for the announcement it's for.
      if store.hasRoom(for: infoHash, host: address.host) { reply[KRPC.key("token")] = .bytes(tokens.token(for: address.host, at: now)) }
      // BEP 32: peers of the kind of address the question came over, never the other.
      let values = store.peers(for: infoHash, family: family, preferringNonSeeds: query.noSeed, limit: 50, at: now).compactMap(\.compact)
      if !values.isEmpty { reply[KRPC.key("values")] = .list(values.map(BencodeValue.bytes)) }
      if query.scrape, let filters = store.filters(for: infoHash, family: family, at: now) {
        reply[KRPC.key("BFsd")] = .bytes(filters.seeds.data)
        reply[KRPC.key("BFpe")] = .bytes(filters.downloaders.data)
      }
    case .announcePeer:
      guard let infoHash = query.infoHash, let token = query.token, tokens.isValid(token, for: address.host, at: now) else {
        return sendError(transaction, to: address, code: 203, "Bad Token")
      }
      let port = query.impliedPort ? Int(address.port) : (query.port ?? 0)
      guard (1...65535).contains(port) else { return sendError(transaction, to: address, code: 203, "Protocol Error") }
      store.add(infoHash, host: address.host, port: UInt16(port), isSeed: query.isSeed, at: now)
    case .other:
      return sendError(transaction, to: address, code: 204, "Method Unknown")
    }
    guard let target else { return respond(transaction, reply, to: address) }
    let wanted = query.want ?? [family]
    if wanted.contains(family) {
      let nodes = table.closest(to: target, count: RoutingTable.k).map(\.contact)
      reply[KRPC.key(family == .ipv4 ? "nodes" : "nodes6")] = .bytes(KRPC.compact(nodes, family: family))
    }
    let other: AddressFamily = family == .ipv4 ? .ipv6 : .ipv4
    guard wanted.contains(other), let sibling, siblingAnswers < Self.siblingLimit else { return respond(transaction, reply, to: address) }
    siblingAnswers += 1
    let finished = reply
    Task {
      let contacts = await sibling.contacts(near: target, count: RoutingTable.k)
      self.siblingAnswered()
      self.respond(transaction, finished, to: address, otherNodes: contacts)
    }
  }

  func siblingAnswered() { siblingAnswers = max(siblingAnswers - 1, 0) }

  /// Sends an answer. BEP 32 keeps answers to 1024 bytes: the other kind's nodes go first, then peers, then the filters.
  func respond(_ transaction: Data, _ reply: [Data: BencodeValue], to address: PeerAddress, otherNodes: [DHTContact] = []) {
    guard isRunning, let link, !isReadOnly else { return }
    var reply = reply
    let other: AddressFamily = family == .ipv4 ? .ipv6 : .ipv4
    let otherKey = KRPC.key(other == .ipv4 ? "nodes" : "nodes6")
    if !otherNodes.isEmpty { reply[otherKey] = .bytes(KRPC.compact(otherNodes, family: other)) }
    let version = showsVersion ? KRPC.version : nil
    var message = KRPC.response(transaction: transaction, reply, to: address, version: version)
    if message.count > KRPC.largestReply, reply[otherKey] != nil {
      reply[otherKey] = nil
      message = KRPC.response(transaction: transaction, reply, to: address, version: version)
    }
    let valueKey = KRPC.key("values")
    let valueSize = family == .ipv4 ? 8 : 21
    while message.count > KRPC.largestReply, var values = reply[valueKey]?.list, !values.isEmpty {
      values.removeLast(min(values.count, (message.count - KRPC.largestReply + valueSize - 1) / valueSize))
      reply[valueKey] = values.isEmpty ? nil : .list(values)
      message = KRPC.response(transaction: transaction, reply, to: address, version: version)
    }
    if message.count > KRPC.largestReply {
      reply[KRPC.key("BFsd")] = nil
      reply[KRPC.key("BFpe")] = nil
      message = KRPC.response(transaction: transaction, reply, to: address, version: version)
    }
    _ = link.sendDHT(message, to: address)
  }

  func sendError(_ transaction: Data, to address: PeerAddress, code: Int, _ text: String) {
    guard !isReadOnly else { return }
    _ = link?.sendDHT(KRPC.error(transaction: transaction, code: code, text), to: address)
  }

  // MARK: Identity

  /// A node said where it sees this one (BEP 42). Once enough networks agree on an address that the ID doesn't fit, the
  /// ID changes to one that does.
  func vote(_ host: String, from voter: PeerAddress) {
    let now = clock.now()
    votes.add(host, from: voter, at: now)
    if let agreed = votes.agreed(at: now), agreed != idAddress { follow(outsideAddress: agreed) }
  }

  /// This device is seen from outside at `host`, as nodes agree or the router says. The ID changes if it doesn't fit
  /// that address, but at most every ten minutes, and nodes hear of the new one from a search for it. What this device
  /// knows of itself at the start (`counts` false) doesn't count against that.
  func follow(outsideAddress host: String, counts: Bool = true) {
    guard !hasFixedID, let numeric = PeerAddress.numericHost(host), PeerAddress(host: numeric, port: 1).family == family,
      !NodeIdentity.isExempt(numeric)
    else { return }
    guard !NodeIdentity.fits(nodeID, numeric) else {
      idAddress = numeric
      return
    }
    let now = clock.now()
    if let idChanged, now - idChanged < Self.idChangeInterval { return }
    guard let id = NodeIdentity.makeID(for: numeric) else { return }
    if counts { idChanged = now }
    adopt(id, madeFor: numeric)
    logger.info("The DHT's ID fits the outside address now")
    if isRunning, link != nil { Task { await self.fill() } }
  }

  /// Takes `id` as its own from now on: the table is sorted again around it.
  func adopt(_ id: Data, madeFor address: String?) {
    idAddress = address
    guard id != nodeID else { return }
    nodeID = id
    table = table.rebuilt(around: id, now: clock.now())
    nearestCache.removeAll()
    cacheOrder.removeAll()
  }

  /// The outside address the ID belongs to, once known.
  var outsideAddress: String? { idAddress }

  // MARK: Contacts from elsewhere

  /// Asks `address` whether a node is there: from a peer's PORT message (BEP 5), a torrent's own nodes, or the other
  /// node's answers (BEP 32). If it answers, it goes into the table like any node. Not too many at once, and each address
  /// at most every ten minutes.
  func ping(_ address: PeerAddress) {
    guard isRunning, link != nil, address.isValidPeer, address.family == family, !table.contains(address) else { return }
    let now = clock.now()
    if let last = pinged[address], now - last < Self.pingInterval { return }
    guard pings < Self.pingLimit else { return }
    pinged[address] = now
    askIfThere(address)
  }

  /// Asks a node whether it's still there. Its answer, or the lack of one, goes into the table.
  func askIfThere(_ address: PeerAddress) {
    guard isRunning, link != nil, pings < Self.pingLimit else { return }
    pings += 1
    Task {
      _ = await self.query(address, "ping", [:])
      self.pingEnded()
    }
  }

  func pingEnded() { pings = max(pings - 1, 0) }

  /// A torrent's own nodes (`nodes` in its file), which may be names. Only for public torrents: the caller sees to that.
  func addNodes(_ nodes: [(host: String, port: UInt16)]) async {
    guard let link else { return }
    let family = self.family
    for node in nodes.prefix(8) {
      for address in await link.resolveDHT(node.host, port: node.port, family: family).prefix(2) where address.family == family {
        ping(address)
      }
    }
  }

  /// The nodes nearest to `target`, for the other node's answers.
  func contacts(near target: Data, count: Int) -> [DHTContact] { table.closest(to: target, count: count).map(\.contact) }

  /// Nodes that the other node heard of: each is asked whether it's there.
  func offer(_ contacts: [DHTContact]) {
    for contact in contacts.prefix(16) { ping(contact.address) }
  }

  // MARK: Saving

  /// What it keeps for its next start.
  func exportState() -> DHTFamilyState { DHTFamilyState(id: nodeID, address: idAddress, nodes: table.saved()) }

  /// The addresses of the nodes it knows that didn't fail lately.
  func exportNodes() -> [PeerAddress] { table.nodes.filter { $0.failures == 0 }.map(\.address) }

  /// The peers it keeps for a torrent, for tests.
  func storedPeers(for infoHash: Data) -> [PeerAddress] {
    store.peers(for: infoHash, family: family, preferringNonSeeds: false, limit: .max, at: clock.now())
  }

  // MARK: Helpers

  static func xor(_ a: Data, _ b: Data) -> Data { Data(zip(a, b).map { $0 ^ $1 }) }

  /// A host that's a name rather than an address.
  static func isName(_ address: PeerAddress) -> Bool { PeerAddress.numericHost(address.host) == nil }

  /// The IPv4 nodes in a `nodes` string.
  static func parseNodes(_ data: Data) -> [(id: Data, address: PeerAddress)] {
    KRPC.contacts(data, family: .ipv4).map { (id: $0.id, address: $0.address) }
  }

  /// The IPv6 nodes in a `nodes6` string.
  static func parseNodes6(_ data: Data) -> [(id: Data, address: PeerAddress)] {
    KRPC.contacts(data, family: .ipv6).map { (id: $0.id, address: $0.address) }
  }
}
