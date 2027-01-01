import Foundation
import Testing
@testable import NetworkRoute

/// Swirl's own TLS, which Android and Linux use for HTTPS proxies (`TLSStream`): what it reads of a server before the library
/// does, how a failed handshake is put in words, and which certificate authorities it trusts. None of it needs a network.
/// TLSHandshakeTests has real handshakes, on Linux.
@Suite("TLS", .timeLimit(.minutes(1)))
struct TLSTests {
  /// A server's ServerHello (TLS 1.2) in one record, and change_cipher_spec after it.
  static let serverHello = Data([22, 3, 3, 0, 6, 2, 0, 0, 70, 3, 3, 20, 3, 3, 0, 1, 1])

  // MARK: Records

  @Test func takesWhatAServerSends() throws {
    var records = TLSRecords()
    try records.check(Self.serverHello)
    #expect(records.serverVersion == 0x0303)
    #expect(records.alert == nil)
    #expect(records.handshakeBytes == Self.serverHello.count)
  }

  @Test func readsTheSameByteByByte() throws {
    var records = TLSRecords()
    for byte in Self.serverHello { try records.check(Data([byte])) }
    #expect(records.serverVersion == 0x0303)
  }

  @Test func anOldVersionOrItsAlertSaysSo() throws {
    var old = TLSRecords()
    try old.check(Data([22, 3, 1, 0, 6, 2, 0, 0, 70, 3, 1]))
    #expect(old.serverVersion == 0x0301)
    #expect(TLSProblem.handshake(host: "proxy.example", records: old, refusal: 0, refusalText: "", words: "") == .oldVersion("proxy.example"))
    var refused = TLSRecords()
    try refused.check(Data([21, 3, 3, 0, 2, 2, 70]))
    #expect(refused.alert == 70)
    #expect(TLSProblem.handshake(host: "proxy.example", records: refused, refusal: 0, refusalText: "", words: "") == .oldVersion("proxy.example"))
  }

  @Test func anHTTPProxysAnswerIsNoTLS() {
    var records = TLSRecords()
    #expect(throws: TLSRecords.Problem.notTLS) { try records.check(Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8)) }
  }

  @Test(arguments: [
    // A heartbeat, SSL 2's major version, a minor version beyond TLS 1.3, and a SOCKS5 proxy's refusal.
    Data([24, 3, 3, 0, 1, 1]), Data([22, 2, 0, 0, 1]), Data([22, 3, 5, 0, 1]), Data([5, 0xFF]),
  ])
  func refusesWhatIsntARecord(_ bytes: Data) {
    var records = TLSRecords()
    #expect(throws: TLSRecords.Problem.notTLS) { try records.check(bytes) }
  }

  @Test func refusesARecordLongerThanTLSAllows() throws {
    var records = TLSRecords()
    // 2^14 + 2049 bytes.
    #expect(throws: TLSRecords.Problem.tooLong) { try records.check(Data([23, 3, 3, 0x48, 0x01])) }
    var largest = TLSRecords()
    try largest.check(Data([23, 3, 3, 0x48, 0x00]))
  }

  @Test func aHandshakeHasItsLimit() throws {
    var records = TLSRecords()
    let record = Data([22, 3, 3, 0x40, 0x00]) + Data(repeating: 0, count: 0x4000)
    var sent = 0
    var thrown: (any Error)?
    while thrown == nil, sent <= 2 * TLSRecords.handshakeLimit {
      do {
        try records.check(record)
        sent += record.count
      } catch {
        thrown = error
      }
    }
    #expect(thrown as? TLSRecords.Problem == .tooMuch)
    #expect(sent <= TLSRecords.handshakeLimit)
    // Once it's done, data goes on for as long as the connection does.
    var open = TLSRecords()
    open.handshakeEnded()
    let data = Data([23, 3, 3, 0x40, 0x00]) + Data(repeating: 7, count: 0x4000)
    for _ in 0..<32 { try open.check(data) }
  }

