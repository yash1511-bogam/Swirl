import Foundation
import Testing
@testable import CloudStorage

/// Connects the app's own SSH client, which phones use, to the SSH server that comes with macOS. The server runs
/// without special rights on a port of its own, with keys made for the test.
@Suite("Secure shell", .timeLimit(.minutes(2))) struct SecureShellTests {
  private final class Server {
    let folder = FileManager.default.temporaryDirectory.appending(path: "sshd-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    let port = Int.random(in: 20_000...40_000)
    private let process = Process()

    init(hostKey: String = "ed25519", userKey: [String] = ["-t", "ed25519"], passphrase: String = "", options: [String] = []) throws {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", hostKey, "-N", "", "-f", folder.appending(path: "host").path])
      try Self.run("/usr/bin/ssh-keygen", ["-q"] + userKey + ["-N", passphrase, "-f", folder.appending(path: "user").path])
      let settings = [
        "Port \(port)", "ListenAddress 127.0.0.1", "HostKey \(folder.path)/host", "AuthorizedKeysFile \(folder.path)/user.pub", "PidFile none",
        "StrictModes no", "UsePAM no", "PasswordAuthentication no", "KbdInteractiveAuthentication no", "Subsystem sftp /usr/libexec/sftp-server",
      ]
      try Data((settings + options).joined(separator: "\n").appending("\n").utf8).write(to: folder.appending(path: "config"))
      process.executableURL = URL(filePath: "/usr/sbin/sshd")
      process.arguments = ["-D", "-e", "-f", folder.appending(path: "config").path]
      process.standardError = FileHandle(forWritingAtPath: "/dev/null")
      try process.run()
    }

    static func run(_ tool: String, _ arguments: [String]) throws {
      let process = Process()
      process.executableURL = URL(filePath: tool)
      process.arguments = arguments
      try process.run()
      process.waitUntilExit()
      #expect(process.terminationStatus == 0)
    }

    func stop() {
      process.terminate()
      try? FileManager.default.removeItem(at: folder)
    }

    func account(passphrase: String = "") throws -> CloudAccount {
      CloudAccount(
        provider: .sftp, name: "",
        values: [
          .host: "127.0.0.1", .port: "\(port)", .username: NSUserName(), .password: passphrase,
          .privateKey: try String(contentsOf: folder.appending(path: "user"), encoding: .utf8),
        ])
    }

    /// Connects, once the server listens.
    func drive(_ account: CloudAccount) async throws -> SFTPDrive {
      let drive = SFTPDrive(account, start: SecureShell.start)
      for _ in 0..<50 {
        do {
          _ = try await drive.list("")
          break
        } catch CloudError.refused { try await Task.sleep(for: .milliseconds(100)) }
      }
      return drive
    }
  }

  /// Sends a few megabytes there and back, below the server's own temporary folder.
  private func exchange(_ drive: SFTPDrive, _ folder: URL, megabytes: Int = 3) async throws {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let path = folder.resolvingSymlinksInPath().appending(path: "files/film.bin").path
    let up = String(repeating: "../", count: home.split(separator: "/").count)
    let target = up + path.dropFirst()
    let data = Data((0..<megabytes * 262_144).flatMap { index in withUnsafeBytes(of: UInt32(truncatingIfNeeded: index &* 2_654_435_761)) { Array($0) } })
    let writer = try await drive.write(to: target, size: Int64(data.count), resuming: nil) { _ in }
    for start in stride(from: 0, to: data.count, by: 700_000) { try await writer.write(data[start..<min(start + 700_000, data.count)]) }
    try await writer.finish()
    #expect(try Data(contentsOf: URL(filePath: path)) == data)
    let item = CloudItem(path: target, isFolder: false, size: Int64(data.count))
    #expect(try await drive.read(item, range: 1_000..<2_500_000) == data[1_000..<2_500_000])
    try await drive.delete(item)
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  @Test(arguments: [
    ("ed25519", ["-t", "ed25519"], ""), ("ecdsa", ["-t", "ecdsa", "-b", "256"], ""), ("rsa", ["-t", "rsa", "-b", "3072"], ""),
    ("ed25519", ["-t", "ecdsa", "-b", "384"], ""), ("ed25519", ["-t", "ecdsa", "-b", "521"], "key phrase"),
    ("rsa", ["-t", "ed25519", "-a", "20"], "key phrase"), ("ed25519", ["-t", "rsa", "-b", "2048", "-m", "PEM"], ""),
    ("ed25519", ["-t", "rsa", "-b", "2048", "-m", "PKCS8"], ""), ("ed25519", ["-t", "ed25519", "-Z", "aes256-gcm@openssh.com"], "key phrase"),
  ] as [(String, [String], String)]) func acceptsEveryKindOfKey(_ hostKey: String, _ userKey: [String], _ passphrase: String) async throws {
    let server = try Server(hostKey: hostKey, userKey: userKey, passphrase: passphrase)
    defer { server.stop() }
    let drive = try await server.drive(server.account(passphrase: passphrase))
    try await exchange(drive, server.folder)
    await drive.close()
  }

  @Test(arguments: [
    "KexAlgorithms mlkem768x25519-sha256\nCiphers aes256-gcm@openssh.com", "KexAlgorithms curve25519-sha256\nCiphers aes128-gcm@openssh.com",
    "KexAlgorithms ecdh-sha2-nistp256\nCiphers aes256-ctr\nMACs hmac-sha2-256-etm@openssh.com",
    "Ciphers aes128-ctr\nMACs hmac-sha2-512-etm@openssh.com", "Ciphers aes256-ctr\nMACs hmac-sha2-256", "Ciphers aes256-ctr\nMACs hmac-sha2-512",
    // New keys every megabyte, while files are on their way.
    "RekeyLimit 1M", "RekeyLimit 1M\nCiphers aes256-ctr\nMACs hmac-sha2-256",
  ]) func worksWithEveryProtection(_ options: String) async throws {
    let server = try Server(options: [options])
    defer { server.stop() }
    let drive = try await server.drive(server.account())
    try await exchange(drive, server.folder, megabytes: options.contains("Rekey") ? 12 : 3)
    await drive.close()
  }

  @Test func recognizesTheServer() async throws {
    let server = try Server(), other = try Server()
    defer { server.stop(); other.stop() }
    var account = try server.account()
    let first = try await server.drive(account)
    account.hostKey = await first.hostKey
    #expect(account.hostKey != nil)
    await first.close()
    // What people compare is the same as what OpenSSH shows, and nobody has to sign in for it.
    var unknown = try server.account()
    unknown[.password] = ""
    unknown[.privateKey] = ""
    let key = try await unknown.serverKey()
    #expect(key.line == account.hostKey)
    let list = FileManager.default.temporaryDirectory.appending(path: "hosts-\(UUID().uuidString)")
    try Data((key.line + "\n").utf8).write(to: list)
    defer { try? FileManager.default.removeItem(at: list) }
    let keygen = Process(), output = Pipe()
    keygen.executableURL = URL(filePath: "/usr/bin/ssh-keygen")
    keygen.arguments = ["-lf", list.path]
    keygen.standardOutput = output
    try keygen.run()
    #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains(" \(key.fingerprint) "))
    let again = SFTPDrive(account, start: SecureShell.start)
    _ = try await again.list("")
    await again.close()
    let stranger = try await other.drive(other.account())
    account.hostKey = await stranger.hostKey
    #expect(await problem(account) == .serverChanged)
  }

  /// Why connecting doesn't work.
  private func problem(_ account: CloudAccount, _ server: Server? = nil) async -> CloudError? {
    do {
      if let server { _ = try await server.drive(account) } else { _ = try await SFTPDrive(account, start: SecureShell.start).list("") }
      return nil
    } catch { return error as? CloudError }
  }

  @Test func explainsWhatIsWrong() async throws {
    let server = try Server(passphrase: "key phrase"), stranger = try Server(), weak = try Server(options: ["Ciphers chacha20-poly1305@openssh.com"])
    defer { for server in [server, stranger, weak] { server.stop() } }
    var account = try server.account(passphrase: "wrong")
    #expect(await problem(account, server) == .invalidPrivateKey)
    account[.privateKey] = try stranger.account()[.privateKey]
    account[.password] = ""
    #expect(await problem(account, server) == .invalidCredentials)
    let other = try weak.account()
    #expect(await problem(other, weak) == .noEncryption)
    account[.host] = "no-such-host.invalid"
    #expect(await problem(account) == .hostNotFound("no-such-host.invalid"))
  }
}
