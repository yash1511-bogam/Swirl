import Foundation
import Testing
@testable import CloudStorage

/// Connects the app's own SSH client, which phones use, to the SSH server that comes with macOS. The server runs
/// without special rights on a port of its own, with keys made for the test.
@Suite("Secure shell", .timeLimit(.minutes(3))) struct SecureShellTests {
  private final class Server {
    let folder = FileManager.default.temporaryDirectory.appending(path: "sshd-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    let port = Int.random(in: 20_000...40_000)
    private let process = Process()

    /// - Parameter otherHostKey: A second key of the server's, of this kind, which it announces after signing in.
    init(hostKey: String = "ed25519", otherHostKey: String? = nil, userKey: [String] = ["-t", "ed25519"], passphrase: String = "", options: [String] = []) throws {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", hostKey, "-N", "", "-f", folder.appending(path: "host").path])
      if let otherHostKey { try Self.run("/usr/bin/ssh-keygen", ["-q", "-t", otherHostKey, "-N", "", "-f", folder.appending(path: "other").path]) }
      try Self.run("/usr/bin/ssh-keygen", ["-q"] + userKey + ["-N", passphrase, "-f", folder.appending(path: "user").path])
      let settings = [
        "Port \(port)", "ListenAddress 127.0.0.1", "HostKey \(folder.path)/host", "AuthorizedKeysFile \(folder.path)/user.pub", "PidFile none",
        "StrictModes no", "UsePAM no", "PasswordAuthentication no", "KbdInteractiveAuthentication no", "Subsystem sftp /usr/libexec/sftp-server",
      ] + (otherHostKey == nil ? [] : ["HostKey \(folder.path)/other"])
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

    /// The account with the server's key, as when the person said yes to its fingerprint, once the server listens.
    func trusted(_ account: CloudAccount) async throws -> CloudAccount {
      var account = account
      for attempt in 0..<50 {
        do {
          account.hostKey = try await account.serverKey().line
          return account
        } catch CloudError.refused where attempt < 49 { try await Task.sleep(for: .milliseconds(100)) }
      }
      return account
    }

    /// Connects, once the server listens. Its key is taken as the person would after comparing it.
    func drive(_ account: CloudAccount) async throws -> SFTPDrive {
      let account = account.hostKey == nil ? try await trusted(account) : account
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
    let end = min(2_500_000, data.count)
    #expect(try await drive.read(item, range: 1_000..<Int64(end)) == data[1_000..<end])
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
    "KexAlgorithms curve25519-sha256@libssh.org\nCiphers chacha20-poly1305@openssh.com", "KexAlgorithms ecdh-sha2-nistp256\nCiphers aes256-ctr\nMACs hmac-sha2-256-etm@openssh.com",
    "KexAlgorithms ecdh-sha2-nistp384\nCiphers aes128-ctr\nMACs hmac-sha2-512-etm@openssh.com", "KexAlgorithms ecdh-sha2-nistp521\nCiphers aes256-ctr\nMACs hmac-sha2-256",
    "Ciphers aes256-ctr\nMACs hmac-sha2-512", "HostKeyAlgorithms rsa-sha2-256",
    // New keys every megabyte, while files are on their way.
    "RekeyLimit 1M", "RekeyLimit 1M\nCiphers aes256-ctr\nMACs hmac-sha2-256", "RekeyLimit 1M\nCiphers chacha20-poly1305@openssh.com",
  ]) func worksWithEveryProtection(_ options: String) async throws {
    let server = try Server(hostKey: options.contains("rsa-sha2") ? "rsa" : "ed25519", options: [options])
    defer { server.stop() }
    let drive = try await server.drive(server.account())
    try await exchange(drive, server.folder, megabytes: options.contains("Rekey") ? 12 : 3)
    await drive.close()
  }

  /// Swirl asks for new keys itself, after so many bytes or so much time, while files are on their way both ways.
  @Test(arguments: ["Ciphers aes256-gcm@openssh.com", "Ciphers chacha20-poly1305@openssh.com", "Ciphers aes128-ctr\nMACs hmac-sha2-256-etm@openssh.com"])
  func asksForNewKeys(_ options: String) async throws {
    let server = try Server(options: [options])
    defer { server.stop() }
    let account = try await server.trusted(try server.account())
    var limits = SecureShell.Limits()
    limits.rekeyBytes = 1 << 19
    try await SecureShell.$limits.withValue(limits) {
      let drive = try await server.drive(account)
      try await exchange(drive, server.folder, megabytes: 6)
      await drive.close()
    }
    limits = SecureShell.Limits()
    limits.rekeyTime = .milliseconds(300)
    limits.keepAliveInterval = .milliseconds(100)
    try await SecureShell.$limits.withValue(limits) {
      let drive = try await server.drive(account)
      try await exchange(drive, server.folder, megabytes: 2)
      try await Task.sleep(for: .seconds(1))
      _ = try await drive.list("")
      await drive.close()
    }
  }

  @Test func recognizesTheServer() async throws {
    let server = try Server(), other = try Server()
    defer {
      server.stop()
      other.stop()
    }
    var account = try await server.trusted(try server.account())
    let first = try await server.drive(account)
    #expect(await first.hostKey == account.hostKey)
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
    let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(printed.contains(" \(key.fingerprint) "))
    // What ssh-keygen printed, pasted as it is, is the same fingerprint.
    #expect(key.matches(printed))
    let again = SFTPDrive(account, start: SecureShell.start)
    _ = try await again.list("")
    await again.close()
    // A server nobody said yes to isn't used, and neither is one with another key.
    let stranger = try other.account(), known = try await other.trusted(stranger)
    #expect(await problem(stranger) == .unknownServer(host: "127.0.0.1", fingerprint: known.serverFingerprint))
    account.hostKey = known.hostKey
    #expect(await problem(account) == .serverKeyChanged(host: "127.0.0.1", fingerprint: key.fingerprint))
  }

  /// The trust step: the fingerprint shown, one typed in its other forms, or one of another of the server's keys is taken,
  /// and a fingerprint that's none of these isn't.
  @Test func comparesTypedFingerprints() async throws {
    let server = try Server(otherHostKey: "ecdsa")
    defer { server.stop() }
    let shown = try await server.trusted(try server.account())
    let key = ServerKey(host: "127.0.0.1", line: try #require(shown.hostKey))
    var account = try server.account()
    // A yes is remembered for a while, for a server that waits for another one's. Here, each answer is given anew.
    func forget() { ServerKeyConsent.shared.forget(host: "127.0.0.1", port: UInt16(server.port)) }
    forget()
    #expect(try await account.confirmedServerKey(key.fingerprint, saved: nil) == key.line)
    // With nothing typed, and for this very key only.
    #expect(try await account.confirmedServerKey(nil, saved: nil) == key.line)
    forget()
    #expect(try await account.confirmedServerKey(String(key.fingerprint.dropFirst(7)) + "=", saved: nil) == key.line)
    forget()
    await #expect(throws: CloudError.unknownServer(host: "127.0.0.1", fingerprint: key.fingerprint)) { try await account.confirmedServerKey(nil, saved: nil) }
    // The server's ECDSA key, as its owner may have looked it up.
    let other = try String(contentsOf: server.folder.appending(path: "other.pub"), encoding: .utf8).split(separator: " ")
    let otherKey = ServerKey(host: "127.0.0.1", line: "[127.0.0.1]:\(server.port) \(other[0]) \(other[1])")
    let line = try await account.confirmedServerKey(otherKey.fingerprint, saved: nil)
    #expect(KnownKeys(line).keys == KnownKeys(otherKey.line).keys)
    forget()
    let wrong = "SHA256:" + String(repeating: "A", count: 43)
    await #expect(throws: CloudError.wrongFingerprint(host: "127.0.0.1", fingerprint: key.fingerprint)) { try await account.confirmedServerKey(wrong, saved: nil) }
    // A key that's still the server's needs nothing more.
    #expect(try await account.confirmedServerKey(nil, saved: key.line) == key.line)
    account.hostKey = line
    let drive = SFTPDrive(account, start: SecureShell.start)
    _ = try await drive.list("")
    await drive.close()
  }

  /// OpenSSH announces all of its keys after signing in. Swirl asks it to prove those it doesn't know and keeps them, so the
  /// ECDSA key is known if the server later drops the first one.
  @Test func learnsKeysTheServerProves() async throws {
    let server = try Server(otherHostKey: "ecdsa")
    defer { server.stop() }
    let account = try await server.trusted(try server.account())
    let drive = try await server.drive(account)
    var learned: String?
    for _ in 0..<50 {
      learned = await drive.hostKey
      if KnownKeys(learned).keys.count == 2 { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    await drive.close()
    let keys = KnownKeys(learned)
    let first = try #require(KnownKeys(account.hostKey).keys.first)
    #expect(keys.keys.count == 2 && keys.contains(first) && keys.types == ["ssh-ed25519", "ecdsa-sha2-nistp256"])
    #expect(LearnedServerKeys.shared.take().contains { $0.account == account.id && $0.basis == account.hostKey && $0.lines == learned })
  }

  /// Why connecting doesn't work.
  private func problem(_ account: CloudAccount, _ server: Server? = nil) async -> CloudError? {
    do {
      if let server { _ = try await server.drive(account) } else { _ = try await SFTPDrive(account, start: SecureShell.start).list("") }
      return nil
    } catch { return error as? CloudError }
  }

  @Test func explainsWhatIsWrong() async throws {
    let server = try Server(passphrase: "key phrase"), stranger = try Server()
    let outdated = try [
      "Ciphers aes256-cbc", "KexAlgorithms diffie-hellman-group14-sha256", "Ciphers aes256-ctr\nMACs hmac-sha1", "HostKeyAlgorithms ssh-rsa",
    ].map { try Server(hostKey: $0.contains("ssh-rsa") ? "rsa" : "ed25519", options: [$0]) }
    defer { for server in [server, stranger] + outdated { server.stop() } }
    var account = try server.account(passphrase: "wrong")
    #expect(await problem(account, server) == .invalidPrivateKey)
    account[.privateKey] = try stranger.account()[.privateKey]
    account[.password] = ""
    #expect(await problem(account, server) == .invalidCredentials)
    // Nothing outdated is offered, so a server that has nothing else can't be used.
    for weak in outdated { #expect(await problem(try weak.account(), weak) == .noEncryption) }
    account[.host] = "no-such-host.invalid"
    #expect(await problem(account) == .hostNotFound("no-such-host.invalid"))
  }
}

extension CloudAccount {
  /// The fingerprint of the key it's saved with.
  fileprivate var serverFingerprint: String { hostKey.map { ServerKey(host: "", line: $0).fingerprint } ?? "" }
}
