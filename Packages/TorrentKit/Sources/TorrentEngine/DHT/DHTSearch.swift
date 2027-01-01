import Foundation

/// What one search through the DHT has learned so far (BEP 5's iterative lookup): which nodes wait to be asked, which
/// were, and which answered, the nearest to the target first.
///
/// Strangers answer, so a search asks at most two nodes of each small network, and counts at most one of each among the
/// nearest. Nodes whose IDs don't fit their address (BEP 42) may lead it on, but they don't end it: it stops once the 8
/// nearest nodes whose IDs fit have answered, or once the nearest of all kinds stayed the same for a while. A group of
/// made-up IDs right next to the target can neither end a search early nor take its announcement.
struct DHTSearch: Sendable {
  struct Answer: Sendable {
    var distance: Data
    var contact: DHTContact
    var token: Data?
    var fits: Bool
    var network: NetworkKey?
  }

  private struct Candidate: Sendable {
    var distance: Data
    var network: NetworkKey?
  }

  static let k = 8
  /// Nodes of one small network that one search asks.
  static let perNetwork = 2
  /// Nodes that wait to be asked at most. Answers keep naming new ones, and only the nearest are ever asked.
  static let waitingLimit = 512

  let target: Data
  let askLimit: Int
  let peerLimit: Int
  private var waiting: [PeerAddress: Candidate] = [:]
  private(set) var asked = Set<PeerAddress>()
  private var askedIn: [NetworkKey: Int] = [:]
  /// Everyone who answered, the nearest first.
  private(set) var answers: [Answer] = []
  private(set) var peers = Set<PeerAddress>()
  /// Answers since the nearest of all kinds last changed.
  private var calm = 0

  init(target: Data, askLimit: Int = 100, peerLimit: Int = 300) {
    self.target = target
    self.askLimit = askLimit
    self.peerLimit = peerLimit
  }

  /// A node to ask. Without an ID, such as a public entry point, it counts as the farthest of all.
  mutating func add(_ address: PeerAddress, id: Data?) {
    guard !asked.contains(address), waiting[address] == nil else { return }
    let distance = id.flatMap { $0.count == 20 ? DHTNode.xor($0, target) : nil } ?? Data(repeating: 0xFF, count: 20)
    if waiting.count >= Self.waitingLimit {
      // The farthest gives way to a nearer one, so that answers full of far names can't keep the near ones out.
      guard let farthest = waiting.max(by: { $0.value.distance.lexicographicallyPrecedes($1.value.distance) }),
        distance.lexicographicallyPrecedes(farthest.value.distance)
      else { return }
      waiting[farthest.key] = nil
    }
    waiting[address] = Candidate(distance: distance, network: NetworkKey(address.host))
  }

  /// The nearest node to ask next, or nil once the search is done.
  mutating func next() -> PeerAddress? {
    guard asked.count < askLimit, peers.count < peerLimit else { return nil }
    let fitting = nearest(Self.k, fitting: true)
    let bound = fitting.count == Self.k ? fitting.last?.distance : nil
    let all = nearest(Self.k, fitting: false)
    let calmBound = all.count == Self.k && calm >= 2 * Self.k ? all.last?.distance : nil
    while let (address, candidate) = waiting.min(by: { $0.value.distance.lexicographicallyPrecedes($1.value.distance) }) {
      if let network = candidate.network, askedIn[network, default: 0] >= Self.perNetwork {
        waiting[address] = nil
        continue
      }
      if let bound, !candidate.distance.lexicographicallyPrecedes(bound) { return nil }
      if let calmBound, !candidate.distance.lexicographicallyPrecedes(calmBound) { return nil }
      waiting[address] = nil
      asked.insert(address)
      if let network = candidate.network { askedIn[network, default: 0] += 1 }
      return address
    }
    return nil
  }

  /// A node answered, with its ID, and a token if it gave one.
  mutating func answered(_ contact: DHTContact, token: Data?, fits: Bool) {
    let distance = DHTNode.xor(contact.id, target)
    let before = nearest(Self.k, fitting: false)
    let answer = Answer(distance: distance, contact: contact, token: token, fits: fits, network: NetworkKey(contact.address.host))
    let index = answers.firstIndex { distance.lexicographicallyPrecedes($0.distance) } ?? answers.endIndex
    answers.insert(answer, at: index)
    if answers.count > 256 { answers.removeLast() }
    let isNearer = before.count < Self.k || before.last.map { distance.lexicographicallyPrecedes($0.distance) } ?? true
    calm = isNearer ? 0 : calm + 1
  }

