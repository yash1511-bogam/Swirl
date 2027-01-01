import Foundation
import Network
import Synchronization
import Testing
@testable import CloudStorage

/// Swirl's own SSH client against real servers of several kinds and ages: OpenSSH 9.2, 8.4 and 7.9, Dropbear, and
/// ProFTPD's mod_sftp, from Packages/TorrentKit/Interop/SSH. With new keys every few megabytes during long transfers, writes of
/// one byte and of 256 KB, connections cut at every step, user and host certificates, and a key and then a code. They need the
/// servers, so they only run when asked:
///
///     docker compose -f Packages/TorrentKit/Interop/SSH/compose.yaml up -d --build
///     SWIRL_SSH_SERVERS=1 swift test --filter SSHServersTests
@Suite("SSH servers", .enabled(if: ProcessInfo.processInfo.environment["SWIRL_SSH_SERVERS"] != nil), .timeLimit(.minutes(10)), .serialized)
struct SSHServersTests {
  struct Server: Sendable, CustomTestStringConvertible {
    let name: String
    let port: UInt16
    let hasCertificates: Bool
    let hasQuestions: Bool
    var testDescription: String { name }
  }

  static let servers = [
    Server(name: "openssh-9", port: 2221, hasCertificates: true, hasQuestions: true), Server(name: "openssh-8", port: 2222, hasCertificates: true, hasQuestions: true),
    Server(name: "openssh-7", port: 2223, hasCertificates: true, hasQuestions: true), Server(name: "dropbear", port: 2224, hasCertificates: false, hasQuestions: false),
    Server(name: "proftpd", port: 2225, hasCertificates: false, hasQuestions: true),
  ]

  private static let keys = URL(filePath: #filePath).appending(path: "../../../Interop/SSH/build/keys").standardizedFileURL

  private static func text(_ name: String) throws -> String { try String(contentsOf: keys.appending(path: name), encoding: .utf8) }

  /// The account as a person would have it once they said yes to the server's key, which the server wrote down.
  private static func account(_ server: Server, port: UInt16? = nil, _ values: [CloudField: String] = [:]) throws -> CloudAccount {
    let key = try text("\(server.name).pub").split(separator: " ")
    let line = KnownKeys.line(try #require(Data(base64Encoded: String(key[1]))), host: "127.0.0.1", port: port ?? server.port)
    let base: [CloudField: String] = [.host: "127.0.0.1", .port: "\(port ?? server.port)", .username: "swirl", .password: "swirl-test"]
    return CloudAccount(provider: .sftp, name: server.name, values: base.merging(values) { $1 }, hostKey: line)
  }

  /// Sends a file there and reads it back.
  private func roundTrip(_ account: CloudAccount, size: Int) async throws {
    let drive = SFTPDrive(account, start: SecureShell.start)
    defer { Task { await drive.close() } }
    let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 7) })
    let path = "swirl-\(UUID().uuidString.prefix(8)).bin"
    let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
    try await writer.write(data)
    _ = try await writer.finish()
    let item = CloudItem(path: path, isFolder: false, size: Int64(size))
    #expect(try await drive.read(item, range: 0..<Int64(size)) == data)
    try await drive.delete(item)
  }

  @Test(arguments: servers) func sendsAndReadsWithNewKeysOnTheWay(_ server: Server) async throws {
    var limits = SecureShell.Limits()
    limits.rekeyBytes = 1 << 20
    try await SecureShell.$limits.withValue(limits) { try await roundTrip(try Self.account(server), size: 24 << 20) }
  }

  /// Writes of one byte and of 256 KB and a little more, which the client cuts into pieces of the server's size.
  @Test(arguments: servers) func takesSmallAndHugeWrites(_ server: Server) async throws {
    for size in [1, 262_144, 262_145] { try await roundTrip(try Self.account(server), size: size) }
  }

  /// A connection that's cut after so many bytes, at every step of the way in, ends with an error, never by hanging.
  @Test(arguments: servers) func endsWhenCutAtAnyStep(_ server: Server) async throws {
    for limit in [1, 20, 300, 1_200, 2_500, 4_000, 8_000] {
      let cut = try #require(await Cutter(to: server.port, after: limit))
      defer { cut.stop() }
      let started = ContinuousClock.now
      await #expect(throws: (any Error).self) { try await SecureShell.start(try Self.account(server, port: cut.port)).stop() }
      #expect(ContinuousClock.now - started < .seconds(30))
    }
  }

  @Test(arguments: servers.filter(\.hasCertificates)) func signsInWithACertificateAndTrustsTheHostsAuthority(_ server: Server) async throws {
    var account = try Self.account(server, [.password: "", .privateKey: try Self.text("user")])
    // The server's own key isn't saved: its authority vouches for it.
    account.hostKey = nil
    account.ssh = SSHOptions(certificate: try Self.text("user-cert.pub"), authorities: [try Self.text("ca.pub")])
    // Its key alone isn't in authorized_keys of this user, only the certificate is taken.
    try await roundTrip(account, size: 100_000)
  }

  @Test(arguments: servers.filter(\.hasQuestions)) func signsInWithAKeyAndThenACode(_ server: Server) async throws {
    let account = try Self.account(server, [.username: "twofactor", .password: "", .privateKey: try Self.text("user")])
    // A class holds it: a Mutex can't be captured by a closure that outlives the call.
    let asked = Flag()
    let questions = ShellQuestions { question in
      asked.set()
      return question.prompts.map { _ in "424242" }
    }
    try await SecureShell.$questions.withValue(questions) { try await roundTrip(account, size: 10_000) }
    #expect(asked.isSet)
  }
}

/// A connection on the way to a server that's cut after so many bytes from the client, to see what each step does then.
private final class Cutter: Sendable {
  let port: UInt16
  private let loopback: CloudFuzz.Loopback
  private let task: Task<Void, Never>

  init?(to target: UInt16, after limit: Int) async {
    guard let loopback = await CloudFuzz.Loopback.open(), let targetPort = NWEndpoint.Port(rawValue: target) else { return nil }
    self.loopback = loopback
    port = loopback.port
    task = Task {
      guard let client = await loopback.accept(within: .seconds(20)) else { return }
      defer { client.close() }
      guard let server = await CloudFuzz.Link.start(NWConnection(host: .ipv4(.loopback), port: targetPort, using: .tcp)) else { return }
      defer { server.close() }
      let back = Task {
        while let data = await server.receive() { await client.send(data) }
      }
      defer { back.cancel() }
      var sent = 0
      while sent < limit, let data = await client.receive() {
        let part = data.prefix(limit - sent)
        await server.send(Data(part))
        sent += part.count
      }
    }
  }

  func stop() {
    task.cancel()
    loopback.close()
  }
}
