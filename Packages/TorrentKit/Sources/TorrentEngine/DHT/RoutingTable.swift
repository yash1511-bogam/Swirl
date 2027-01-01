import Foundation

/// The nodes that a DHT node knows, for one kind of address (BEP 5): 160 buckets of 8, one for each length of the prefix
/// that an ID shares with the node's own. It knows many nodes near itself and a few far away, which is what lets a search
/// get closer with every answer.
///
/// Strangers choose their IDs and addresses, so a bucket takes at most one node from each small network (/24, /64), and
/// the whole table one node from each address, except on local networks. Nodes whose IDs fit their address (BEP 42) can take the place of those
/// that don't, never the other way round. A full bucket keeps spares, which take the place of nodes that stop answering.
/// It's a value of its own, without the network, so that tests and the benchmarks can use it alone.
struct RoutingTable: Sendable {
  struct Node: Sendable, Hashable {
    var id: Data
    var address: PeerAddress
    /// When it last answered a question of this node's, if it ever did. Only that shows that it's really at its address.
    var answered: Duration?
    /// When anything was last heard from it.
    var heard: Duration
    /// Questions in a row that it didn't answer.
    var failures = 0
    /// Its ID fits its address (BEP 42), or its address is local, where that isn't asked.
    var fits: Bool
    var network: NetworkKey?

    var contact: DHTContact { DHTContact(id: id, address: address) }
  }

  enum State: Sendable, Equatable {
    case good, questionable, bad
  }

  /// What became of something heard from a node.
  enum Outcome: Sendable, Equatable {
    case added, updated, ignored
    /// The bucket is full. It waits as a spare, and the node whose state is the least certain should be asked whether it's
    /// still there: if it isn't, a spare takes its place.
    case full(check: PeerAddress?)
  }

  static let k = 8
  static let bucketCount = 160
  static let spareLimit = 8
  /// BEP 5: a node that answered in the last 15 minutes, or answered once and asked something in the last 15, is good.
  /// Buckets that didn't change for as long are refreshed.
  static let goodFor: Duration = .seconds(15 * 60)
  /// Nodes kept for the next start.
  static let saveLimit = 300

  private struct Bucket: Sendable {
    var nodes: [Node] = []
    var spares: [Node] = []
    var changed: Duration = .zero
  }

  private(set) var ownID: Data
  let family: AddressFamily
  private var buckets: [Bucket]
  /// Which bucket each address is in, and which address each host has: one node per address.
  private var places: [PeerAddress: Int] = [:]
  private var hosts: [String: PeerAddress] = [:]

  init(ownID: Data, family: AddressFamily) {
    self.ownID = ownID
    self.family = family
    buckets = Array(repeating: Bucket(), count: Self.bucketCount)
  }

  var count: Int { places.count }
  var isEmpty: Bool { places.isEmpty }
  /// Every node, the nearest buckets last.
  var nodes: [Node] { buckets.flatMap(\.nodes) }

  func contains(_ address: PeerAddress) -> Bool { places[address] != nil }

  func node(at address: PeerAddress) -> Node? {
    guard let place = places[address] else { return nil }
    return buckets[place].nodes.first { $0.address == address }
  }

  /// How many leading bits `id` shares with `own`, at most 159: the bucket it goes in.
  static func bucketIndex(_ id: Data, own: Data) -> Int {
    var prefix = 0
    for (a, b) in zip(id, own) {
      let byte = a ^ b
      guard byte == 0 else { return min(prefix + byte.leadingZeroBitCount, bucketCount - 1) }
      prefix += 8
    }
    return bucketCount - 1
  }

  /// Whether `a` is nearer to `target` than `b`, by the XOR of their IDs.
  static func isNearer(_ a: Data, than b: Data, to target: Data) -> Bool {
    for ((x, y), t) in zip(zip(a, b), target) {
      let dx = x ^ t
      let dy = y ^ t
      if dx != dy { return dx < dy }
    }
    return false
  }

  func state(_ node: Node, at now: Duration) -> State {
    if node.failures >= 2 { return .bad }
    guard node.answered != nil, now - node.heard < Self.goodFor else { return .questionable }
    return .good
  }

  func goodCount(at now: Duration) -> Int { nodes.filter { state($0, at: now) == .good }.count }

  // MARK: Changing