  /// Keeps the peers that weren't found before, and returns them.
  mutating func add(peers found: [PeerAddress]) -> [PeerAddress] {
    var new: [PeerAddress] = []
    for peer in found where peer.isValidPeer && peers.count < peerLimit && peers.insert(peer).inserted { new.append(peer) }
    return new
  }

  /// The nearest nodes that answered, at most one of each small network; with `fitting`, only those whose IDs fit.
  func nearest(_ count: Int, fitting: Bool) -> [Answer] {
    var networks = Set<NetworkKey>()
    var result: [Answer] = []
    for answer in answers where !fitting || answer.fits {
      if let network = answer.network, !networks.insert(network).inserted { continue }
      result.append(answer)
      if result.count == count { break }
    }
    return result
  }

  /// Where an announcement goes (BEP 42): the 8 nearest nodes that gave a token and whose IDs fit, one of each network,
  /// and, for apps without BEP 42, those nearer than the last of them whose IDs don't fit: half as many, or as many as
  /// it takes to make 8 when too few fit.
  func storageTargets() -> [Answer] {
    var networks = Set<NetworkKey>()
    var fitting: [Answer] = []
    for answer in answers where answer.fits && answer.token != nil && fitting.count < Self.k {
      if let network = answer.network, !networks.insert(network).inserted { continue }
      fitting.append(answer)
    }
    let bound = fitting.count == Self.k ? fitting.last?.distance : nil
    let room = max(Self.k / 2, Self.k - fitting.count)
    var others: [Answer] = []
    for answer in answers where !answer.fits && answer.token != nil && others.count < room {
      if let bound, !answer.distance.lexicographicallyPrecedes(bound) { break }
      if let network = answer.network, !networks.insert(network).inserted { continue }
      others.append(answer)
    }
    return fitting + others
  }
}

/// Where peers reach this device, for an announcement, and whether it's a seed (BEP 33).
struct DHTAnnouncement: Sendable, Hashable {
  var port: UInt16
  var isSeed: Bool
  /// Nodes take the port the announcement comes from instead of `port` (BEP 5's `implied_port`), which is where uTP takes
  /// peers when a router changes the port without saying so.
  var impliesPort = false
}

/// What a search brought besides peers.
struct DHTLookup: Sendable {
  /// The nearest nodes that answered.
  var nearest: [DHTContact] = []
  /// BEP 33, if it asked: the union of what the nodes nearest to the torrent keep, seeds and other peers.
  var seeds: BloomFilter?
  var downloaders: BloomFilter?
}

extension DHTNode {
  enum LookupKind: Sendable {
    case findNode
    case getPeers(announce: DHTAnnouncement?, scrape: Bool)
  }

