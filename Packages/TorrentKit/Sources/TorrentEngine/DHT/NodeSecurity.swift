import Foundation

/// BEP 42: node IDs that belong to the address they're used from.
///
/// The first 21 bits of an ID come from a CRC32C of the address, so that nobody can choose IDs right next to an info hash,
/// which is how searches for it would be taken over: an address yields only 8 such beginnings. Nodes on local networks are
/// exempt, because many of them share few addresses there.
enum NodeIdentity {
  private static let table: [UInt32] = (0..<256).map { index in
    var crc = UInt32(index)
    for _ in 0..<8 { crc = crc & 1 != 0 ? (crc >> 1) ^ 0x82F6_3B78 : crc >> 1 }
    return crc
  }

  /// CRC32C (Castagnoli), as BEP 42 uses it.
  static func crc32c<Bytes: Sequence>(_ bytes: Bytes) -> UInt32 where Bytes.Element == UInt8 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    return crc ^ 0xFFFF_FFFF
  }

  /// The bytes of an address that its ID depends on: all four of IPv4, the first eight of IPv6. Nil for a name.
  static func addressBytes(_ host: String) -> [UInt8]? {
    guard let compact = PeerAddress(host: host, port: 0).compact else { return nil }
    return compact.count == 6 ? Array(compact.prefix(4)) : Array(compact.prefix(8))
  }

  /// The CRC that the IDs for an address and the random number `r` (0 to 7) start with.
  static func prefixCRC(_ bytes: [UInt8], r: UInt8) -> UInt32 {
    let mask: [UInt8] = bytes.count == 4 ? [0x03, 0x0F, 0x3F, 0xFF] : [0x01, 0x03, 0x07, 0x0F, 0x1F, 0x3F, 0x7F, 0xFF]
    var masked = zip(bytes, mask).map { $0 & $1 }
    masked[0] |= (r & 0x07) << 5
    return crc32c(masked)
  }

  /// A new ID for this node at `host`: random, except for what BEP 42 asks for. The last byte is `random`, whose lowest three
  /// bits are the `r` of the CRC. Nil if `host` isn't an address.
  static func makeID(for host: String, random: UInt8 = .random(in: 0...255)) -> Data? {
    guard let bytes = addressBytes(host) else { return nil }
    let crc = prefixCRC(bytes, r: random & 0x07)
    var id = Data.random(count: 20)
    id[0] = UInt8(truncatingIfNeeded: crc >> 24)
    id[1] = UInt8(truncatingIfNeeded: crc >> 16)
    id[2] = (UInt8(truncatingIfNeeded: crc >> 8) & 0xF8) | (id[2] & 0x07)
    id[19] = random
    return id
  }

  /// Whether `id` belongs to `host` (BEP 42), or `host` is on a local network, where that isn't asked.
  static func fits(_ id: Data, _ host: String) -> Bool {
    if isExempt(host) { return true }
    guard id.count == 20, let bytes = addressBytes(host) else { return false }
    let start = id.startIndex
    let crc = prefixCRC(bytes, r: id[start + 19] & 0x07)
    return id[start] == UInt8(truncatingIfNeeded: crc >> 24) && id[start + 1] == UInt8(truncatingIfNeeded: crc >> 16)
      && id[start + 2] & 0xF8 == UInt8(truncatingIfNeeded: crc >> 8) & 0xF8
  }

  /// Addresses that BEP 42 doesn't ask about: 10/8, 172.16/12, 192.168/16, 169.254/16 and 127/8, and IPv6's local ones.
  static func isExempt(_ host: String) -> Bool { PeerAddress(host: host, port: 1).isLocalNetwork }
}

/// The small network an address is in: /24 for IPv4 and /64 for IPv6, which one household or one server usually has.
/// Limits count nodes by it, so that many addresses of one network count as one. Local networks have none: everyone there
/// is near, and few.
struct NetworkKey: Hashable, Sendable {
  let bytes: Data

  init?(_ host: String) {
    guard !NodeIdentity.isExempt(host), let compact = PeerAddress(host: host, port: 0).compact else { return nil }
    bytes = compact.count == 6 ? Data(compact.prefix(3)) : Data(compact.prefix(8))
  }
}

/// Where others see this device, from the `ip` that answers carry (BEP 42).
///
/// Each small network has one vote, its latest, so that no single network, nor anyone who controls one, can move this
/// node's ID: an address wins once enough networks name it, and two thirds of all that voted recently.
struct AddressVotes: Sendable {
  static let needed = 8
  static let lifetime: Duration = .seconds(30 * 60)
  static let limit = 256

  private struct Vote: Sendable {
    var host: String
    var at: Duration
  }

  private var votes: [NetworkKey: Vote] = [:]