  /// Takes in what was heard from a node: an answer to a question of this node's (`answered`), which only comes from its
  /// real address, or a question of its own, in which anybody can claim any ID.
  @discardableResult
  mutating func heard(_ id: Data, at address: PeerAddress, answered: Bool, now: Duration, fits: Bool) -> Outcome {
    guard id.count == 20, id != ownID, address.family == family, address.isValidPeer else { return .ignored }
    let index = Self.bucketIndex(id, own: ownID)
    if let place = places[address], let position = buckets[place].nodes.firstIndex(where: { $0.address == address }) {
      if buckets[place].nodes[position].id == id {
        buckets[place].nodes[position].heard = now
        if answered {
          buckets[place].nodes[position].answered = now
          buckets[place].nodes[position].failures = 0
          buckets[place].changed = now
        }
        return .updated
      }
      // Another ID at a known address: it started again with a new one, which only an answer shows.
      guard answered else { return .ignored }
      remove(address, promoting: false)
    }
    if let old = buckets[index].nodes.first(where: { $0.id == id }) {
      // It moved, which counts only once it stopped answering where it was: anyone can say they're someone else.
      guard answered, state(old, at: now) != .good else { return .ignored }
      remove(old.address, promoting: false)
    }
    let node = Node(id: id, address: address, answered: answered ? now : nil, heard: now, fits: fits, network: NetworkKey(address.host))
    if node.network != nil, let other = hosts[address.host], other != address {
      guard answered, let known = self.node(at: other), state(known, at: now) == .bad else { return .ignored }
      remove(other, promoting: false)
    }
    if let network = node.network, let same = buckets[index].nodes.first(where: { $0.network == network }) {
      let isBetter = state(same, at: now) == .bad || (answered && fits && !same.fits && state(same, at: now) != .good)
      guard isBetter else { return .ignored }
      remove(same.address, promoting: false)
    }
    if buckets[index].nodes.count < Self.k {
      insert(node, into: index, now: now)
      return .added
    }
    // A full bucket makes room only in place of a node that stopped answering, or, for a new node whose ID fits that
    // answered, of one whose ID doesn't fit and isn't known to be there.
    let replaceable =
      buckets[index].nodes.firstIndex { state($0, at: now) == .bad }
      ?? (answered && fits ? buckets[index].nodes.firstIndex { !$0.fits && state($0, at: now) != .good } : nil)
    if let replaceable {
      remove(buckets[index].nodes[replaceable].address, promoting: false)
      insert(node, into: index, now: now)
      return .added
    }
    addSpare(node, to: index)
    let check = buckets[index].nodes.filter { state($0, at: now) == .questionable }.min { $0.heard < $1.heard }?.address
    return .full(check: check)
  }

  /// A question to `address` went unanswered. A node that keeps failing goes once a spare can take its place, and anyway
  /// after four.
  mutating func failed(_ address: PeerAddress) {
    guard let place = places[address], let position = buckets[place].nodes.firstIndex(where: { $0.address == address }) else { return }
    buckets[place].nodes[position].failures += 1
    let failures = buckets[place].nodes[position].failures
    if failures >= 4 || (failures >= 2 && !buckets[place].spares.isEmpty) { remove(address) }
  }

  /// Removes the node at `address`. A spare takes its place, if one fits the rules.
  mutating func remove(_ address: PeerAddress, promoting: Bool = true) {
    guard let place = places.removeValue(forKey: address) else { return }
    buckets[place].nodes.removeAll { $0.address == address }
    if hosts[address.host] == address { hosts[address.host] = nil }
    if promoting { promoteSpare(in: place) }
  }

  /// Marks a bucket as refreshed, also when the search for it found nothing new.
  mutating func refreshed(_ index: Int, at now: Duration) {
    guard buckets.indices.contains(index) else { return }
    buckets[index].changed = now
  }

  private mutating func insert(_ node: Node, into index: Int, now: Duration) {
    buckets[index].nodes.append(node)
    buckets[index].spares.removeAll { $0.address == node.address || $0.id == node.id }
    buckets[index].changed = now
    places[node.address] = index
    if node.network != nil { hosts[node.address.host] = node.address }
  }

  private mutating func addSpare(_ node: Node, to index: Int) {
    buckets[index].spares.removeAll { $0.address == node.address || $0.id == node.id }
    if buckets[index].spares.count >= Self.spareLimit, let oldest = buckets[index].spares.indices.min(by: { buckets[index].spares[$0].heard < buckets[index].spares[$1].heard }) {
      buckets[index].spares.remove(at: oldest)
    }
    buckets[index].spares.append(node)
  }