  /// Every byte of a good answer changed in turn, and the answer cut anywhere: what's read is the same however it comes.
  @Test func damagedRecordsReadTheSameInPieces() throws {
    let answer = Self.serverHello + Data([21, 3, 3, 0, 2, 2, 40, 23, 3, 3, 0, 2, 9, 9])
    for index in answer.indices {
      for value: UInt8 in [0, 2, 3, 4, 20, 21, 22, 23, 0x48, 0x7F, 0x80, 0xFF] {
        var damaged = answer
        damaged[index] = value
        try RouteFuzz.tlsRecords(damaged)
        let whole = Self.outcome(damaged, cut: 0)
        for cut in 1...damaged.count { #expect(Self.outcome(damaged, cut: cut) == whole) }
      }
    }
  }

  /// Whether the bytes were taken and what was noted of them, or why not, when they come in two pieces.
  static func outcome(_ bytes: Data, cut: Int) -> String {
    var records = TLSRecords()
    do {
      try records.check(bytes.prefix(cut))
      try records.check(bytes.dropFirst(cut))
      return "taken \(String(describing: records.serverVersion)) \(String(describing: records.alert))"
    } catch {
      return "refused \(error)"
    }
  }

  // MARK: Words

  static let refusals: [(Int, TLSProblem)] = [
    (9, .expired("p.example")), (10, .expired("p.example")), (62, .wrongName("p.example")), (64, .wrongName("p.example")),
    (2, .untrusted("p.example")), (18, .untrusted("p.example")), (19, .untrusted("p.example")), (20, .untrusted("p.example")),
    (21, .untrusted("p.example")), (27, .untrusted("p.example")), (23, .badCertificate("p.example", "certificate revoked")),
    (0, .failed("p.example", "handshake failure")),
  ]

  @Test(arguments: TLSTests.refusals)
  func saysWhyACertificateWasRefused(_ refusal: Int, _ expected: TLSProblem) {
    let problem = TLSProblem.handshake(host: "p.example", records: TLSRecords(), refusal: refusal, refusalText: "certificate revoked", words: "handshake failure")
    #expect(problem == expected)
  }

  @Test func everyProblemNamesTheServer() {
    let problems: [TLSProblem] = [
      .notTLS("h.example"), .oldVersion("h.example"), .untrusted("h.example"), .wrongName("h.example"), .expired("h.example"),
      .badCertificate("h.example", "x"), .failed("h.example", "x"),
    ]
    for problem in problems { #expect(problem.errorDescription?.contains("h.example") == true) }
    #expect(TLSProblem.noAuthorities.errorDescription?.isEmpty == false)
  }

  @Test func aProxyWithoutTLSIsTheWrongKind() {
    #expect(NetworkRouter.handshakeFailure(TLSProblem.notTLS("proxy.example")) as? RouteError == .proxy(.notAProxy))
    let untrusted = NetworkRouter.handshakeFailure(TLSProblem.untrusted("proxy.example")) as? RouteError
    #expect(untrusted == .proxy(.tls(.untrusted("proxy.example"))))
    #expect(untrusted?.errorDescription == TLSProblem.untrusted("proxy.example").errorDescription)
  }

  // MARK: Authorities

  /// A certificate as far as these rules look: DER's SEQUENCE.
  static func certificate(_ number: UInt8) -> Data { Data([0x30, 0x03, 0x02, 0x01, number]) }

  static func pem(_ der: Data, after text: String = "") -> Data {
    let encoded = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return Data((text + "-----BEGIN CERTIFICATE-----\n" + encoded + "\n-----END CERTIFICATE-----\n").utf8)
  }

  @Test func readsCertificatesInPEM() {
    // As Android's files have them, with a description first.
    let text = Self.pem(Self.certificate(1), after: "Certificate:\n    Data:\n        Version: 3 (0x2)\n") + Self.pem(Self.certificate(2))
    #expect(TLSAuthorities.certificates(inPEM: text) == [Self.certificate(1), Self.certificate(2)])
  }

  @Test(arguments: [
    // Without its end, not base64, not a SEQUENCE, OpenSSL's kind with trust settings, and nothing.
    "-----BEGIN CERTIFICATE-----\nMAMCAQE=\n", "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n",
    "-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----\n", "-----BEGIN TRUSTED CERTIFICATE-----\nMAMCAQE=\n-----END TRUSTED CERTIFICATE-----\n", "",
  ])
  func leavesOutWhatIsntACertificate(_ text: String) {
    #expect(TLSAuthorities.certificates(inPEM: Data(text.utf8)).isEmpty)
  }

  @Test func leavesOutACertificateThatsTooLarge() {
    let large = Data([0x30]) + Data(repeating: 0, count: TLSAuthorities.certificateSize)
    #expect(TLSAuthorities.certificates(inPEM: Self.pem(large)).isEmpty)
    #expect(TLSAuthorities.certificates(inPEM: Self.pem(Self.certificate(1)) + Self.pem(large)) == [Self.certificate(1)])
  }

  @Test func androidTakesTheAppsFileThenTheSystemsFolders() {
    let file = "/data/user/0/app.bitrig.swirl/files/certificates.pem"
    let sources = TLSAuthorities.sources(environment: ["URLSessionCertificateAuthorityInfoFile": file, "SSL_CERT_FILE": "/sdcard/ca.pem"], android: true, user: 10)
    #expect(sources.map(\.files) == [[file], [], []])
    #expect(sources.map(\.folders) == [[], ["/apex/com.android.conscrypt/cacerts"], ["/system/etc/security/cacerts"]])
    #expect(sources.dropFirst().allSatisfy { $0.removed == "/data/misc/user/10/cacerts-removed" })
    // Never the ones the person added, and nothing that a stranger's file could set.
    #expect(!sources.contains { ($0.files + $0.folders).contains { $0.contains("cacerts-added") || $0.contains("sdcard") } })
    #expect(!sources.contains { $0.isFinal })
  }

  @Test func linuxTakesWhatItsOwnerSetAndOtherwiseTheUsualBundle() {
    let set = TLSAuthorities.sources(environment: ["SSL_CERT_FILE": "/opt/ca.pem", "SSL_CERT_DIR": "/opt/a:/opt/b"], android: false)
    #expect(set.first == TLSAuthorities.Source(files: ["/opt/ca.pem"], folders: ["/opt/a", "/opt/b"], isFinal: true))
    let usual = TLSAuthorities.sources(environment: [:], android: false)
    #expect(usual.flatMap(\.files) == TLSAuthorities.linuxBundles)
    #expect(usual.last?.folders == ["/etc/ssl/certs"])
    #expect(!usual.contains { $0.isFinal })
  }

  @Test func takesTheFirstSourceWithCertificatesWithoutTheOnesTurnedOff() {
    let one = Self.certificate(1), two = Self.certificate(2), three = Self.certificate(3)
    let files = ["/apex/a.0": Self.pem(one), "/apex/b.0": Self.pem(two) + Self.pem(one), "/removed/b.0": Self.pem(two), "/system/c.0": Self.pem(three)]
    let folders = ["/apex": ["b.0", "a.0"], "/removed": ["b.0"], "/system": ["c.0"]]
    let sources = [
      TLSAuthorities.Source(files: ["/missing.pem"]), TLSAuthorities.Source(folders: ["/apex"], removed: "/removed"), TLSAuthorities.Source(folders: ["/system"]),
    ]
    #expect(TLSAuthorities.load(sources, read: { files[$0] }, list: { folders[$0] }) == [one])
  }

  @Test func whatTheOwnerSetIsTheLastWord() {
    let sources = [TLSAuthorities.Source(files: ["/opt/empty.pem"], isFinal: true), TLSAuthorities.Source(files: ["/etc/ssl/cert.pem"])]
    let found = TLSAuthorities.load(sources, read: { $0 == "/etc/ssl/cert.pem" ? Self.pem(Self.certificate(1)) : Data() }, list: { _ in nil })
    #expect(found.isEmpty)
  }

  @Test func readsOnlyFilesWithinTheLimit() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tls-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let small = folder.appendingPathComponent("small.pem"), large = folder.appendingPathComponent("large.pem")
    try Self.pem(Self.certificate(1)).write(to: small)
    try Data(count: TLSAuthorities.fileLimit + 1).write(to: large)
    #expect(TLSAuthorities.read(small.path) == Self.pem(Self.certificate(1)))
    #expect(TLSAuthorities.read(large.path) == nil)
    #expect(TLSAuthorities.read(folder.path) == nil)
    #expect(TLSAuthorities.list(folder.path)?.sorted() == ["large.pem", "small.pem"])
  }
}
