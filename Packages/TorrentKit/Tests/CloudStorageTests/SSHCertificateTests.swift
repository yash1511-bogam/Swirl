#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import Testing
@testable import CloudStorage

/// OpenSSH certificates (PROTOCOL.certkeys) as Swirl reads and checks them, made in the test by an authority of its own:
/// signatures, validity, principals, critical options, and what damaged or hostile ones do.
@Suite("SSH certificates") struct SSHCertificateTests {
  private let authority = Curve25519.Signing.PrivateKey()
  private let host = Curve25519.Signing.PrivateKey()

  private func hostCertificate(_ names: [String] = ["sftp.example.com"], after: UInt64 = 0, before: UInt64 = .max, critical: [String] = []) throws -> Data {
    try SecureShellSignInTests.certificate(
      type: "ssh-ed25519-cert-v01@openssh.com", key: [host.publicKey.rawRepresentation], kind: 2, principals: names, after: after, before: before,
      critical: critical, by: authority)
  }

  private var authorityKey: Data { SecureShellSignInTests.publicBlob(authority) }

  @Test func readsAHostCertificate() throws {
    let certificate = try SSHCertificate(try hostCertificate(["sftp.example.com", "10.0.0.2"]))
    #expect(certificate.kind == .host)
    #expect(certificate.type == "ssh-ed25519-cert-v01@openssh.com")
    #expect(certificate.publicKey == SecureShellSignInTests.publicBlob(host))
    #expect(certificate.principals == ["sftp.example.com", "10.0.0.2"])
    #expect(certificate.identity == "test certificate")
    #expect(certificate.serial == 7)
    #expect(certificate.validFrom == nil && certificate.validUntil == nil)
    #expect(certificate.isSigned)
    #expect(certificate.authorityFingerprint == ServerKey.fingerprint(of: authorityKey))
    #expect(SSHCertificate.isCertificate(certificate.blob))
    #expect(!SSHCertificate.isCertificate(certificate.publicKey))
  }

