#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
import NetworkRoute

/// The key of an SFTP server, which shows that it's the same one every time.
public struct ServerKey: Sendable, Equatable {
  public let host: String
  /// A line in OpenSSH's list of known servers.
  public let line: String

  /// The key as SSH sends it.
  var key: Data { KnownKeys(line).keys.first ?? Data() }

  /// How OpenSSH shows it, such as "SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg".
  public var fingerprint: String { Self.fingerprint(of: key) }

  static func fingerprint(of key: Data) -> String {
    "SHA256:" + Data(SHA256.hash(data: key)).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
  }

  /// Whether a fingerprint that someone typed or pasted is this key's: OpenSSH's form, with or without "SHA256:" and the
  /// "=" at its end, SHA-256 in hexadecimal, or the older MD5 form that some devices show. A whole line that ssh-keygen -l
  /// printed works too.
  public func matches(_ typed: String) -> Bool { TypedFingerprint(typed)?.matches(key) == true }

  /// Whether what someone is typing is the fingerprint shown, for saying so while they type. Nil while it isn't a SHA-256
  /// fingerprint at all: an MD5 one can only be compared with the key itself, once they trust it.
  public static func isSame(_ fingerprint: String, as typed: String) -> Bool? {
    guard case .sha256(let value)? = TypedFingerprint(typed), case .sha256(let shown)? = TypedFingerprint(fingerprint) else { return nil }
    return value == shown
  }
}

extension CloudAccount {
  /// The server's name, as the person typed it or pasted a whole address.
  private var serverName: String {
    let text = self[.host]
    return (text.contains("://") ? URL(string: text)?.host() : nil) ?? text.split(separator: "/").first.map(String.init) ?? text
  }

  /// Asks the server for its key, before anything about the person is sent.
  public func serverKey() async throws -> ServerKey {
    let host = serverName
    do { return ServerKey(host: host, line: try await SecureShell.key(of: self)) } catch CloudError.noEncryption {
      #if os(macOS)
      // An older server, which only macOS's own client gets along with. Through another server, there's only Swirl's.
      if ssh?.jumpHost == nil, let line = await scan(host).first { return ServerKey(host: host, line: line) }
      #endif
      throw CloudError.noEncryption
    }
  }

  /// The keys to save for this SFTP server once the person said yes: the key it shows if `confirmed` is its fingerprint,
  /// or another of its keys whose fingerprint that is. If the server still has a key that's `saved`, those stay.
  /// - Parameters:
  ///   - confirmed: The fingerprint that was shown, or the one the person typed. Nil or empty asks for the key's fingerprint.
  ///   - saved: The keys saved for the same server, if it's known.
  /// - Throws: `unknownServer` or `serverKeyChanged` with the fingerprint to compare, or `wrongFingerprint` when none of
  ///   the server's keys has the one typed. Nothing about the person is sent in either case.
  public func confirmedServerKey(_ confirmed: String?, saved: String?) async throws -> String { try await confirmedServerKeys(confirmed, saved: saved).lines }

  /// The same, and whether it took `confirmed` to say yes, which is then used up.
  func confirmedServerKeys(_ confirmed: String?, saved: String?) async throws -> (lines: String, isUsed: Bool) {
    let key = try await serverKey()
    let known = KnownKeys(saved)
    // It's one of the keys it had: nothing changed, and there's nothing to say yes to.
    if let saved, known.contains(key.key) { return (saved, false) }
    // Or one the person said yes to a moment ago, while another server waited for its yes.
    let port = sshTarget.port
    if let lines = ServerKeyConsent.shared.lines(host: key.host, port: port), KnownKeys(lines).contains(key.key) { return (lines, false) }
    let typed = confirmed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !typed.isEmpty else {
      throw known.isEmpty
        ? CloudError.unknownServer(host: key.host, fingerprint: key.fingerprint) : CloudError.serverKeyChanged(host: key.host, fingerprint: key.fingerprint)
    }
    if key.matches(typed) {
      ServerKeyConsent.shared.remember(key.line, host: key.host, port: port)
      return (key.line, true)
    }
    // Whoever gave the fingerprint may have looked at another of the server's keys.
    for other in await otherKeys(than: key) where other.matches(typed) {
      ServerKeyConsent.shared.remember(other.line, host: key.host, port: port)
      return (other.line, true)
    }
    throw CloudError.wrongFingerprint(host: key.host, fingerprint: key.fingerprint)
  }

