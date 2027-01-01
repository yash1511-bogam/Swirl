import Foundation
import Network
import Testing
@testable import NetworkRoute

/// UDP through SOCKS5 (RFC 1928, UDP ASSOCIATE), and what datagrams from anyone can't do to it.
@Suite("UDP through a proxy", .timeLimit(.minutes(1)))
struct DatagramTests {
  /// Sends every datagram back as it came, header and all, as a proxy's relay would with an answer from there.
  final class UDPEcho: Sendable {
    let port: UInt16
    private let listener: NWListener

    private init(listener: NWListener, port: UInt16) {
      self.listener = listener
      self.port = port
    }

    static func start() async throws -> UDPEcho {
      let parameters = NWParameters.udp
      parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
      let listener = try NWListener(using: parameters)
      listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        echo(connection)
      }
      let (ready, continuation) = AsyncStream<UInt16?>.makeStream()
      listener.stateUpdateHandler = { [weak listener] state in
        switch state {
        case .ready: continuation.yield(listener?.port?.rawValue)
        case .failed, .cancelled: continuation.yield(nil)
        default: break
        }
      }
      listener.start(queue: .global())
      var found: UInt16?
      for await port in ready {
        found = port
        break
      }
      return UDPEcho(listener: listener, port: try #require(found))
    }

    private static func echo(_ connection: NWConnection) {
      connection.receiveMessage { data, _, _, error in
        if let data { connection.send(content: data, completion: .idempotent) }
        if error == nil { echo(connection) }
      }
    }

    func stop() { listener.cancel() }
  }

  // Linux's stand-in for Network.framework only listens for TCP, so the proxy's other end can't be on the same machine there.
  #if canImport(Darwin)
  @Test func goesThroughTheProxy() async throws {
    let udp = try await UDPEcho.start()
    defer { udp.stop() }
    let requests = Notes<SOCKS5.Bound>()
    let proxy = try await FakeSOCKS(udpPort: udp.port).start(noting: requests)
    defer { proxy.stop() }
    let received = AsyncStream<(Data, RouteHost, UInt16)>.makeStream()
    let datagrams = try await ProxyDatagrams.open(ProxyTests.route(.socks5, proxy), router: nil) { payload, host, port in
      received.continuation.yield((payload, host, port))
    }
    defer { datagrams.close() }
    #expect(datagrams.send(Data("ping".utf8), to: .name("router.example"), port: 6881))
    var answers = received.stream.makeAsyncIterator()
    let answer = await answers.next()
    let (payload, host, port) = try #require(answer)
    #expect(payload == Data("ping".utf8))
    #expect(host == .name("router.example"))
    #expect(port == 6881)
    // Where it will send from isn't known before, which RFC 1928 says with zeros.
    #expect(requests.all == [SOCKS5.Bound(host: .address(.anyIPv4), port: 0)])
    #expect(!datagrams.send(Data(count: ProxyDatagrams.largest + 1), to: .name("router.example"), port: 6881))
  }
  #endif

  @Test func aProxyThatRefusesUDPTurnsItOff() async throws {
    let proxy = try await FakeSOCKS().start(noting: Notes())
    defer { proxy.stop() }
    let server = ProxyServer(kind: .socks5, host: "127.0.0.1", port: proxy.port)
    let router = NetworkRouter(rules: RouteRules(everything: .proxy, proxy: server), watchesNetworks: false)
    guard case .proxy(let route) = router.decide(for: .dht, transport: .udp) else {
      Issue.record("No proxy")
      return
    }
    let error = await ProxyTests.failure { _ = try await ProxyDatagrams.open(route, router: router) { _, _, _ in } }
    #expect(error == .proxy(.udpRefused))
    #expect(router.decide(for: .dht, transport: .udp) == .off(.proxyRefusedUDP))
    #expect(router.decide(for: .outgoingPeers, transport: .tcp).isReady)
  }

