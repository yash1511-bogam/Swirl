import Foundation
import Network
import Synchronization

/// PCP's messages (RFC 6887), as far as Swirl uses them: MAP, which opens a port in a NAT or an IPv6 firewall, and ANNOUNCE,
/// which only asks for the server's epoch. Everything that comes back is checked against what was asked before it's believed.
enum PCP {
  static let version: UInt8 = 2
  static let headerSize = 24
  static let mapSize = 36
  /// The most a server may send (RFC 6887 section 7).
  static let largest = 1100

  enum Opcode: UInt8, Sendable {
    case announce = 0
    case map = 1
  }

  /// RFC 6887 section 7.4.
  enum Result: UInt8, Sendable {
    case success = 0
    case unsupportedVersion = 1
    case notAuthorized = 2
    case malformedRequest = 3
    case unsupportedOpcode = 4
    case unsupportedOption = 5
    case malformedOption = 6
    case networkFailure = 7
    case noResources = 8
    case unsupportedProtocol = 9
    case userExceededQuota = 10
    case cannotProvideExternal = 11
    case addressMismatch = 12
    case excessiveRemotePeers = 13
  }

  /// IANA's numbers for the transports.
  static func protocolNumber(_ transport: NetworkRequest.Transport) -> UInt8 { transport == .tcp ? 6 : 17 }

  struct MapFields: Sendable, Hashable {
    var nonce: Data
    var protocolNumber: UInt8
    var internalPort: UInt16
    /// The suggested port in a request, the assigned one in an answer.
    var externalPort: UInt16
    var externalAddress: String
  }

  struct Response: Sendable, Hashable {
    var opcode: UInt8
    var result: UInt8
    var lifetime: UInt32
    var epoch: UInt32
    var map: MapFields?

    var isSuccess: Bool { result == Result.success.rawValue }
  }

  /// What came back from the server's port.
  enum Answer: Sendable, Hashable {
    case pcp(Response)
    /// The server only speaks NAT-PMP, and said so in NAT-PMP's words (RFC 6887 section 9).
    case onlyNATPMP
  }

  // MARK: Writing

  /// A request's common header. `client` is this device's address that the server sees, as an IPv4-mapped one for IPv4.
  static func header(_ opcode: Opcode, lifetime: UInt32, client: String) -> Data? {
    guard let address = sixteenBytes(client) else { return nil }
    var data = Data([version, opcode.rawValue, 0, 0])
    data.appendBE(lifetime)
    data.append(address)
    return data
  }

  static func mapRequest(
    nonce: Data, transport: NetworkRequest.Transport, internalPort: UInt16, suggestedPort: UInt16, lifetime: UInt32, client: String,
    family: AddressFamily
  ) -> Data? {
    guard nonce.count == 12, var data = header(.map, lifetime: lifetime, client: client) else { return nil }
    data.append(nonce)
    data.append(contentsOf: [protocolNumber(transport), 0, 0, 0])
    data.appendBE(internalPort)
    data.appendBE(suggestedPort)
    // No preference for the outside address: all zeros, as an IPv4-mapped one for IPv4.
    data.append(sixteenBytes(family == .ipv4 ? "0.0.0.0" : "::") ?? Data(count: 16))
    return data
  }

  static func announceRequest(client: String) -> Data? { header(.announce, lifetime: 0, client: client) }

  // MARK: Reading

  /// Reads what the server sent, or nil if it isn't a response at all. A NAT-PMP server's refusal of the version is told apart.
  static func parse(_ data: Data) -> Answer? {
    let bytes = [UInt8](data)
    guard bytes.count >= 2 else { return nil }
    if bytes[0] == 0 {
      // NAT-PMP's "Unsupported Version": version 0, a response's opcode, and result 1.
      guard bytes.count >= 4, bytes[1] & 0x80 != 0, UInt16(bytes[2]) << 8 | UInt16(bytes[3]) == 1 else { return nil }
      return .onlyNATPMP
    }
    guard bytes.count >= headerSize, bytes.count <= largest, bytes.count % 4 == 0, bytes[0] == version, bytes[1] & 0x80 != 0 else {
      return nil
    }
    let data = Data(bytes)
    var response = Response(opcode: bytes[1] & 0x7F, result: bytes[3], lifetime: data.uint32BE(at: 4), epoch: data.uint32BE(at: 8))
    if response.opcode == Opcode.map.rawValue, bytes.count >= headerSize + mapSize {
      let start = headerSize
      guard let address = text(Array(bytes[(start + 20)..<(start + 36)])) else { return nil }
      response.map = MapFields(
        nonce: Data(bytes[start..<(start + 12)]), protocolNumber: bytes[start + 12], internalPort: data.uint16BE(at: start + 16),
        externalPort: data.uint16BE(at: start + 18), externalAddress: address)
    }
    return .pcp(response)
  }

