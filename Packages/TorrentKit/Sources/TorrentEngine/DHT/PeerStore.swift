import Foundation

/// BEP 33's bloom filter of addresses: 2048 bits, of which each address sets two, chosen by its SHA-1.
///
/// Nodes send one for the seeds and one for the other peers they keep for a torrent. The union of the filters of the
/// nodes near a torrent tells roughly how large its swarm is, without counting anyone twice.
struct BloomFilter: Sendable, Hashable {
  static let byteCount = 256
  static let bitCount = byteCount * 8
  /// Above this many addresses a filter is nearly full and says little (BEP 33). Fuller ones are taken as made up.
  static let sensible = 6000.0

  private(set) var bytes: [UInt8]

  init() { bytes = [UInt8](repeating: 0, count: Self.byteCount) }

  /// As it arrives in `BFsd` or `BFpe`. Nil unless it has exactly 256 bytes.
  init?(bits data: Data) {
    guard data.count == Self.byteCount else { return nil }
    bytes = [UInt8](data)
  }

  var data: Data { Data(bytes) }

  /// Adds an address: only its 4 or 16 bytes, never a port or a name.
  mutating func insert(_ host: String) {
    guard let ip = Self.ipBytes(host) else { return }
    insert(ipBytes: ip)
  }

  mutating func insert(ipBytes: [UInt8]) {
    for index in Self.indices(ipBytes) { bytes[index / 8] |= 1 << UInt8(index % 8) }
  }

  func mightContain(_ host: String) -> Bool {
    guard let ip = Self.ipBytes(host) else { return false }
    return Self.indices(ip).allSatisfy { bytes[$0 / 8] & (1 << UInt8($0 % 8)) != 0 }
  }

  mutating func formUnion(_ other: BloomFilter) {
    for index in bytes.indices { bytes[index] |= other.bytes[index] }
  }

  /// How many addresses it holds, roughly (BEP 33): infinite when it's full.
  var estimate: Double {
    let zeros = bytes.reduce(0) { $0 + 8 - $1.nonzeroBitCount }
    guard zeros < Self.bitCount else { return 0 }
    guard zeros > 0 else { return .infinity }
    let m = Double(Self.bitCount)
    let c = min(m - 1, Double(zeros))
    return log(c / m) / (2 * log(1 - 1 / m))
  }

  /// The estimate as a count, if it's believable.
  var count: Int? {
    let estimate = self.estimate
    guard estimate.isFinite, estimate <= Self.sensible else { return nil }
    return Int(estimate.rounded())
  }

  private static func indices(_ ip: [UInt8]) -> [Int] {
    let hash = [UInt8](Hashing.sha1(Data(ip)))
    return [(Int(hash[0]) | Int(hash[1]) << 8) % bitCount, (Int(hash[2]) | Int(hash[3]) << 8) % bitCount]
  }

  static func ipBytes(_ host: String) -> [UInt8]? {
    guard let compact = PeerAddress(host: host, port: 0).compact else { return nil }
    return Array(compact.dropLast(2))
  }
}

/// The peers that others announced to this node (BEP 5), for `get_peers` to hand out.
///
/// One entry for each address and torrent (BEP 33), with limits for each torrent, each address and all together, and only
/// for 30 minutes after the last announcement. Whoever announces needs a token that only reaches the address it was given
/// to, so nobody can fill this from addresses that aren't theirs.
struct PeerStore: Sendable {
  struct Entry: Sendable {
    var port: UInt16
    var isSeed: Bool
    var at: Duration
  }

  static let perTorrent = 300
  static let torrentLimit = 2_000
  static let total = 16_000
  /// Torrents that one address is kept for. An app that seeds many torrents announces each to other nodes.
  static let perAddress = 32
  static let lifetime: Duration = .seconds(30 * 60)

  private var torrents: [Data: [String: Entry]] = [:]
  private var perHost: [String: Int] = [:]
  private(set) var count = 0

  /// Whether an announcement of `host` for the torrent would be kept: a node without room hands out no token (BEP 33).
  func hasRoom(for infoHash: Data, host: String) -> Bool {
    if torrents[infoHash]?[host] != nil { return true }
    guard count < Self.total, perHost[host, default: 0] < Self.perAddress else { return false }
    if let peers = torrents[infoHash] { return peers.count < Self.perTorrent }
    return torrents.count < Self.torrentLimit
  }

  /// Keeps an announcement, or updates the one of the same address. False if there's no room for it.
  @discardableResult
  mutating func add(_ infoHash: Data, host: String, port: UInt16, isSeed: Bool, at now: Duration) -> Bool {
    guard hasRoom(for: infoHash, host: host) else { return false }
    let isNew = torrents[infoHash]?[host] == nil
    torrents[infoHash, default: [:]][host] = Entry(port: port, isSeed: isSeed, at: now)
    if isNew {
      perHost[host, default: 0] += 1
      count += 1
    }
    return true
  }

  /// Up to `limit` peers of the torrent with addresses of one kind, chosen at random, and those that aren't seeds first if
  /// the asker prefers them (BEP 33's `noseed`).
  func peers(for infoHash: Data, family: AddressFamily, preferringNonSeeds: Bool, limit: Int, at now: Duration) -> [PeerAddress] {
    guard let peers = torrents[infoHash], limit > 0 else { return [] }
    var chosen = peers.filter { now - $0.value.at < Self.lifetime && PeerAddress(host: $0.key, port: 0).family == family }.shuffled()
    if preferringNonSeeds { chosen.sort { !$0.value.isSeed && $1.value.isSeed } }
    return chosen.prefix(limit).map { PeerAddress(host: $0.key, port: $0.value.port) }
  }

  /// BEP 33: bloom filters of the torrent's seeds and of its other peers, of one kind of address, if any are kept.
  func filters(for infoHash: Data, family: AddressFamily, at now: Duration) -> (seeds: BloomFilter, downloaders: BloomFilter)? {
    guard let peers = torrents[infoHash] else { return nil }
    var seeds = BloomFilter()
    var downloaders = BloomFilter()
    var any = false
    for (host, entry) in peers where now - entry.at < Self.lifetime && PeerAddress(host: host, port: 0).family == family {
      if entry.isSeed { seeds.insert(host) } else { downloaders.insert(host) }
      any = true
    }
    return any ? (seeds, downloaders) : nil
  }

  /// Forgets what wasn't announced again in time.
  mutating func expire(at now: Duration) {
    for (infoHash, peers) in torrents {
      let fresh = peers.filter { now - $0.value.at < Self.lifetime }
      guard fresh.count != peers.count else { continue }
      for host in peers.keys where fresh[host] == nil {
        perHost[host, default: 1] -= 1
        if perHost[host] ?? 0 <= 0 { perHost[host] = nil }
        count -= 1
      }
      torrents[infoHash] = fresh.isEmpty ? nil : fresh
    }
  }
}
