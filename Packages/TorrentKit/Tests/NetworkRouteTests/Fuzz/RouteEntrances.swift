import Foundation
import Synchronization
@testable import NetworkRoute

/// NetworkRoute's entrances for the attack tests: what proxies answer. Packages/TorrentKit/Fuzz links this file, and
/// FuzzRegressionTests replays what once broke one of them, so both run the same code.
enum RouteFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)
  typealias Exchange = (name: String, maxLength: Int, isolated: Bool, seeds: @Sendable () -> [Data], run: @Sendable (Data) async throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("socks5-datagram", 1 << 16, { datagramSeeds }, { try socksDatagram($0) }),
    ("http-head", 1 << 16, { headSeeds }, { try httpHead($0) }),
    ("stun", 1 << 11, { stunSeeds }, { try stun($0) }),
    ("name-answer", 1 << 14, { nameSeeds }, { try nameAnswer($0) }),
    ("tls-records", 1 << 16, { tlsSeeds }, { try tlsRecords($0) }),
  ]

  static let exchanges: [Exchange] = [("proxy-answer", 1 << 16, true, { answerSeeds }, { try await proxyAnswer($0) })]

  /// A datagram that came through a SOCKS5 proxy (RFC 1928): what's taken is what came after the address.
  static func socksDatagram(_ input: Data) throws {
    guard let (_, _, payload) = SOCKS5.parseDatagram(input) else { return }
    guard input.count >= payload.count + 7, input.suffix(payload.count) == payload else { throw Violation("a datagram's payload isn't what came after its address") }
  }

  /// The head of an HTTP request or answer, without its empty line, as relays and proxies read it.
  static func httpHead(_ input: Data) throws {
    guard let head = try? HTTPHead.parse(input) else { return }
    guard head.fields.count <= HTTPHead.fieldLimit else { throw Violation("a head with \(head.fields.count) fields was taken") }
  }

  /// A proxy's answer: to SOCKS5's CONNECT or UDP ASSOCIATE (the first byte says which), or to HTTP's CONNECT. What's
  /// taken is no more than the proxy sent, and what came after the answer is handed on as it was.
  static func proxyAnswer(_ input: Data) async throws {
    guard let kind = input.first else { return }
    let stream = MemoryStream(Data(input.dropFirst()))
    switch kind % 3 {
    case 0, 1:
      guard let bound = try? await SOCKS5.readReply(from: stream, for: kind % 3 == 0 ? .connect : .associate) else { return }
      let taken = stream.taken
      guard taken.count >= 6, bound.port == UInt16(taken[taken.endIndex - 2]) << 8 | UInt16(taken[taken.endIndex - 1]) else {
        throw Violation("a SOCKS5 answer was taken for port \(bound.port)")
      }
    default:
      guard let rest = try? await HTTPConnect.connect(stream, to: .name("example.org"), port: 443, login: nil) else { return }
      guard stream.taken.suffix(rest.count) == rest else { throw Violation("what came after a proxy's answer was handed on changed") }
    }
  }

  /// What a TLS server sends, as TLSStream looks at it before the library does: the same in two pieces as in one, and never more
  /// than the handshake's limit taken.
  static func tlsRecords(_ input: Data) throws {
    var whole = TLSRecords()
    let wholeFails = (try? whole.check(input)) == nil
    var pieces = TLSRecords()
    let cut = input.isEmpty ? 0 : Int(input[input.startIndex]) % (input.count + 1)
    let piecesFail = (try? pieces.check(input.prefix(cut))) == nil || (try? pieces.check(input.dropFirst(cut))) == nil
    guard wholeFails == piecesFail else { throw Violation("TLS records read differently in two pieces") }
    guard wholeFails || (whole.serverVersion == pieces.serverVersion && whole.alert == pieces.alert) else {
      throw Violation("what was noted of TLS records depends on how they came")
    }
    guard wholeFails || input.count <= TLSRecords.handshakeLimit else { throw Violation("more than a handshake may have was taken") }
  }

  /// Bytes from a proxy that are all there at once, and then the end.
  final class MemoryStream: ByteStream {
    private let state: Mutex<(rest: Data, taken: Data)>
    init(_ data: Data) { state = Mutex((data, Data())) }

    var remoteAddress: NumericAddress? { nil }
    /// What was read so far.
    var taken: Data { state.withLock { $0.taken } }

    func receive(exactly count: Int) async throws -> Data { try take(count, isExact: true) }
    func receive(upTo maximum: Int) async throws -> Data { try take(maximum, isExact: false) }
    func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) { completion(nil) }
    func close() {}

    private func take(_ count: Int, isExact: Bool) throws -> Data {
      try state.withLock { state in
        guard count > 0, isExact ? state.rest.count >= count : !state.rest.isEmpty else { throw RouteError.closed }
        let part = Data(state.rest.prefix(count))
        state.rest = Data(state.rest.dropFirst(part.count))
        state.taken += part
        return part
      }
    }
  }

  private static var datagramSeeds: [Data] {
    [
      Data([0, 0, 0, 1, 203, 0, 113, 7, 0x1A, 0xE1]) + Data("payload".utf8),
      Data([0, 0, 0, 3, 11]) + Data("example.org".utf8) + Data([1, 187]) + Data("d1:ad2:id20:".utf8),
      Data([0, 0, 0, 4]) + Data(repeating: 0x20, count: 16) + Data([0, 53, 1]), Data([0, 0, 1, 1, 1, 2, 3, 4, 0, 1]),
    ]
  }

  private static var headSeeds: [Data] {
    [
      "HTTP/1.1 200 Connection established\r\nProxy-Agent: fuzz", "CONNECT example.org:443 HTTP/1.1\r\nHost: example.org:443",
      "HTTP/1.0 407 Login\r\nProxy-Authenticate: Basic realm=\"x\"\r\nProxy-Authenticate: NTLM", "HTTP/1.1 99 Odd\r\n folded: line",
    ].map { Data($0.utf8) }
  }

  private static var answerSeeds: [Data] {
    [
      Data([0, 5, 0, 0, 1, 127, 0, 0, 1, 0x1F, 0x90]), Data([1, 5, 0, 0, 3, 9]) + Data("relay.net".utf8) + Data([0x13, 0x88]),
      Data([0, 5, 0, 0, 4]) + Data(repeating: 0, count: 15) + Data([1, 0, 80]), Data([1, 5, 1, 0, 1]),
      Data([2]) + Data("HTTP/1.1 200 OK\r\n\r\nalready data".utf8), Data([2]) + Data("HTTP/1.1 407 No\r\nProxy-Authenticate: Digest\r\n\r\n".utf8),
    ]
  }

  private static var tlsSeeds: [Data] {
    [
      // ServerHello of TLS 1.2, then change_cipher_spec; an alert in plaintext (protocol_version); an HTTP proxy's answer.
      Data([22, 3, 3, 0, 6, 2, 0, 0, 70, 3, 3, 20, 3, 3, 0, 1, 1]), Data([21, 3, 1, 0, 2, 2, 70]), Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8),
      // A record longer than TLS allows, and application data with an empty record after it.
      Data([23, 3, 3, 0x48, 0x01]), Data([23, 3, 3, 0, 3, 1, 2, 3, 23, 3, 3, 0, 0]),
    ]
  }
}