  /// An address in PCP's 16 bytes: IPv6 as it is, IPv4 behind `::ffff:`.
  static func sixteenBytes(_ host: String) -> Data? {
    let plain = host.split(separator: "%").first.map(String.init) ?? host
    if let four = IPv4Bytes(plain) { return Data([UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + four) }
    guard let compact = PeerAddress(host: plain, port: 0).compact, compact.count == 18 else { return nil }
    return compact.prefix(16)
  }

  /// The address in 16 bytes as text: an IPv4-mapped one as IPv4.
  static func text(_ bytes: [UInt8]) -> String? {
    guard bytes.count == 16 else { return nil }
    if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return bytes[12...].map(String.init).joined(separator: ".") }
    return PeerAddress.ipv6Text(bytes)
  }
}

/// NAT-PMP's messages (RFC 6886): the outside address, and mapping a port for TCP or UDP.
enum NATPMP {
  /// RFC 6886 section 3.5.
  enum Result: UInt16, Sendable {
    case success = 0
    case unsupportedVersion = 1
    /// Such as when the person turned it off on the router.
    case notAuthorized = 2
    /// Such as when the router has no address outside yet.
    case networkFailure = 3
    case outOfResources = 4
    case unsupportedOpcode = 5
  }

  struct Response: Sendable, Hashable {
    var opcode: UInt8
    var result: UInt16
    var epoch: UInt32
    /// Opcode 0's answer.
    var externalAddress: String?
    /// A mapping's answer.
    var internalPort: UInt16?
    var externalPort: UInt16?
    var lifetime: UInt32?

    var isSuccess: Bool { result == Result.success.rawValue }
  }

  static func addressRequest() -> Data { Data([0, 0]) }

  static func mapRequest(transport: NetworkRequest.Transport, internalPort: UInt16, suggestedPort: UInt16, lifetime: UInt32) -> Data {
    var data = Data([0, transport == .udp ? 1 : 2, 0, 0])
    data.appendBE(internalPort)
    data.appendBE(suggestedPort)
    data.appendBE(lifetime)
    return data
  }

  /// Reads an answer, or nil if it isn't one. A refusal may be shorter than its opcode's answer, and says only why.
  static func parse(_ data: Data) -> Response? {
    let bytes = [UInt8](data)
    guard bytes.count >= 8, bytes.count <= 1100, bytes[0] == 0, bytes[1] & 0x80 != 0 else { return nil }
    let data = Data(bytes)
    var response = Response(opcode: bytes[1] & 0x7F, result: data.uint16BE(at: 2), epoch: data.uint32BE(at: 4))
    guard response.isSuccess else { return response }
    switch response.opcode {
    case 0:
      guard bytes.count >= 12 else { return nil }
      response.externalAddress = bytes[8..<12].map(String.init).joined(separator: ".")
    case 1, 2:
      guard bytes.count >= 16 else { return nil }
      response.internalPort = data.uint16BE(at: 8)
      response.externalPort = data.uint16BE(at: 10)
      response.lifetime = data.uint32BE(at: 12)
    default:
      return nil
    }
    return response
  }
}

/// Tells from the server's epoch whether it lost its mappings, such as after a restart (RFC 6887 section 8.5, RFC 6886
/// section 3.6): its clock went back, or ran much faster or slower than this device's since the last answer.
struct EpochWatch: Sendable {
  private var last: (epoch: UInt32, at: ContinuousClock.Instant)?

  /// Notes an answer's epoch. True if the server forgot what it had.
  mutating func lostState(epoch: UInt32, at now: ContinuousClock.Instant = .now) -> Bool {
    defer { last = (epoch, now) }
    guard let last else { return false }
    let server = Double(epoch) - Double(last.epoch)
    let elapsed = now - last.at
    let client = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    if server < -1 { return true }
    return client + 2 < server - server / 16 || server + 2 < client - client / 16
  }

  mutating func reset() { last = nil }
}

/// A UDP socket for asking one router, made through the factory: requests go out, and only what comes back from the
/// router's own address and port is looked at.
final class RouterSocket: Sendable {
  let server: PeerAddress
  private let socket: UDPSocket
  private let route: NetworkDecision.Route
  private let factory: NetworkFactory
  private let inbox: Locked<[Data]>
  private let arrived: ChangeSignal

  /// Answers that wait to be read. More are dropped: nothing sends that many unless it's hostile.
  static let inboxLimit = 32

