import Foundation
import Synchronization

/// BEP 55's `ut_holepunch` message, an extension message of BEP 10.
///
/// The initiating peer sends a rendezvous to a peer it's connected to, the relaying peer, naming a target that the relay is
/// connected to as well. The relay sends a connect to both, each naming the other, and each opens a uTP connection (BEP 29)
/// to the other at once. An error says why a rendezvous can't be done, and repeats its address exactly.
///
/// The payload isn't bencoded: msg_type, addr_type (0 for IPv4, 1 for IPv6), the address and the port in network byte order,
/// and a four-byte error code that's 0 except in errors. libtorrent leaves the code out of rendezvous and connect, so those
/// are read with or without it. It's always written.
struct HolepunchMessage: Sendable, Hashable {
  static let name = "ut_holepunch"

  enum Kind: UInt8, Sendable {
    case rendezvous = 0
    case connect = 1
    case error = 2
  }

  /// BEP 55's error codes.
  enum Refusal: UInt32, Sendable, CaseIterable {
    /// The target endpoint is invalid.
    case noSuchPeer = 1
    /// The relaying peer isn't connected to the target.
    case notConnected = 2
    /// The target doesn't support holepunching.
    case noSupport = 3
    /// The target endpoint belongs to the relaying peer.
    case noSelf = 4
  }

  /// The longest message: an IPv6 endpoint and the code.
  static let largest = 1 + 1 + 16 + 2 + 4

  let kind: Kind
  /// addr_type, address and port as they came or go, so that an error repeats them exactly as its rendezvous had them.
  let address: Data
  /// The endpoint they name, written as addresses are compared everywhere: an IPv4 address inside an IPv6 one is that IPv4 address.
  let endpoint: PeerAddress
  /// The error's code as it came, unknown ones too, and 0 in the other kinds.
  let code: UInt32

  private init(kind: Kind, address: Data, endpoint: PeerAddress, code: UInt32) {
    self.kind = kind
    self.address = address
    self.endpoint = endpoint
    self.code = code
  }

  /// A rendezvous for `endpoint`, or nil if it isn't an address in numbers.
  static func rendezvous(_ endpoint: PeerAddress) -> HolepunchMessage? { make(.rendezvous, endpoint) }

  /// A connect for `endpoint`, or nil if it isn't an address in numbers.
  static func connect(_ endpoint: PeerAddress) -> HolepunchMessage? { make(.connect, endpoint) }

  private static func make(_ kind: Kind, _ endpoint: PeerAddress) -> HolepunchMessage? {
    guard let compact = endpoint.compact else { return nil }
    return HolepunchMessage(kind: kind, address: Data([endpoint.isIPv6 ? 1 : 0]) + compact, endpoint: endpoint, code: 0)
  }

  /// The error that answers this rendezvous, with its address as it came.
  func refused(_ refusal: Refusal) -> HolepunchMessage {
    HolepunchMessage(kind: .error, address: address, endpoint: endpoint, code: refusal.rawValue)
  }

  /// A connect for the same endpoint, in the same form: what the asker of this rendezvous is sent.
  var connectToSame: HolepunchMessage { HolepunchMessage(kind: .connect, address: address, endpoint: endpoint, code: 0) }

  /// Why the rendezvous can't be done, for an error with a code BEP 55 knows.
  var refusal: Refusal? { kind == .error ? Refusal(rawValue: code) : nil }

  /// Reads a message strictly: a known kind and kind of address, the whole endpoint, and the code where it belongs.
  init(payload: Data) throws {
    // Nothing longer is looked at: an extension message can be as long as the peer likes.
    guard payload.count <= Self.largest else { throw Self.damaged }
    let bytes = [UInt8](payload)
    guard bytes.count >= 2, let kind = Kind(rawValue: bytes[0]) else { throw Self.damaged }
    let length: Int
    switch bytes[1] {
    case 0: length = 4
    case 1: length = 16
    default: throw Self.damaged
    }
    let end = 2 + length + 2
    let rest = bytes.count - end
    // An error has its code. A rendezvous or a connect has it as 0, or not at all.
    guard rest == 4 || (rest == 0 && kind != .error) else { throw Self.damaged }
    let raw = Array(bytes[2..<(2 + length)])
    let host: String
    if length == 4 {
      host = raw.map(String.init).joined(separator: ".")
    } else {
      guard let text = PeerAddress.ipv6Text(raw) else { throw Self.damaged }
      host = PeerAddress.numericHost(text) ?? text
    }
    let port = UInt16(bytes[end - 2]) << 8 | UInt16(bytes[end - 1])
    var code: UInt32 = 0
    if kind == .error {
      code = UInt32(bytes[end]) << 24 | UInt32(bytes[end + 1]) << 16 | UInt32(bytes[end + 2]) << 8 | UInt32(bytes[end + 3])
    }
    self.init(kind: kind, address: Data(bytes[1..<end]), endpoint: PeerAddress(host: host, port: port), code: code)
  }