  /// The spare that answered last and whose ID fits, if one does, among those that break no rule now.
  private mutating func promoteSpare(in index: Int) {
    guard buckets[index].nodes.count < Self.k else { return }
    let order = buckets[index].spares.indices.sorted {
      let a = buckets[index].spares[$0], b = buckets[index].spares[$1]
      if a.fits != b.fits { return a.fits }
      return (a.answered ?? a.heard) > (b.answered ?? b.heard)
    }
    for position in order {
      let spare = buckets[index].spares[position]
      guard places[spare.address] == nil,
        spare.network == nil || (hosts[spare.address.host] == nil && !buckets[index].nodes.contains(where: { $0.network == spare.network }))
      else { continue }
      buckets[index].spares.remove(at: position)
      buckets[index].nodes.append(spare)
      places[spare.address] = index
      if spare.network != nil { hosts[spare.address.host] = spare.address }
      return
    }
  }

  // MARK: Reading

  /// The `count` nodes nearest to `target` that aren't bad, nearest first.
  ///
  /// The target's own bucket holds the nearest; all deeper buckets come next, as one group; then the shallower ones, one
  /// after the other. So only as many buckets are looked at as it takes.
  func closest(to target: Data, count: Int) -> [Node] {
    guard count > 0, !places.isEmpty, target.count == 20 else { return [] }
    let start = Self.bucketIndex(target, own: ownID)
    var found: [Node] = []
    found += buckets[start].nodes.filter { $0.failures < 2 }
    if found.count < count {
      for index in (start + 1)..<Self.bucketCount { found += buckets[index].nodes.filter { $0.failures < 2 } }
    }
    var index = start - 1
    while found.count < count, index >= 0 {
      found += buckets[index].nodes.filter { $0.failures < 2 }
      index -= 1
    }
    return Array(found.sorted { Self.isNearer($0.id, than: $1.id, to: target) }.prefix(count))
  }

  /// Nodes whose state is uncertain, those heard from longest ago first: BEP 5 asks them whether they're still there.
  func questionable(at now: Duration, limit: Int) -> [Node] {
    Array(nodes.filter { state($0, at: now) == .questionable }.sorted { $0.heard < $1.heard }.prefix(limit))
  }

  /// Buckets that didn't change for 15 minutes, up to the deepest one in use and the one after it, the farthest first:
  /// BEP 5 refreshes them with a search for a random ID in their range.
  func staleBuckets(at now: Duration) -> [Int] {
    guard let deepest = buckets.lastIndex(where: { !$0.nodes.isEmpty }) else { return [] }
    return (0...min(deepest + 1, Self.bucketCount - 1)).filter { now - buckets[$0].changed >= Self.goodFor }
  }

  /// A random ID that goes in bucket `index`: it shares exactly `index` leading bits with this node's own.
  func randomID(inBucket index: Int) -> Data {
    var id = Data.random(count: 20)
    let own = [UInt8](ownID)
    let last = min(max(index, 0), Self.bucketCount - 1)
    for bit in 0...last {
      let byte = bit / 8
      let mask = UInt8(0x80) >> UInt8(bit % 8)
      let ownBit = own[byte] & mask
      id[byte] = (id[byte] & ~mask) | (bit < last ? ownBit : ~ownBit & mask)
    }
    return id
  }

  /// The nodes worth keeping for the next start: those that answered, the latest first, then the others.
  func saved(limit: Int = RoutingTable.saveLimit) -> [DHTContact] {
    nodes.filter { $0.failures == 0 }
      .sorted { ($0.answered ?? .zero, $0.heard) > ($1.answered ?? .zero, $1.heard) }
      .prefix(limit).map(\.contact)
  }

  /// The same nodes around another ID of this node's own: the buckets depend on it.
  func rebuilt(around id: Data, now: Duration) -> RoutingTable {
    var table = RoutingTable(ownID: id, family: family)
    for node in nodes.sorted(by: { ($0.answered ?? .zero) > ($1.answered ?? .zero) }) where node.id != id {
      let index = Self.bucketIndex(node.id, own: id)
      if table.buckets[index].nodes.count < Self.k,
        node.network == nil || (table.hosts[node.address.host] == nil && !table.buckets[index].nodes.contains(where: { $0.network == node.network }))
      {
        table.insert(node, into: index, now: now)
      } else {
        table.addSpare(node, to: index)
      }
    }
    return table
  }
}