  /// - Parameter source: One of this device's addresses to send from, which PCP over IPv6 needs.
  init(server: PeerAddress, source: String? = nil, factory: NetworkFactory) throws {
    let inbox = Locked<[Data]>([]), arrived = ChangeSignal()
    let made = try factory.routerSocket(family: server.family, source: source) { data, from in
      guard from.port == server.port, RouterSocket.isSame(from.host, server.host) else { return }
      let isKept = inbox.withLock { inbox -> Bool in
        guard inbox.count < RouterSocket.inboxLimit else { return false }
        inbox.append(data)
        return true
      }
      if isKept { arrived.signal() }
    }
    socket = made.0
    route = made.1
    self.inbox = inbox
    self.arrived = arrived
    self.server = server
    self.factory = factory
  }

  /// Whether two numeric hosts are the same address. A link-local one names its interface by number or by name, so that's left out.
  static func isSame(_ one: String, _ other: String) -> Bool {
    func plain(_ host: String) -> String {
      let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
      return PeerAddress.numericHost(bare) ?? bare.lowercased()
    }
    return plain(one) == plain(other)
  }

  /// Sends `request` and waits for an answer that `accept` takes, sending it again after `firstWait` and then after twice as
  /// long each time, as RFC 6886 says, `attempts` times in all. Nil if nothing fitting came back.
  func exchange<Answer: Sendable>(
    _ request: Data, attempts: Int, firstWait: Duration, accept: @Sendable (Data) -> Answer?
  ) async throws -> Answer? {
    var wait = firstWait
    for _ in 0..<max(attempts, 1) {
      try Task.checkCancellation()
      // Whatever came late for an earlier question isn't the answer to this one, unless `accept` says it is.
      if case .refused(let why) = factory.send(request, to: server, traffic: .portMapping, isPrivate: nil, through: socket, madeFor: route) {
        throw NetworkRefusal.refused(why)
      }
      let deadline = ContinuousClock.now + wait
      while true {
        let generation = arrived.generation
        let datagrams = inbox.withLock { inbox -> [Data] in
          defer { inbox = [] }
          return inbox
        }
        for datagram in datagrams { if let answer = accept(datagram) { return answer } }
        let left = deadline - .now
        guard left > .zero else { break }
        await arrived.wait(after: generation, atMost: left)
        try Task.checkCancellation()
      }
      wait *= 2
    }
    return nil
  }

  /// Sends without waiting, such as a last removal while quitting.
  func post(_ request: Data) {
    _ = factory.send(request, to: server, traffic: .portMapping, isPrivate: nil, through: socket, madeFor: route)
  }

  func close() { socket.close() }
}

extension NetworkFactory {
  /// A UDP socket for port mapping, on a port of the system's choice, made the way the policy says for that traffic.
  func routerSocket(family: AddressFamily, source: String?, handler: @escaping @Sendable (Data, PeerAddress) -> Void) throws
    -> (UDPSocket, NetworkDecision.Route)
  {
    let request = NetworkRequest(traffic: .portMapping, direction: .listening, transport: .udp, target: .port(0, family), isPrivate: nil)
    let decision = decide(request)
    var interface: NWInterface?
    switch decision {
    case .direct: break
    case .bound(let wanted):
      guard let system = systemInterface(for: wanted) else { throw NetworkRefusal.missingInterface(wanted.name) }
      interface = system
    case .proxied: throw NetworkRefusal.unsupported
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
    let socket = try UDPSocket(
      port: 0, address: source, family: family, largest: 2048, interface: interface, queue: DispatchQueue(label: "Swirl.router", qos: .utility),
      handler: handler)
    return (socket, decision.route)
  }

  /// A socket that hears routers' announcements of a restart, on `port` and, where it can join it, in `group`.
  func announcementSocket(port: UInt16, group: String?, handler: @escaping @Sendable (Data, PeerAddress) -> Void) throws -> UDPSocket {
    let request = NetworkRequest(traffic: .portMapping, direction: .listening, transport: .udp, target: .port(port, .ipv4), isPrivate: nil)
    let decision = decide(request)
    var interface: NWInterface?
    switch decision {
    case .direct: break
    case .bound(let wanted):
      guard let system = systemInterface(for: wanted) else { throw NetworkRefusal.missingInterface(wanted.name) }
      interface = system
    case .proxied: throw NetworkRefusal.unsupported
    case .refused(let why): throw NetworkRefusal.refused(why)
    case .wait: throw NetworkRefusal.waiting
    }
    let socket = try UDPSocket(
      port: port, reuse: true, family: .ipv4, largest: 1100, interface: interface, queue: DispatchQueue(label: "Swirl.router.announce", qos: .utility)
    ) { [weak self] data, from in
      guard let self, self.admission(.portMapping, .udp, from: from) != nil else { return }
      handler(data, from)
    }
    // iOS lets only apps with Apple's permission for multicast join a group. Without it, only what the router sends to this
    // device itself is heard.
    if let group { try? socket.joinMulticastGroup(group) }
    return socket
  }
}