  /// The payload, with the code always there, as BEP 55 writes it.
  func encoded() -> Data {
    var data = Data([kind.rawValue])
    data.append(address)
    data.appendBE(code)
    return data
  }

  private static let damaged = ChannelError.protocolViolation("bad ut_holepunch message")
}

/// How far an address reaches, for holepunching.
enum HolepunchScope: Sendable, Equatable {
  /// This device, or the one network segment it's on: loopback, link-local and unspecified addresses.
  case nearby
  /// A private network: RFC 1918, the range providers share between customers (100.64.0.0/10), unique local IPv6
  /// (fc00::/7), and IPv6 that isn't global unicast.
  case local
  /// The internet.
  case global

  init(_ address: PeerAddress) {
    // An IPv4 address inside an IPv6 one, as peer exchange passes it on (::ffff:127.0.0.1), reaches as far as that one.
    if let bytes = IPv4Bytes(PeerAddress.numericHost(address.host) ?? address.host) {
      switch (bytes[0], bytes[1]) {
      case (127, _), (0, _), (169, 254): self = .nearby
      case (10, _), (192, 168), (172, 16...31), (100, 64...127): self = .local
      default: self = .global
      }
      return
    }
    // One written with its interface (fe80::1%en0) doesn't convert, and is of one segment anyway.
    guard let compact = address.compact, compact.count == 18 else {
      self = .nearby
      return
    }
    let b = [UInt8](compact)
    if b[0] == 0xFE, b[1] & 0xC0 == 0x80 {
      self = .nearby
    } else if b[0..<15].allSatisfy({ $0 == 0 }) {
      self = .nearby
    } else if b[0] & 0xE0 == 0x20 {
      self = .global
    } else {
      self = .local
    }
  }

  /// Whether a peer at `sender` may have `address` passed on, or connected to, at its word: an address on the internet
  /// always, one of a private network only when the sender is on such a network too, and never this device's segment. So a
  /// stranger on the internet can't make Swirl send to the devices of its home.
  static func allows(_ address: PeerAddress, from sender: PeerAddress) -> Bool {
    guard address.isValidPeer else { return false }
    switch HolepunchScope(address) {
    case .global: return true
    case .local: return HolepunchScope(sender) == .local
    case .nearby: return false
    }
  }
}

/// One connected peer, as the side that introduces sees it.
struct HolepunchPeer: Sendable, Hashable {
  var key: PeerKey
  /// Where its connection comes from.
  var address: PeerAddress
  /// Where others reach it, as peer exchange passes it on.
  var connectable: PeerAddress?
  /// It said in its extension handshake that it speaks `ut_holepunch`.
  var speaksHolepunch: Bool
  var isUTP: Bool

  /// Where the other side of an introduction sends its `syn`: where a uTP connection comes from, which is where its router
  /// lets datagrams back in, and otherwise where it listens, which is usually its uTP port too.
  var meetingPoint: PeerAddress { isUTP ? address : connectable ?? address }

  func isAt(_ endpoint: PeerAddress) -> Bool { address == endpoint || connectable == endpoint }
}

/// What the relaying peer does with a rendezvous (BEP 55), without any connection: the transfer hands it what it knows.
enum HolepunchRelay {
  enum Decision: Sendable, Equatable {
    /// `asker` goes to the peer that asked, and `toTarget` to the target's connection.
    case introduce(asker: HolepunchMessage, target: PeerKey, toTarget: HolepunchMessage)
    /// The error goes back to the peer that asked.
    case refuse(HolepunchMessage)
    /// Nothing is sent.
    case ignore
  }

