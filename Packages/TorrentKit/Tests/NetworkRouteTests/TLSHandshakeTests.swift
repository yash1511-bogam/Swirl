#if os(Linux)
import COpenSSL
import Crypto
import Foundation
import Synchronization
import Testing
@testable import NetworkRoute

/// TLSStream's handshakes on Linux, in memory, against remote control's server side (Linux/COpenSSL), with authorities and
/// certificates made for each test: nothing depends on the network, the internet's authorities or the date.
@Suite("TLS handshakes", .timeLimit(.minutes(1)))
struct TLSHandshakeTests {
  static let proxy = RouteHost.name("proxy.example.test")

  @Test func acceptsACertificateForTheName() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: ["proxy.example.test"], by: authority)
    let (stream, server) = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: leaf)
    defer { stream.close() }
    let request = Data("CONNECT example.org:443 HTTP/1.1\r\nHost: example.org:443\r\n\r\n".utf8)
    try await stream.send(request)
    #expect(try await stream.receive(exactly: request.count) == request)
    #expect(server.heard == request)
  }

  @Test func refusesAnAuthorityThisDeviceDoesntTrust() async throws {
    let authority = try Made.authority(), other = try Made.authority()
    let leaf = try Made.leaf(names: ["proxy.example.test"], by: authority)
    await #expect(throws: TLSProblem.untrusted("proxy.example.test")) {
      _ = try await Self.connect(to: Self.proxy, trusting: [other.der], showing: leaf)
    }
  }

  @Test func refusesACertificateThatMadeItself() async throws {
    let authority = try Made.authority()
    let alone = try Made.leaf(names: ["proxy.example.test"], by: nil)
    await #expect(throws: TLSProblem.untrusted("proxy.example.test")) {
      _ = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: alone)
    }
  }

  @Test func refusesAnotherName() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: ["other.example.test"], by: authority)
    await #expect(throws: TLSProblem.wrongName("proxy.example.test")) {
      _ = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: leaf)
    }
  }

  /// Browsers and Apple's systems read names only from the alternative names, and so does Swirl everywhere.
  @Test func refusesANameThatsOnlyTheCommonName() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: [], commonName: "proxy.example.test", by: authority)
    await #expect(throws: TLSProblem.wrongName("proxy.example.test")) {
      _ = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: leaf)
    }
  }

  @Test func takesAWildcardForOneWholeLabel() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: ["*.example.test"], by: authority)
    let (stream, _) = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: leaf)
    stream.close()
    await #expect(throws: TLSProblem.wrongName("a.proxy.example.test")) {
      _ = try await Self.connect(to: .name("a.proxy.example.test"), trusting: [authority.der], showing: leaf)
    }
  }

  @Test func checksAnAddressAgainstTheCertificatesAddresses() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: [], addresses: [[192, 0, 2, 7]], by: authority)
    let address = try #require(NumericAddress("192.0.2.7")), other = try #require(NumericAddress("192.0.2.8"))
    let (stream, _) = try await Self.connect(to: .address(address), trusting: [authority.der], showing: leaf)
    stream.close()
    await #expect(throws: TLSProblem.wrongName("192.0.2.8")) {
      _ = try await Self.connect(to: .address(other), trusting: [authority.der], showing: leaf)
    }
  }

  @Test func refusesAnExpiredCertificate() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: ["proxy.example.test"], by: authority, from: Date(timeIntervalSinceNow: -3 * 86_400), to: Date(timeIntervalSinceNow: -2 * 86_400))
    await #expect(throws: TLSProblem.expired("proxy.example.test")) {
      _ = try await Self.connect(to: Self.proxy, trusting: [authority.der], showing: leaf)
    }
  }

  @Test func withoutAuthoritiesNothingGoesOut() async throws {
    let authority = try Made.authority()
    let leaf = try Made.leaf(names: ["proxy.example.test"], by: authority)
    let server = try ServerSide(leaf)
    let none = try #require(TLSTrust([Data([0x30, 0x00])]))
    #expect(none.count == 0)
    await #expect(throws: TLSProblem.noAuthorities) { _ = try await TLSStream.client(over: server, host: Self.proxy, trust: none) }
    #expect(server.received == 0)
  }

  static func connect(to host: RouteHost, trusting anchors: [Data], showing leaf: Made) async throws -> (TLSStream, ServerSide) {
    let server = try ServerSide(leaf)
    let trust = try #require(TLSTrust(anchors))
    return (try await TLSStream.client(over: server, host: host, trust: trust), server)
  }
}