  /// A Mac's ssh only says that the key changed. Which key the server shows now is looked up, so the person can compare it.
  public func explaining(_ error: any Error, saved: String?) async -> any Error {
    guard provider == .sftp, error as? CloudError == .serverChanged, let key = try? await serverKey(), !KnownKeys(saved).contains(key.key) else { return error }
    return CloudError.serverKeyChanged(host: key.host, fingerprint: key.fingerprint)
  }

  /// The server's keys of the other kinds, each proven in a connection of its own, as ssh-keyscan does it.
  private func otherKeys(than key: ServerKey) async -> [ServerKey] {
    let type = SSHHostKey.type(of: key.key)
    var found: [ServerKey] = []
    for kind in ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"] where kind != type {
      guard !Task.isCancelled else { break }
      if let line = try? await SecureShell.key(of: self, offering: SSHHostKey.algorithms(for: kind)) { found.append(ServerKey(host: key.host, line: line)) }
    }
    #if os(macOS)
    if found.isEmpty, ssh?.jumpHost == nil { found = await scan(key.host).map { ServerKey(host: key.host, line: $0) }.filter { $0.key != key.key } }
    #endif
    return found
  }

  #if os(macOS)
  /// Asks macOS's own tools, the way the route says for SFTP. ssh-keyscan can't go through anything, so it only asks
  /// while that way is straight there. Otherwise ssh goes through a ticket for the relay, takes the key the server shows into a
  /// list of its own and then can't sign in: it has a made-up name and no way to.
  /// - Returns: A line for each of the server's keys, the best kind first.
  private func scan(_ host: String, router: NetworkRouter = .shared, relay: LocalRelay = .shared) async -> [String] {
    guard !host.hasPrefix("-"), !host.isEmpty, !host.contains(where: \.isWhitespace) else { return [] }
    let port = Int(self[.port]) ?? URL(string: self[.host])?.port
    // It waits while the route isn't ready, and never goes another way meanwhile.
    guard let way = try? await SSHSession.way(to: self, router: router, relay: relay) else { return [] }
    let folder = FileManager.default.temporaryDirectory.appending(path: "scan-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
    else { return [] }
    defer { try? FileManager.default.removeItem(at: folder) }
    let process = Process(), output = Pipe(), ports = port.map { ["-p", "\($0)"] } ?? []
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    if way.ticket == nil {
      process.executableURL = URL(filePath: "/usr/bin/ssh-keyscan")
      process.arguments = ["-T", "15"] + ports + [host]
    } else {
      let relayed = SSHSession.relayed(way)
      process.executableURL = URL(filePath: "/usr/bin/ssh")
      process.arguments =
        [
          "-F", "/dev/null", "-T", "-x", "-a", "-o", "BatchMode=yes", "-o", "UserKnownHostsFile=hosts", "-o", "GlobalKnownHostsFile=/dev/null",
          "-o", "HashKnownHosts=no", "-o", "StrictHostKeyChecking=accept-new", "-o", "UpdateHostKeys=no", "-o", "IdentityFile=none",
          "-o", "IdentityAgent=none", "-o", "PubkeyAuthentication=no", "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no",
          "-o", "LogLevel=ERROR",
        ] + SSHSession.algorithms + ports + relayed.options + ["-l", "swirl", "--", host, "true"]
      process.environment = ["PATH": "/usr/bin:/bin", "HOME": folder.path].merging(relayed.environment) { $1 }
    }
    // What went one way stops once that isn't the way anymore, and neither tool takes longer than this.
    let watch = router.watch(way.route) { [process] in if process.isRunning { process.terminate() } }
    defer { watch.cancel() }
    let limit = Task { [process] in
      guard (try? await Task.sleep(for: .seconds(30))) != nil else { return }
      if process.isRunning { process.terminate() }
    }
    defer { limit.cancel() }
    let printed: String? = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
        // The way may have changed before there was anything for the watch to stop.
        if !router.isCurrent(way.route) { process.terminate() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        continuation.resume(returning: router.isCurrent(way.route) ? String(decoding: data, as: UTF8.self) : nil)
      }
    }
    guard let printed else { return [] }
    let text = way.ticket == nil ? printed : (try? String(contentsOf: folder.appending(path: "hosts"), encoding: .utf8)) ?? ""
    // Only kinds whose signatures Swirl takes, and RSA with 2048 bits or more.
    let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { line in
      !line.hasPrefix("#") && KnownKeys(line).keys.first.map(SSHHostKey.isUsable) == true
    }
    return ["ssh-ed25519", "ecdsa-", "ssh-rsa"].flatMap { kind in lines.filter { $0.contains(" " + kind) } }
  }
  #endif
}