  /// - Parameters:
  ///   - peers: Every connected peer of the transfer, the asker too.
  ///   - ownHosts: This device's addresses, as far as it knows them.
  static func decide(_ message: HolepunchMessage, from asker: HolepunchPeer, peers: [HolepunchPeer], ownHosts: Set<String>) -> Decision {
    // BEP 55: what comes from a peer that didn't say it speaks it is ignored without a word.
    guard message.kind == .rendezvous, asker.speaksHolepunch else { return .ignore }
    let endpoint = message.endpoint
    // An address that isn't one, or one of a network the asker can't reach, such as this device's own.
    guard HolepunchScope.allows(endpoint, from: asker.address) else { return .refuse(message.refused(.noSuchPeer)) }
    // This device, and libtorrent's reading of it: the asker asked for itself.
    if ownHosts.contains(endpoint.host) || asker.isAt(endpoint) { return .refuse(message.refused(.noSelf)) }
    guard let target = peers.first(where: { $0.key != asker.key && $0.isAt(endpoint) }) else {
      return .refuse(message.refused(.notConnected))
    }
    guard target.speaksHolepunch else { return .refuse(message.refused(.noSupport)) }
    // The target only gets an address it can reach. An asker on a private network can't be met from the internet, and
    // none of BEP 55's codes fits that, so nothing is said.
    let point = asker.meetingPoint
    guard HolepunchScope.allows(point, from: target.address), let toTarget = HolepunchMessage.connect(point) else { return .ignore }
    return .introduce(asker: message.connectToSame, target: target.key, toTarget: toTarget)
  }
}

/// What decides, besides the limits, whether a transfer takes part in holepunching: never for a private torrent (BEP 27),
/// only while uTP is used, only the way the route lets datagrams go straight to the peer or through one interface such as a
/// VPN's, and never to this device, nor to a private network at the word of a peer on the internet.
struct HolepunchConditions: Sendable {
  var isPrivate: Bool
  var usesUTP: Bool
  /// The way the route sends peers' datagrams, to the address in question.
  var way: NetworkDecision
  /// Whether uTP's socket for that kind of address goes that way.
  var socketCarries: Bool
  var ownHosts: Set<String> = []

  /// Whether a punch may go `way`: straight to the peer, or bound to one interface such as a VPN's. Not through a proxy,
  /// whose relay sends from an address and port of its own that no router on the way sees from here, and not while the
  /// route waits or is off.
  static func goes(_ way: NetworkDecision) -> Bool {
    switch way {
    case .direct, .bound: true
    case .proxied, .refused, .wait: false
    }
  }

  /// Whether the transfer speaks `ut_holepunch`: it says so in its handshake, introduces others and answers connects.
  var speaks: Bool { !isPrivate && usesUTP && Self.goes(way) }

  /// Whether a punch to `address` may start, or be asked for, at the word of the peer at `sender`.
  func allows(_ address: PeerAddress, from sender: PeerAddress) -> Bool {
    speaks && socketCarries && !ownHosts.contains(address.host) && HolepunchScope.allows(address, from: sender)
  }
}

/// A few at once, then one every so often.
struct HolepunchBucket: Sendable, Hashable {
  let burst: Double
  /// One more comes back after this long.
  let every: Duration
  private var tokens: Double
  private var updated: ContinuousClock.Instant?

  init(burst: Int, every: Duration) {
    self.burst = Double(burst)
    self.every = every
    tokens = Double(burst)
  }

  /// Takes one, if there's one.
  mutating func take(at now: ContinuousClock.Instant) -> Bool {
    if let updated, now > updated { tokens = min(burst, tokens + (now - updated) / every) }
    // A clock that went back gives nothing back.
    updated = max(updated ?? now, now)
    guard tokens >= 1 else { return false }
    tokens -= 1
    return true
  }
}

/// What one transfer keeps for holepunching: who could introduce it to which address, the rendezvous that wait for
/// their answer, when each address may be asked about again, and how often each peer may ask something of it. Owned by the
/// transfer's actor.
struct ControllerHolepunch {
  struct Hint {
    /// Connected peers that speak `ut_holepunch` and passed the address on by peer exchange, so that they're likely
    /// connected to it, with when they did.
    var relays: [PeerKey: ContinuousClock.Instant] = [:]
    /// BEP 11's flags for it, as the latest message with flags said.
    var flags: UInt8 = 0
    var seen: ContinuousClock.Instant
  }

  struct Ask {
    var relay: PeerKey
    var sent: ContinuousClock.Instant
  }

  /// What one peer may still ask of this transfer.
  struct PeerLimits {
    var rendezvous = HolepunchBucket(burst: 4, every: .seconds(10))
    var connects = HolepunchBucket(burst: 4, every: .seconds(10))
  }