/// A key and its certificate, made with swift-crypto: ECDSA with P-256 and SHA-256, X.509 version 3.
struct Made {
  let der: Data
  let key: P256.Signing.PrivateKey
  /// Its subject's common name, which a certificate it signs names as its issuer.
  let name: String

  static func authority() throws -> Made {
    let key = P256.Signing.PrivateKey()
    let extensions = [
      DER.field([0x55, 0x1D, 0x13], critical: true, DER.sequence(Data([0x01, 0x01, 0xFF]))),
      // keyCertSign and cRLSign.
      DER.field([0x55, 0x1D, 0x0F], critical: true, Data([0x03, 0x02, 0x01, 0x06])),
    ]
    let name = "Swirl Test Authority \(UUID().uuidString.prefix(8))"
    return try make(subject: name, key: key, issuer: (name, key), from: Date(timeIntervalSinceNow: -86_400), to: Date(timeIntervalSinceNow: 86_400), extensions: extensions)
  }

  /// For these names and addresses, signed by `authority`, or by itself.
  static func leaf(
    names: [String], addresses: [[UInt8]] = [], commonName: String = "Swirl Test Proxy", by authority: Made?,
    from start: Date = Date(timeIntervalSinceNow: -86_400), to end: Date = Date(timeIntervalSinceNow: 86_400)
  ) throws -> Made {
    let key = P256.Signing.PrivateKey()
    var extensions = [
      DER.field([0x55, 0x1D, 0x13], critical: true, DER.sequence()),
      // digitalSignature.
      DER.field([0x55, 0x1D, 0x0F], critical: true, Data([0x03, 0x02, 0x07, 0x80])),
      // serverAuth.
      DER.field([0x55, 0x1D, 0x25], critical: false, DER.sequence(DER.tlv(0x06, Data([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01])))),
    ]
    let alternatives = names.map { DER.tlv(0x82, Data($0.utf8)) } + addresses.map { DER.tlv(0x87, Data($0)) }
    if !alternatives.isEmpty { extensions.append(DER.field([0x55, 0x1D, 0x11], critical: false, DER.tlv(0x30, alternatives.reduce(Data(), +)))) }
    let issuer = authority.map { ($0.name, $0.key) } ?? (commonName, key)
    return try make(subject: commonName, key: key, issuer: issuer, from: start, to: end, extensions: extensions)
  }

  private static func make(
    subject: String, key: P256.Signing.PrivateKey, issuer: (name: String, key: P256.Signing.PrivateKey), from start: Date, to end: Date,
    extensions: [Data]
  ) throws -> Made {
    // ecdsa-with-SHA256.
    let algorithm = DER.sequence(DER.tlv(0x06, Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])))
    let serial = DER.tlv(0x02, Data([0x01]) + Data((0..<8).map { _ in UInt8.random(in: 0...255) }))
    let tbs = DER.sequence(
      DER.tlv(0xA0, DER.tlv(0x02, Data([0x02]))), serial, algorithm, DER.name(issuer.name), DER.sequence(DER.time(start), DER.time(end)),
      DER.name(subject), key.publicKey.derRepresentation, DER.tlv(0xA3, DER.tlv(0x30, extensions.reduce(Data(), +))))
    let signature = try issuer.key.signature(for: tbs).derRepresentation
    return Made(der: DER.sequence(tbs, algorithm, DER.tlv(0x03, Data([0x00]) + signature)), key: key, name: subject)
  }
}

/// Just enough DER for the certificates above.
enum DER {
  struct Failure: Error {}

  static func tlv(_ tag: UInt8, _ content: Data) -> Data {
    let count = content.count
    let length = count < 0x80 ? Data([UInt8(count)]) : count < 0x100 ? Data([0x81, UInt8(count)]) : Data([0x82, UInt8(count >> 8), UInt8(count & 0xFF)])
    return Data([tag]) + length + content
  }