  /// Searches for `target`, asking up to `alpha` nodes at once, and a new one whenever an answer arrives rather than waiting
  /// for the slowest. It starts from the table, the nodes that answered nearest the last time, and `seeds`. With
  /// `wantsBoth`, answers also name nodes of the other kind of address (BEP 32), which go to the other node.
  func lookup(
    _ target: Data, _ kind: LookupKind, seeds: [PeerAddress] = [], wantsBoth: Bool = false, found: @Sendable ([PeerAddress]) async -> Void = { _ in }
  ) async -> DHTLookup {
    guard link != nil, target.count == 20 else { return DHTLookup() }
    var start: DHTSearch
    var arguments: [Data: BencodeValue] = [:]
    let method: String
    var scrape = false
    var announcement: DHTAnnouncement?
    switch kind {
    case .findNode:
      start = DHTSearch(target: target, askLimit: 64)
      method = "find_node"
      arguments[KRPC.key("target")] = .bytes(target)
    case .getPeers(let announce, let wantsScrape):
      start = DHTSearch(target: target)
      method = "get_peers"
      arguments[KRPC.key("info_hash")] = .bytes(target)
      if wantsScrape { arguments[KRPC.key("scrape")] = 1 }
      scrape = wantsScrape
      announcement = announce
    }
    if wantsBoth { arguments[KRPC.key("want")] = ["n4", "n6"] }
    for node in table.closest(to: target, count: 2 * DHTSearch.k) { start.add(node.address, id: node.id) }
    for contact in nearestCache[target] ?? [] { start.add(contact.address, id: contact.id) }
    for address in seeds { start.add(address, id: nil) }

    let family = self.family
    let other: AddressFamily = family == .ipv4 ? .ipv6 : .ipv4
    let question = arguments
    var filters: [PeerAddress: (seeds: BloomFilter?, downloaders: BloomFilter?)] = [:]
    var plainValues: [PeerAddress: [PeerAddress]] = [:]
    var leaked: [DHTContact] = []
    let search = await withTaskGroup(of: (PeerAddress, KRPCResponse?).self) { group -> DHTSearch in
      var search = start
      var running = 0
      while true {
        while running < Self.alpha, let address = search.next() {
          running += 1
          group.addTask { (address, await self.query(address, method, question)) }
        }
        guard let (address, reply) = await group.next() else { break }
        running -= 1
        guard let reply else { continue }
        search.answered(DHTContact(id: reply.id, address: address), token: reply.token, fits: NodeIdentity.fits(reply.id, address.host))
        for contact in reply.contacts(family) { search.add(contact.address, id: contact.id) }
        if wantsBoth, leaked.count < 64 { leaked += reply.contacts(other).prefix(8) }
        if scrape {
          if reply.seeds != nil || reply.downloaders != nil {
            filters[address] = (reply.seeds, reply.downloaders)
          } else if !reply.values.isEmpty {
            plainValues[address] = reply.values
          }
        }
        let new = search.add(peers: reply.values)
        if !new.isEmpty { await found(new) }
      }
      return search
    }

    var result = DHTLookup(nearest: search.nearest(DHTSearch.k, fitting: false).map(\.contact))
    if case .getPeers = kind { remember(result.nearest, for: target) }
    if scrape { (result.seeds, result.downloaders) = Self.count(search, filters, plainValues) }
    if let announcement { announce(target, announcement, to: search.storageTargets()) }
    if !leaked.isEmpty, let sibling {
      let contacts = leaked
      Task { await sibling.offer(contacts) }
    }
    return result
  }

  /// BEP 33: the union of the filters of the nodes nearest to the torrent, one of each network, without filters that are
  /// too full to be true. Nodes that only sent peers count those as other peers, unless the seeds' filters have them.
  static func count(
    _ search: DHTSearch, _ filters: [PeerAddress: (seeds: BloomFilter?, downloaders: BloomFilter?)], _ plainValues: [PeerAddress: [PeerAddress]]
  ) -> (BloomFilter?, BloomFilter?) {
    var seeds = BloomFilter()
    var downloaders = BloomFilter()
    var counted = false
    let nearest = search.nearest(2 * DHTSearch.k, fitting: false)
    for answer in nearest {
      guard let sent = filters[answer.contact.address] else { continue }
      if let filter = sent.seeds, filter.count != nil {
        seeds.formUnion(filter)
        counted = true
      }
      if let filter = sent.downloaders, filter.count != nil {
        downloaders.formUnion(filter)
        counted = true
      }
    }
    for answer in nearest {
      for peer in plainValues[answer.contact.address] ?? [] where !seeds.mightContain(peer.host) {
        downloaders.insert(peer.host)
        counted = true
      }
    }
    return counted ? (seeds, downloaders) : (nil, nil)
  }

  /// Tells the nodes where peers reach this device (`announce_peer`), each with the token it gave.
  func announce(_ infoHash: Data, _ announcement: DHTAnnouncement, to targets: [DHTSearch.Answer]) {
    for target in targets {
      guard let token = target.token else { continue }
      var arguments: [Data: BencodeValue] = [
        KRPC.key("info_hash"): .bytes(infoHash), KRPC.key("port"): .int(Int(announcement.port)), KRPC.key("token"): .bytes(token),
        KRPC.key("implied_port"): .int(announcement.impliesPort ? 1 : 0),
      ]
      if announcement.isSeed { arguments[KRPC.key("seed")] = 1 }
      let address = target.contact.address
      let question = arguments
      Task { _ = await self.query(address, "announce_peer", question) }
    }
  }

  /// Remembers who answered nearest to a torrent, so that the next search for it starts close (BEP 33, BEP 45).
  func remember(_ nearest: [DHTContact], for target: Data) {
    guard !nearest.isEmpty else { return }
    if nearestCache[target] == nil { cacheOrder.append(target) }
    nearestCache[target] = Array(nearest.prefix(2 * DHTSearch.k))
    while cacheOrder.count > Self.cachedTargets { nearestCache[cacheOrder.removeFirst()] = nil }
  }
}
