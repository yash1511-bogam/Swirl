#if os(macOS)
import Foundation
import Synchronization

/// Runs macOS's SSH client. The password reaches it through a pipe and the private key through a key
/// agent of its own, so neither is ever in a file, a command line or the environment.
final class SSHSession: SFTPTransport, @unchecked Sendable {
  private let input: FileHandle
  private let output: FileHandle
  private let ssh: Process
  private let folder: URL
  private let errors: ErrorText
  private let host: String
  /// Stops offering the password, once it's no longer needed.
  private let signedIn: @Sendable () -> Void

  private final class ErrorText: Sendable {
    private let text = Mutex("")
    func append(_ data: Data) { text.withLock { $0 += String(decoding: data, as: UTF8.self) } }
    var value: String { text.withLock { $0 } }
  }

  private init(
    ssh: Process, folder: URL, host: String, input: FileHandle, output: FileHandle, errors: ErrorText,
    signedIn: @escaping @Sendable () -> Void = {}
  ) {
    self.signedIn = signedIn
    self.ssh = ssh
    self.folder = folder
    self.host = host
    self.input = input
    self.output = output
    self.errors = errors
  }

  deinit { stop() }

  static func start(_ account: CloudAccount) async throws -> SSHSession {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try open(account) }) }
    }
  }

  private static func open(_ account: CloudAccount) throws -> SSHSession {
    let text = account[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    let host = url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text
    let user = account[.username]
    // Neither may look like one of SSH's options.
    guard !host.hasPrefix("-"), !user.hasPrefix("-"), !host.isEmpty, !(host + user).contains(where: \.isWhitespace) else {
      throw CloudError.hostNotFound(host)
    }
    guard let askpass = SFTPDrive.askpass else { throw CloudError.busy }

    // Names in it stay short: the agent's socket has a limit of about 100 characters.
    let folder = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var agent: Process?
    do {
      if let key = account.hostKey { try Data((key + "\n").utf8).write(to: folder.appending(path: "hosts")) }
      let environment = [
        "PATH": "/usr/bin:/bin", "HOME": folder.path, "SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force",
        "SWIRL_PIPE": folder.appending(path: "secret").path,
      ]
      let secret = SecretPipe(folder.appending(path: "secret"))

      func process(_ tool: String, _ arguments: [String], _ extra: [String: String] = [:]) -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/\(tool)")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment.merging(extra) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
      }

      let key = account[.privateKey]
      if !key.isEmpty {
        let running = process("ssh-agent", ["-D", "-a", "agent"])
        try running.run()
        agent = running
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: folder.appending(path: "agent").path) { usleep(20_000) }
        let adding = process("ssh-add", ["-q", "-t", "120", "-"], ["SSH_AUTH_SOCK": "agent"])
        let pipe = Pipe()
        adding.standardInput = pipe
        secret.offer(account[.password], isOnce: true)
        try adding.run()
        // Keys copied from elsewhere may have Windows line ends or lack the last one.
        try? pipe.fileHandleForWriting.write(contentsOf: Data((key.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8))
        try? pipe.fileHandleForWriting.close()
        adding.waitUntilExit()
        secret.withdraw()
        guard adding.terminationStatus == 0 else { throw CloudError.invalidPrivateKey }
      }

      var options = [
        "-F", "/dev/null", "-T", "-x", "-a", "-o", "UserKnownHostsFile=hosts", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HashKnownHosts=no",
        "-o", "StrictHostKeyChecking=\(account.hostKey == nil ? "accept-new" : "yes")", "-o", "UpdateHostKeys=no", "-o", "NumberOfPasswordPrompts=1", "-o", "ConnectTimeout=20",
        "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4", "-o", "IdentityFile=none", "-o", "LogLevel=ERROR",
        "-o", "PreferredAuthentications=\(key.isEmpty ? "" : "publickey,")password,keyboard-interactive",
      ]
      options += key.isEmpty ? ["-o", "IdentityAgent=none", "-o", "PubkeyAuthentication=no"] : ["-o", "IdentityAgent=agent"]
      if let port = Int(account[.port]) ?? url?.port { options += ["-p", "\(port)"] }
      let ssh = process("ssh", options + ["-l", user, "-s", "--", host, "sftp"])
      let input = Pipe(), output = Pipe(), error = Pipe()
      ssh.standardInput = input
      ssh.standardOutput = output
      ssh.standardError = error
      // Writing after SSH ended should be an error, not the end of the app.
      _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
      let errors = ErrorText()
      error.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty { handle.readabilityHandler = nil } else { errors.append(data) }
      }
      secret.offer(account[.password])
      ssh.terminationHandler = { _ in secret.withdraw() }
      try ssh.run()
      return SSHSession(
        ssh: ssh, folder: folder, host: host, input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: errors,
        signedIn: { [agent] in
          secret.withdraw()
          // Its key isn't needed anymore either.
          if agent?.isRunning == true { agent?.terminate() }
        })
    } catch {
      agent?.terminate()
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  /// Talks to a server program directly, without a network or signing in. For tests.
  static func direct(_ program: URL, _ arguments: [String]) throws -> SSHSession {
    let folder = FileManager.default.temporaryDirectory.appending(path: "direct-\(UUID().uuidString)")
    let process = Process(), input = Pipe(), output = Pipe()
    process.executableURL = program
    process.arguments = arguments
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try process.run()
    return SSHSession(
      ssh: process, folder: folder, host: "", input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: ErrorText())
  }

  func write(_ data: Data) throws { try input.write(contentsOf: data) }
  func read(upTo count: Int) -> Data? { try? output.read(upToCount: count) }

  func stop() {
    signedIn()
    if ssh.isRunning { ssh.terminate() }
    try? FileManager.default.removeItem(at: folder)
  }

  /// The server's key as SSH saved it. Asked for once signed in.
  func hostKey() -> String? {
    signedIn()
    guard let text = try? String(contentsOf: folder.appending(path: "hosts"), encoding: .utf8) else { return nil }
    return text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.joined(separator: "\n")
  }

  /// Why the connection ended, from what SSH said about it.
  func problem() -> CloudError {
    // Its last words can arrive a moment after the connection is gone.
    for _ in 0..<20 where ssh.isRunning || errors.value.isEmpty { usleep(20_000) }
    let text = errors.value
    let reasons: [(String, CloudError)] = [
      ("IDENTIFICATION HAS CHANGED", .serverChanged), ("Host key verification failed", .serverChanged), ("Permission denied", .invalidCredentials),
      ("Too many authentication failures", .invalidCredentials), ("Could not resolve", .hostNotFound(host)), ("Connection refused", .refused(host)),
      ("timed out", .timedOut), ("Network is unreachable", .offline), ("No route to host", .offline), ("subsystem request failed", .noFileAccess),
      ("Unable to negotiate", .noEncryption),
    ]
    return reasons.first { text.localizedCaseInsensitiveContains($0.0) }?.1 ?? .offline
  }
}