  /// A rendezvous that got no answer in this time is over.
  static let answerTime: Duration = .seconds(20)
  /// The same address isn't asked about more often.
  static let askAgainAfter: Duration = .seconds(10 * 60)
  /// After a relay said that the target doesn't speak it, or is the relay itself.
  static let refusedPause: Duration = .seconds(60 * 60)
  /// Rendezvous that wait for an answer at once.
  static let waitingLimit = 8
  static let hintLimit = 2048
  static let relaysPerHint = 4
  static let pauseLimit = 2048

  var hints: [PeerAddress: Hint] = [:]
  var asked: [PeerAddress: Ask] = [:]
  var notBefore: [PeerAddress: ContinuousClock.Instant] = [:]
  var limits: [PeerKey: PeerLimits] = [:]
  /// Punched connections on their way.
  var punching: Set<PeerAddress> = []
  /// Candidates that only a punch brought, which go again if it fails.
  var added: Set<PeerAddress> = []

  // MARK: Peer exchange

  /// What a peer passed on by peer exchange. Only a peer that speaks `ut_holepunch` can introduce, and only to peers it's
  /// connected to, which are those it passes on, until it drops them.
  mutating func learn(
    added: [PeerAddress], dropped: [PeerAddress], flags: [PeerAddress: UInt8], from relay: PeerKey, introduces: Bool, at now: ContinuousClock.Instant
  ) {
    for address in dropped where hints[address]?.relays[relay] != nil {
      hints[address]?.relays[relay] = nil
      if hints[address]?.relays.isEmpty == true { hints[address] = nil }
    }
    for address in added where address.isValidPeer {
      let flag = flags[address]
      if hints[address] == nil {
        // Only what can lead to a rendezvous is kept: a peer that can introduce, passing on one that says it speaks it.
        guard introduces, let flag, flag & PEXMessage.holepunch != 0 else { continue }
        if hints.count >= Self.hintLimit { trimHints() }
        hints[address] = Hint(seen: now)
      }
      hints[address]?.seen = now
      if let flag { hints[address]?.flags = flag }
      guard introduces else { continue }
      hints[address]?.relays[relay] = now
      if let relays = hints[address]?.relays, relays.count > Self.relaysPerHint, let oldest = relays.min(by: { $0.value < $1.value })?.key {
        hints[address]?.relays[oldest] = nil
      }
    }
  }

  /// The quarter of the hints that were seen longest ago goes.
  private mutating func trimHints() {
    let oldest = hints.sorted { $0.value.seen < $1.value.seen }.prefix(Self.hintLimit / 4).map(\.key)
    for address in oldest { hints[address] = nil }
  }

  /// A peer's connection ended: it introduces nobody anymore, and its answers aren't waited for.
  mutating func lost(_ key: PeerKey) {
    limits[key] = nil
    let affected = hints.compactMap { $0.value.relays[key] != nil ? $0.key : nil }
    for address in affected {
      hints[address]?.relays[key] = nil
      if hints[address]?.relays.isEmpty == true { hints[address] = nil }
    }
    asked = asked.filter { $0.value.relay != key }
  }

  // MARK: Asking

  /// Rendezvous that weren't answered in time are over, and pauses that ran out go.
  mutating func expire(at now: ContinuousClock.Instant) {
    asked = asked.filter { now - $0.value.sent < Self.answerTime }
    if notBefore.count > Self.pauseLimit / 2 { notBefore = notBefore.filter { $0.value > now } }
  }

  /// Whether `target` may be asked about now: nothing waits for it, not too much waits at all, and its pause is over.
  func mayAsk(about target: PeerAddress, at now: ContinuousClock.Instant) -> Bool {
    asked[target] == nil && asked.count < Self.waitingLimit && (notBefore[target].map { now >= $0 } ?? true)
  }

  /// The peer to ask for a rendezvous with `target`: of those that passed it on, the one that did last, which speaks
  /// `ut_holepunch`, isn't the target, and may hear of it.
  func relay(for target: PeerAddress, among peers: [PeerKey: HolepunchPeer]) -> PeerKey? {
    guard let hint = hints[target] else { return nil }
    return hint.relays.sorted { $0.value > $1.value }.lazy.map(\.key).first { key in
      guard let peer = peers[key] else { return false }
      return peer.speaksHolepunch && !peer.isAt(target) && HolepunchScope.allows(target, from: peer.address)
    }
  }