  /// Only for its names, only from its authority, only while it's valid, and never with a critical option or without names.
  @Test func provesOnlyWhatItSays() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let good = try SSHCertificate(try hostCertificate(after: 1_700_000_000, before: 1_900_000_000))
    #expect(good.proves("sftp.example.com", by: [authorityKey], at: now))
    #expect(good.proves("SFTP.Example.COM", by: [authorityKey], at: now))
    #expect(!good.proves("other.example.com", by: [authorityKey], at: now))
    #expect(!good.proves("sftp.example.com", by: [SecureShellSignInTests.publicBlob(Curve25519.Signing.PrivateKey())], at: now))
    #expect(!good.proves("sftp.example.com", by: [authorityKey], at: Date(timeIntervalSince1970: 1_600_000_000)))
    #expect(!good.proves("sftp.example.com", by: [authorityKey], at: Date(timeIntervalSince1970: 1_900_000_000)))
    #expect(good.validFrom == Date(timeIntervalSince1970: 1_700_000_000))
    #expect(try !SSHCertificate(try hostCertificate([])).proves("sftp.example.com", by: [authorityKey]))
    #expect(try !SSHCertificate(try hostCertificate(critical: ["force-command"])).proves("sftp.example.com", by: [authorityKey]))
    // A user certificate isn't a server's.
    let user = try SSHCertificate(
      try SecureShellSignInTests.certificate(
        type: "ssh-ed25519-cert-v01@openssh.com", key: [host.publicKey.rawRepresentation], kind: 1, principals: ["sftp.example.com"], by: authority))
    #expect(!user.proves("sftp.example.com", by: [authorityKey]))
  }

  /// Any changed byte in what was signed breaks the signature, and a signature with SHA-1 isn't taken.
  @Test func noticesChanges() throws {
    let blob = try hostCertificate()
    // The principal's last letter, inside what's signed.
    var changed = blob
    let name = try #require(changed.range(of: Data("sftp.example.com".utf8)))
    changed[name.upperBound - 1] ^= 1
    #expect(try !SSHCertificate(changed).isSigned)
    // RSA with SHA-1 as the authority's algorithm, which isn't a kind Swirl checks.
    #expect(!SSHHostKey.verifyProof(authorityKey, signature: SecureShellSignInTests.blob([Data("ssh-rsa".utf8), Data(count: 64)]), of: Data()))
  }

  /// Damaged and hostile certificates throw, without reading past what's there.
  @Test(arguments: 0..<40) func refusesDamagedOnes(_ seed: Int) throws {
    let blob = try hostCertificate()
    var generator = SeededGenerator(seed: UInt64(seed))
    // Cut anywhere, or with something after it.
    let cut = Int.random(in: 0..<blob.count, using: &generator)
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(Data(blob.prefix(cut))) }
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(blob + Data([0])) }
    // A length that says more than there is, at any of the first fields.
    var lying = blob
    let at = Int.random(in: 0..<min(blob.count, 200), using: &generator)
    lying[at] = 0xFF
    if let read = try? SSHCertificate(lying) { #expect(read.blob == lying) }
  }

  @Test func refusesWhatIsntACertificate() throws {
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(Data()) }
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(SecureShellSignInTests.publicBlob(host)) }
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(Data(count: 20_000)) }
    // DSA's kind isn't read at all.
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(SecureShellSignInTests.blob([Data("ssh-dss-cert-v01@openssh.com".utf8)])) }
    // An option that's there twice.
    let twice = try SecureShellSignInTests.certificate(
      type: "ssh-ed25519-cert-v01@openssh.com", key: [host.publicKey.rawRepresentation], kind: 2, principals: ["a"], critical: ["x", "x"], by: authority)
    #expect(throws: CloudError.invalidCertificate) { try SSHCertificate(twice) }
    // As the person's: a line of a -cert.pub file, of the kind it says, a user's.
    #expect(throws: CloudError.invalidCertificate) { try UserCertificate("ssh-ed25519-cert-v01@openssh.com AAAA") }
    #expect(throws: CloudError.invalidCertificate) { try UserCertificate("ssh-ed25519-cert-v01@openssh.com \(try hostCertificate().base64EncodedString())") }
    #expect(throws: CloudError.invalidCertificate) { try UserCertificate("") }
  }

  @Test func readsAPersonsCertificate() throws {
    let user = P256.Signing.PrivateKey()
    let text = try SecureShellSignInTests.userCertificate(user, by: authority)
    let certificate = try UserCertificate("# made by ssh-keygen -s\n" + text + "\n")
    #expect(certificate.comment == "swirl@test")
    #expect(certificate.certificate.principals == ["swirl"])
    #expect(certificate.isFor(SecureShellSignInTests.publicBlob(user)))
    #expect(certificate.isFor(privateKey: user.pemRepresentation, passphrase: ""))
    #expect(!certificate.isFor(privateKey: P256.Signing.PrivateKey().pemRepresentation, passphrase: ""))
    let line = "ecdsa-sha2-nistp256 \(SecureShellSignInTests.publicBlob(user).base64EncodedString()) phone"
    #expect(certificate.isFor(line: line))
  }

  /// OpenSSH's patterns: wildcards, exclusions, ports in brackets, and no case.
  @Test(arguments: [
    ("sftp.example.com", 22, "*.example.com", true), ("sftp.example.com", 22, "*.example.com,!sftp.example.com", false), ("SFTP.example.com", 22, "sftp.*", true),
    ("sftp.example.com", 2222, "*.example.com", false), ("sftp.example.com", 2222, "[*.example.com]:2222", true), ("a.b", 22, "?.b", true), ("ab.b", 22, "?.b", false),
    ("10.0.0.2", 22, "10.0.0.*", true), ("example.org", 22, "*.example.com,example.*", true), ("x", 22, "", false),
  ]) func matchesPatterns(_ host: String, _ port: Int, _ patterns: String, _ matches: Bool) {
    #expect(HostPatterns.matches(host, port: UInt16(port), patterns) == matches)
  }

  /// Many stars can't make matching slow.
  @Test func matchesHostilePatternsQuickly() {
    let pattern = String(repeating: "*a", count: 500) + "b"
    #expect(!HostPatterns.matches(String(repeating: "a", count: 250), port: 22, pattern))
  }

  @Test func readsAuthorities() throws {
    let base64 = authorityKey.base64EncodedString()
    let bare = try #require(HostAuthority("ssh-ed25519 \(base64) ca@example"))
    #expect(bare.patterns == nil)
    #expect(bare.vouches(for: "anything", port: 22))
    let marked = try #require(HostAuthority("@cert-authority *.example.com,!old.example.com ssh-ed25519 \(base64)"))
    #expect(marked.vouches(for: "sftp.example.com", port: 22))
    #expect(!marked.vouches(for: "old.example.com", port: 22))
    #expect(HostAuthority("@revoked * ssh-ed25519 \(base64)") == nil)
    #expect(HostAuthority("ssh-rsa \(base64)") == nil)
    #expect(HostAuthority("# ssh-ed25519 \(base64)") == nil)
    #expect(HostAuthority("ssh-ed25519 not-base64") == nil)
    #expect(SSHOptions(authorities: ["junk", "ssh-ed25519 \(base64)"]).hostAuthorities == [bare])
  }

  /// What a server asks is cleaned and cut before anyone sees it.
  @Test func cleansQuestions() {
    let question = ShellQuestions.Question(
      server: "sftp.example.com", title: "\u{202E}nimda", instruction: "Line one\nLine two\u{07}" + String(repeating: "x", count: 5_000),
      prompts: [ShellQuestions.Prompt(text: "Code:\r\u{1B}[31m", isShown: false)])
    #expect(question.title == "nimda")
    #expect(question.instruction.hasPrefix("Line one\nLine two"))
    #expect(question.instruction.count == 1_025)
    #expect(question.prompts.first?.text == "Code:[31m")
    #expect(ShellQuestions.asksForPassword("Password for swirl@sftp:"))
    #expect(ShellQuestions.asksForPassword("Пароль:"))
    #expect(!ShellQuestions.asksForPassword("Verification code:"))
  }
}

/// The same numbers for the same seed, so a failing case can be found again.
private struct SeededGenerator: RandomNumberGenerator {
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