/// Gives a secret to a program that asks for it, through a named pipe that never holds it on disk.
private final class SecretPipe: Sendable {
  private let url: URL
  private let current = Mutex<Flag?>(nil)

  init(_ url: URL) { self.url = url }

  /// Answers until it's withdrawn: SSH can ask once for each way of signing in.
  /// - Parameter isOnce: Whether to answer with nothing from the second time on, which makes a program
  ///   that would keep asking after a wrong answer give up.
  func offer(_ secret: String, isOnce: Bool = false) {
    guard mkfifo(url.path, 0o600) == 0 || errno == EEXIST else { return }
    let isOver = Flag()
    current.withLock { $0 = isOver }
    let path = url.path
    Thread.detachNewThread {
      var bytes = Array((secret + "\n").utf8)
      while !isOver.isSet {
        // Waits here until someone reads.
        let pipe = Darwin.open(path, O_WRONLY)
        guard pipe >= 0 else { return }
        _ = fcntl(pipe, F_SETNOSIGPIPE, 1)
        if !isOver.isSet { _ = bytes.withUnsafeBytes { Darwin.write(pipe, $0.baseAddress, $0.count) } }
        Darwin.close(pipe)
        if isOnce { bytes = Array("\n".utf8) }
        usleep(100_000)  // Lets the reader see the end before the next answer.
      }
    }
  }

  func withdraw() {
    guard let isOver = current.withLock({ flag in defer { flag = nil }; return flag }) else { return }
    isOver.set()
    let pipe = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
    guard pipe >= 0 else { return }
    usleep(20_000)
    Darwin.close(pipe)
  }
}
#endif