  /// Notes a rendezvous that was sent.
  mutating func sent(_ target: PeerAddress, to relay: PeerKey, at now: ContinuousClock.Instant) {
    asked[target] = Ask(relay: relay, sent: now)
    if notBefore.count >= Self.pauseLimit { notBefore = notBefore.filter { $0.value > now } }
    if notBefore.count < Self.pauseLimit { notBefore[target] = now + Self.askAgainAfter }
  }

  /// The relay couldn't do the rendezvous. One that isn't connected to the target isn't asked about it again, and another
  /// may be at the next failure; a target that doesn't speak it, or is the relay itself, rests for a long while.
  mutating func refused(_ target: PeerAddress, by relay: PeerKey, _ refusal: HolepunchMessage.Refusal?, at now: ContinuousClock.Instant) {
    guard asked[target]?.relay == relay else { return }
    asked[target] = nil
    switch refusal {
    case .noSupport?, .noSelf?:
      hints[target] = nil
      notBefore[target] = now + Self.refusedPause
    case .notConnected?, .noSuchPeer?, nil:
      hints[target]?.relays[relay] = nil
      if hints[target]?.relays.isEmpty == true { hints[target] = nil }
      notBefore[target] = nil
    }
  }

  // MARK: Being asked

  /// Whether this peer may have a rendezvous answered now.
  mutating func takeRendezvous(from key: PeerKey, at now: ContinuousClock.Instant) -> Bool {
    limits[key, default: PeerLimits()].rendezvous.take(at: now)
  }

  /// Whether this peer may start a punch now that nobody here asked for.
  mutating func takeConnect(from key: PeerKey, at now: ContinuousClock.Instant) -> Bool {
    limits[key, default: PeerLimits()].connects.take(at: now)
  }
}

/// What the session's transfers share for holepunching: how often all of them together may ask for a rendezvous, introduce
/// two peers and start a punch that nobody here asked for, how many punched connections run at once, and what came of it.
final class HolepunchGate: Sendable {
  struct Counts: Sendable, Hashable {
    var asked = 0
    var introduced = 0
    var connected = 0
    var failed = 0
  }

  /// Punched connections at once, for every transfer together.
  static let runningLimit = 8

  private struct State {
    var asks = HolepunchBucket(burst: 8, every: .seconds(2))
    var introductions = HolepunchBucket(burst: 16, every: .milliseconds(500))
    var unasked = HolepunchBucket(burst: 8, every: .seconds(2))
    var running = 0
    var counts = Counts()
  }

  private let state = Mutex(State())
  private let clock: @Sendable () -> ContinuousClock.Instant

  init(clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) { self.clock = clock }

  var counts: Counts { state.withLock { $0.counts } }
  var running: Int { state.withLock { $0.running } }

  /// Takes the place of a rendezvous: false while all transfers asked too often lately, or too many punches run.
  func mayAsk() -> Bool {
    let now = clock()
    return state.withLock { s in
      guard s.running < Self.runningLimit, s.asks.take(at: now) else { return false }
      s.counts.asked += 1
      return true
    }
  }

  /// Takes the place of an introduction: false while all transfers introduced too often lately.
  func mayIntroduce() -> Bool {
    let now = clock()
    return state.withLock { s in
      guard s.introductions.take(at: now) else { return false }
      s.counts.introduced += 1
      return true
    }
  }

  /// Takes the place of a punched connection, which `finished` or `release` gives back. One that answers no rendezvous
  /// from here also takes from what may start that way.
  func begin(asked: Bool) -> Bool {
    let now = clock()
    return state.withLock { s in
      guard s.running < Self.runningLimit else { return false }
      if !asked, !s.unasked.take(at: now) { return false }
      s.running += 1
      return true
    }
  }

  /// A punched connection opened, or didn't.
  func finished(connected: Bool) {
    state.withLock { s in
      s.running = max(s.running - 1, 0)
      if connected { s.counts.connected += 1 } else { s.counts.failed += 1 }
    }
  }

  /// A place that was taken, and then not used.
  func release() { state.withLock { $0.running = max($0.running - 1, 0) } }
}

/// Whether peers that are both behind closed routers can meet with another peer's help now, for the Advanced pages.
public struct HolepunchStatus: Sendable, Hashable {
  /// Whether this device takes part now: it asks, introduces and answers.
  public var isOn = false
  /// Why it can't while uTP is on, in words people can read.
  public var problem: String?
  /// Connections that were made this way since Swirl started.
  public var connected = 0
  /// Peers this device introduced to each other since Swirl started.
  public var introduced = 0

  public init() {}
}