  mutating func add(_ host: String, from voter: PeerAddress, at now: Duration) {
    // Nodes on the local network see this device's local address, which says nothing about the outside. An address that no
    // one could be reached at, such as 0.0.0.0 or a group's, is no vote either.
    guard let network = NetworkKey(voter.host), let numeric = PeerAddress.numericHost(host), !NodeIdentity.isExempt(numeric),
      PeerAddress(host: numeric, port: 1).isValidPeer
    else { return }
    if votes[network] == nil, votes.count >= Self.limit, let oldest = votes.min(by: { $0.value.at < $1.value.at })?.key {
      votes[oldest] = nil
    }
    votes[network] = Vote(host: numeric, at: now)
  }

  /// The address that clearly most networks name now, if one does.
  func agreed(at now: Duration) -> String? {
    var counts: [String: Int] = [:]
    var total = 0
    for vote in votes.values where now - vote.at < Self.lifetime {
      counts[vote.host, default: 0] += 1
      total += 1
    }
    guard let best = counts.max(by: { $0.value < $1.value }), best.value >= Self.needed, best.value * 3 >= total * 2 else { return nil }
    return best.key
  }

  /// Another network: what was said before is out of date.
  mutating func removeAll() { votes.removeAll() }

  /// How many networks name each address now, for the connection check (TorrentSession+Reachability.swift).
  func tally(at now: Duration) -> [String: Int] {
    var counts: [String: Int] = [:]
    for vote in votes.values where now - vote.at < Self.lifetime { counts[vote.host, default: 0] += 1 }
    return counts
  }
}

/// How often one address may ask, and everyone together.
///
/// Every answer costs upload, and an answer to a question with a forged sender goes to whoever was named: without a limit,
/// this node would be a tool against them. What goes over the limit is dropped, as if it had been lost.
struct QueryLimiter: Sendable {
  static let burst = 16.0
  static let perSecond = 2.0
  static let totalBurst = 400.0
  static let totalPerSecond = 200.0
  static let tracked = 4096

  private struct Allowance: Sendable {
    var tokens: Double
    var at: Duration
  }

  private var allowances: [String: Allowance] = [:]
  private var total = Allowance(tokens: QueryLimiter.totalBurst, at: .zero)

  mutating func allows(_ host: String, at now: Duration) -> Bool {
    total.tokens = min(Self.totalBurst, total.tokens + Self.seconds(now - total.at) * Self.totalPerSecond)
    total.at = now
    guard total.tokens >= 1 else { return false }
    var allowance = allowances[host] ?? Allowance(tokens: Self.burst, at: now)
    allowance.tokens = min(Self.burst, allowance.tokens + Self.seconds(now - allowance.at) * Self.perSecond)
    allowance.at = now
    if allowances[host] == nil, allowances.count >= Self.tracked { forget(at: now) }
    guard allowance.tokens >= 1 else {
      allowances[host] = allowance
      return false
    }
    allowance.tokens -= 1
    total.tokens -= 1
    allowances[host] = allowance
    return true
  }

  /// Addresses whose allowance is whole again need no entry. If that isn't enough, the half that asked longest ago go.
  private mutating func forget(at now: Duration) {
    allowances = allowances.filter { $0.value.tokens + Self.seconds(now - $0.value.at) * Self.perSecond < Self.burst }
    guard allowances.count >= Self.tracked / 2 else { return }
    let newest = allowances.sorted { $0.value.at > $1.value.at }.prefix(Self.tracked / 2)
    allowances = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
  }

  static func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return max(Double(parts.seconds) + Double(parts.attoseconds) / 1e18, 0)
  }
}

/// The tokens that `get_peers` hands out and `announce_peer` has to bring back (BEP 5): a hash of the asker's address and a
/// secret that changes every five minutes. A token is good while its secret or the one before is in use, so for five to ten
/// minutes, and only from the address it was given to.
struct TokenKeeper: Sendable {
  static let rotation: Duration = .seconds(300)
  static let length = 8

  private var secret = Data.random(count: 16)
  private var previous = Data.random(count: 16)
  private let start: Duration
  private var period: Int64 = 0

  init(now: Duration) { start = now }

  mutating func token(for host: String, at now: Duration) -> Data {
    rotate(at: now)
    return Self.token(host, secret)
  }

  mutating func isValid(_ token: Data, for host: String, at now: Duration) -> Bool {
    rotate(at: now)
    return token == Self.token(host, secret) || token == Self.token(host, previous)
  }

  private mutating func rotate(at now: Duration) {
    let current = Int64(((now - start) / Self.rotation).rounded(.down))
    guard current > period else { return }
    // After more than one period, the secret before the current one is gone as well.
    previous = current == period + 1 ? secret : Data.random(count: 16)
    secret = Data.random(count: 16)
    period = current
  }

  private static func token(_ host: String, _ secret: Data) -> Data {
    let address = PeerAddress(host: host, port: 0).compact.map { Data($0.dropLast(2)) } ?? Data(host.utf8)
    return Data(Hashing.sha1(address + secret).prefix(length))
  }
}