  @Test func readsHeaders() throws {
    let name = SOCKS5.datagram(Data("x".utf8), to: .name("a.example"), port: 80)
    #expect(SOCKS5.parseDatagram(name)?.host == .name("a.example"))
    let six = SOCKS5.datagram(Data("y".utf8), to: try #require(RouteHost("2001:db8::2")), port: 443)
    #expect(SOCKS5.parseDatagram(six)?.port == 443)
    #expect(SOCKS5.parseDatagram(six)?.payload == Data("y".utf8))
  }

  /// Fragments, other versions, lengths beyond the end, names of nothing, and noise.
  @Test func dropsDamagedDatagrams() {
    let damaged: [[UInt8]] = [
      [], [0, 0], [0, 0, 1, 1, 1, 2, 3, 4, 0, 80], [1, 0, 0, 1, 1, 2, 3, 4, 0, 80], [0, 0, 0, 1, 1, 2, 3], [0, 0, 0, 3, 0, 0, 80],
      [0, 0, 0, 3, 200, 97, 98], [0, 0, 0, 4] + Array(repeating: 1, count: 15), [0, 0, 0, 9, 1, 2, 3, 4, 0, 80], [0, 0, 0, 3, 3, 32, 32, 32, 0, 80],
    ]
    for bytes in damaged { #expect(SOCKS5.parseDatagram(Data(bytes)) == nil, "\(bytes)") }
    var generator = SeededGenerator(seed: 7)
    for _ in 0..<5_000 {
      let count = Int.random(in: 0..<300, using: &generator)
      let bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
      _ = SOCKS5.parseDatagram(Data(bytes))
    }
  }

  /// A STUN server's answer can come from anyone who can send a datagram (RFC 8489): only the answer to this request counts,
  /// and every length in it has to fit.
  @Test func readsOnlyTheAnswerToItsRequest() throws {
    let id = [UInt8](repeating: 7, count: 12)
    let answer = RouteFuzz.stunAnswer([203, 0, 113, 5], port: 6_881, id: id, xor: true)
    let found = try #require(STUN.mappedAddress(in: answer, id: id))
    #expect(found.address == NumericAddress("203.0.113.5"))
    #expect(found.port == 6_881)
    let six = RouteFuzz.stunAnswer([0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [1], port: 443, id: id, xor: true)
    #expect(STUN.mappedAddress(in: six, id: id)?.address == NumericAddress("2001:db8::1"))
    // The older MAPPED-ADDRESS counts only without the XOR one, which nothing on the way changes by mistake.
    let plain = RouteFuzz.stunAnswer([198, 51, 100, 7], port: 1, id: id, xor: false)
    #expect(STUN.mappedAddress(in: plain, id: id)?.address == NumericAddress("198.51.100.7"))
    var both = Data(plain.prefix(20)) + plain.dropFirst(20) + answer.dropFirst(20)
    both[3] = UInt8(both.count - 20)
    #expect(STUN.mappedAddress(in: both, id: id)?.address == NumericAddress("203.0.113.5"))

    func changed(_ change: (inout [UInt8]) -> Void) -> Data {
      var bytes = [UInt8](answer)
      change(&bytes)
      return Data(bytes)
    }
    let damaged: [Data] = [
      changed { $0[0] = 0x00 }, changed { $0[1] = 0x11 }, changed { $0[4] ^= 1 }, changed { $0[19] ^= 1 }, changed { $0[3] += 1 },
      changed { $0[3] += 4 }, changed { $0[23] += 4 }, changed { $0[23] -= 4 }, changed { $0[24] = 1 }, changed { $0[25] = 3 },
      Data(answer.prefix(19)), answer + Data(count: STUN.largest),
    ]
    for (index, data) in damaged.enumerated() { #expect(STUN.mappedAddress(in: data, id: id) == nil, "\(index)") }
    #expect(STUN.mappedAddress(in: answer, id: Array(id.prefix(11))) == nil)
  }
}

/// The same noise on every run.
struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64
  init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}