  static func sequence(_ parts: Data...) -> Data { tlv(0x30, parts.reduce(Data(), +)) }

  static func name(_ common: String) -> Data {
    sequence(tlv(0x31, sequence(tlv(0x06, Data([0x55, 0x04, 0x03])), tlv(0x0C, Data(common.utf8)))))
  }

  /// UTCTime, which covers the years until 2049.
  static func time(_ date: Date) -> Data {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyMMddHHmmss'Z'"
    return tlv(0x17, Data(formatter.string(from: date).utf8))
  }

  static func field(_ id: [UInt8], critical: Bool, _ value: Data) -> Data {
    tlv(0x30, tlv(0x06, Data(id)) + (critical ? Data([0x01, 0x01, 0xFF]) : Data()) + tlv(0x04, value))
  }
}

/// The other end of the connection: remote control's server side (TLS 1.3, no certificate asked of the client), in memory. It
/// answers at once and sends back what it reads, and when it has nothing to say, the connection has ended. Its OpenSSL state is
/// only touched under `state`'s lock.
final class ServerSide: ByteStream, @unchecked Sendable {
  private struct State: Sendable {
    var toClient = Data()
    var heard = Data()
    var received = 0
    var isOpen = false
    var isClosed = false
  }

  private let context: OpaquePointer
  private let tls: OpaquePointer
  private let state = Mutex(State())

  init(_ made: Made) throws {
    let key = made.key.derRepresentation, protocols = Data([8]) + Data("http/1.1".utf8), certificate = made.der
    var error = [CChar](repeating: 0, count: 256)
    let capacity = error.count
    let context = certificate.withUnsafeBytes { certificate in
      key.withUnsafeBytes { key in
        protocols.withUnsafeBytes { protocols in
          swirl_tls_context_new(
            1, certificate.baseAddress!.assumingMemoryBound(to: UInt8.self), certificate.count, key.baseAddress!.assumingMemoryBound(to: UInt8.self),
            key.count, protocols.baseAddress!.assumingMemoryBound(to: UInt8.self), protocols.count, 0, &error, capacity)
        }
      }
    }
    guard let context else { throw DER.Failure() }
    guard let tls = swirl_tls_new(context, nil, nil) else {
      swirl_tls_context_free(context)
      throw DER.Failure()
    }
    self.context = context
    self.tls = tls
  }

  deinit {
    swirl_tls_free(tls)
    swirl_tls_context_free(context)
  }

  var remoteAddress: NumericAddress? { nil }
  /// What the server read, decrypted, and how many bytes came to it at all.
  var heard: Data { state.withLock { $0.heard } }
  var received: Int { state.withLock { $0.received } }

  func receive(exactly count: Int) async throws -> Data {
    var collected = Data()
    while collected.count < count { collected += try await receive(upTo: count - collected.count) }
    return collected
  }

  func receive(upTo maximum: Int) async throws -> Data {
    try state.withLock { state in
      guard !state.isClosed, !state.toClient.isEmpty else { throw RouteError.closed }
      let part = Data(state.toClient.prefix(max(maximum, 1)))
      state.toClient.removeFirst(part.count)
      return part
    }
  }

  func enqueue(_ data: Data, completion: @escaping @Sendable ((any Error)?) -> Void) {
    state.withLock { state in
      guard !state.isClosed, !data.isEmpty else { return }
      state.received += data.count
      _ = data.withUnsafeBytes { swirl_tls_feed(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), $0.count) }
      if !state.isOpen { state.isOpen = swirl_tls_handshake(tls) == 1 }
      if state.isOpen {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
          let capacity = buffer.count
          let count = swirl_tls_read(tls, &buffer, capacity)
          guard count > 0 else { break }
          state.heard.append(contentsOf: buffer[..<count])
          _ = buffer.withUnsafeBytes { swirl_tls_write(tls, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), count) }
        }
      }
      while swirl_tls_output_pending(tls) > 0 {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let capacity = chunk.count
        let count = swirl_tls_take_output(tls, &chunk, capacity)
        guard count > 0 else { break }
        state.toClient.append(contentsOf: chunk[..<count])
      }
    }
    completion(nil)
  }

  func close() { state.withLock { $0.isClosed = true } }
}
#endif
