#if os(macOS)
import Foundation
import NetworkRoute
import Synchronization

/// Runs macOS's SSH client. The password reaches it through a pipe and the private key through a key
/// agent of its own, so neither is ever in a file, a command line or the environment.
///
/// It goes the way the route says for SFTP. While that's straight there, ssh connects by itself; otherwise it reaches
/// the server through the relay, which binds to the VPN or goes through the proxy and looks the name up that way: its
/// ProxyCommand hands a one-time ticket to the relay. Either way, ssh ends once that's no longer the way.
final class SSHSession: SFTPTransport, @unchecked Sendable {
  private let input: FileHandle
  private let output: FileHandle
  private let ssh: Process
  private let folder: URL
  private let errors: ErrorText
  private let host: String
  /// Stops offering the password, once it's no longer needed.
  private let signedIn: @Sendable () -> Void
  private let router: NetworkRouter
  /// Ends ssh when the route changes.
  private let watch: RouteWatch?
  /// The saved connection, whose keys ssh may learn more of (UpdateHostKeys), and the keys it started with.
  private let account: UUID?
  private let basis: String?
  /// The keys as ssh last wrote them, kept once its folder is gone.
  private let lastKeys = Mutex<String?>(nil)

  /// What macOS's ssh may use, as Swirl's own client: nothing with SHA-1, no MACs with 64-bit tags, no DSA, and new keys
  /// after 1 GB or an hour. The rest is ssh's own choice, which only has current methods, and finite-field Diffie-Hellman
  /// of 2048 bits or more for servers that have nothing else. ssh prefers kinds of keys that are known.
  static let algorithms = [
    "-o", "KexAlgorithms=-*sha1*", "-o", "Ciphers=-*cbc,3des*,arcfour*,blowfish*", "-o", "MACs=-*sha1*,*md5*,umac-64*",
    "-o", "HostKeyAlgorithms=-ssh-rsa,ssh-rsa-cert-v01@openssh.com,ssh-dss*", "-o", "PubkeyAcceptedAlgorithms=-ssh-rsa,ssh-rsa-cert-v01@openssh.com,ssh-dss*",
    "-o", "RekeyLimit=1G 1h",
  ]

  private final class ErrorText: Sendable {
    private let text = Mutex("")
    func append(_ data: Data) { text.withLock { $0 += String(decoding: data, as: UTF8.self) } }
    var value: String { text.withLock { $0 } }
  }

  /// How ssh reaches the server: by itself, or through a ticket for the relay.
  struct Way: Sendable {
    let route: Route
    let ticket: RelayTicket?
  }

  private init(
    ssh: Process, folder: URL, host: String, input: FileHandle, output: FileHandle, errors: ErrorText, router: NetworkRouter = .shared,
    watch: RouteWatch? = nil, account: CloudAccount? = nil, signedIn: @escaping @Sendable () -> Void = {}
  ) {
    self.signedIn = signedIn
    self.ssh = ssh
    self.folder = folder
    self.host = host
    self.input = input
    self.output = output
    self.errors = errors
    self.router = router
    self.watch = watch
    self.account = account?.id
    basis = account?.hostKey
  }

  deinit { stop() }

  static func start(_ account: CloudAccount, router: NetworkRouter = .shared, relay: LocalRelay = .shared) async throws -> SSHSession {
    // ssh only takes a key that's saved, or one an authority vouches for. One nobody said yes to is shown first, before
    // anything about the person is sent, and so is a new key of the server in between, which is checked on its own.
    if let jump = account.ssh?.jumpHost, jump.hostKey?.isEmpty != false {
      let key = try await jump.serverKey()
      throw CloudError.unknownServer(host: key.host, fingerprint: key.fingerprint)
    }
    guard account.knowsServer else {
      let key = try await account.serverKey()
      throw CloudError.unknownServer(host: key.host, fingerprint: key.fingerprint)
    }
    // ssh reaches the server in between first, so that's where the route goes.
    let way = try await Self.way(to: account.ssh?.jumpHost ?? account, router: router, relay: relay)
    let questions = SecureShell.questions, signer = SecureShell.signer
    return try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try open(account, way, router, questions, signer) }) }
    }
  }

  /// The server's name and port, as the person typed them or pasted a whole address.
  private static func target(_ account: CloudAccount) -> (host: String, port: Int?) {
    let text = account[.host]
    let url = text.contains("://") ? URL(string: text) : nil
    return (url?.host() ?? text.split(separator: "/").first.map(String.init) ?? text, Int(account[.port]) ?? url?.port)
  }

  /// The way once the route is ready, and a ticket for the relay unless it's straight there.
  static func way(to account: CloudAccount, router: NetworkRouter, relay: LocalRelay) async throws -> Way {
    let (host, port) = target(account)
    let route = try await router.cloudRoute(.sftp, to: host, waitingAtMost: .seconds(30))
    if case .direct = route.decision { return Way(route: route, ticket: nil) }
    guard let number = UInt16(exactly: port ?? 22), number != 0 else { throw CloudError.refused(host) }
    do {
      return Way(route: route, ticket: try await relay.ticket(for: .sftp, to: host, port: number))
    } catch {
      throw CloudError.from(route: error, host: host)
    }
  }

  /// What ssh is told, and the variables it gets, to reach the server the way `way` says.
  static func relayed(_ way: Way) -> (options: [String], environment: [String: String]) {
    guard let ticket = way.ticket else { return ([], [:]) }
    // It never sees the server's address, so it can't compare it with what it saw before.
    return (ticket.sshOptions + ["-o", "CheckHostIP=no"], ticket.environment)
  }

  private static func open(
    _ account: CloudAccount, _ way: Way, _ router: NetworkRouter, _ questions: ShellQuestions, _ signer: DeviceKeySigner
  ) throws -> SSHSession {
    let (host, port) = target(account)
    let user = account[.username], jump = account.ssh?.jumpHost
    // None may look like one of SSH's options, and the server in between's go into a file of settings as they are.
    for server in [account] + (jump.map { [$0] } ?? []) {
      let name = target(server).host, login = server[.username]
      guard !name.hasPrefix("-"), !login.hasPrefix("-"), !name.isEmpty, !(name + login).contains(where: \.isWhitespace) else { throw CloudError.hostNotFound(name) }
      // The server's own name reaches the shell of the jump's ProxyCommand (%h), so then it's as plain as the other's.
      guard (server.id == account.id && jump == nil) || (SSHHop.isPlain(name) && SSHHop.isPlain(login)) else { throw CloudError.hostNotFound(name) }
    }
    guard let askpass = SFTPDrive.askpass else { throw CloudError.busy }

    // Names in it stay short: the agent's socket has a limit of about 100 characters.
    let folder = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var hops: [SSHHop] = []
    do {
      // Its path goes into commands and settings.
      guard SSHHop.isPlain(folder.path) else { throw CloudError.busy }
      let environment = ["PATH": "/usr/bin:/bin", "HOME": folder.path, "SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force"]
      let server = try SSHHop(account, prefix: "", folder: folder, base: environment, questions: questions, signer: signer)
      hops.append(server)
      // Only the keys that are saved, and those the server proves after signing in, which are kept from then on.
      var options = ["-F", "/dev/null", "-T", "-x", "-a"] + SSHHop.options(SSHHop.common + [("UpdateHostKeys", "yes")] + server.settings)
      if let port { options += ["-p", "\(port)"] }
      var extra = server.environment
      if let jump {
        // As ProxyJump does it: another ssh reaches the server in between and carries this one's connection (-W), but with
        // settings and an environment of its own, so each server is checked against its own keys and gets its own answers.
        let through = try SSHHop(jump, prefix: "jump-", folder: folder, base: environment, questions: questions, signer: signer)
        hops.append(through)
        var settings = SSHHop.common + [("UpdateHostKeys", "no"), ("ForwardAgent", "no"), ("ForwardX11", "no"), ("ClearAllForwardings", "yes")] + through.settings
        if let ticket = way.ticket, let command = ticket.sshOptions.last.map({ String($0.dropFirst("ProxyCommand=".count)) }) {
          settings += [("ProxyCommand", command), ("CheckHostIP", "no")]
          extra.merge(ticket.environment) { $1 }
        }
        let file = folder.appending(path: "jump.conf")
        try Data(SSHHop.configuration(jump, settings).utf8).write(to: file)
        let variables = through.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        options += ["-o", "ProxyCommand=/usr/bin/env \(variables) /usr/bin/ssh -F \(file.path) -W '[%h]:%p' swirl-jump", "-o", "CheckHostIP=no"]
      } else {
        let relay = relayed(way)
        options += relay.options
        extra.merge(relay.environment) { $1 }
      }
      let ssh = Process()
      ssh.executableURL = URL(filePath: "/usr/bin/ssh")
      ssh.arguments = options + ["-l", user, "-s", "--", host, "sftp"]
      ssh.currentDirectoryURL = folder
      ssh.environment = environment.merging(extra) { $1 }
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
      let all = hops
      ssh.terminationHandler = { _ in for hop in all { hop.finish() } }
      try ssh.run()
      // What went one way mustn't go on once that isn't the way anymore, such as when the VPN goes away.
      let watch = router.watch(way.route) { [ssh] in if ssh.isRunning { ssh.terminate() } }
      return SSHSession(
        ssh: ssh, folder: folder, host: host, input: input.fileHandleForWriting, output: output.fileHandleForReading, errors: errors,
        router: router, watch: watch, account: account,
        // Nothing is asked once signed in, and no key is needed anymore either.
        signedIn: { for hop in all { hop.finish() } })
    } catch {
      for hop in hops { hop.finish() }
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
    watch?.cancel()
    signedIn()
    if ssh.isRunning { ssh.terminate() }
    // What ssh learned of the server's keys stays, for this connection and its next ones.
    if let lines = knownLines() {
      lastKeys.withLock { $0 = lines }
      if let account { LearnedServerKeys.shared.record(lines, for: account, basis: basis) }
    }
    try? FileManager.default.removeItem(at: folder)
  }

  /// The server's keys as ssh saved them. Asked for once signed in.
  func hostKey() -> String? {
    signedIn()
    return knownLines() ?? lastKeys.withLock { $0 }
  }

  private func knownLines() -> String? {
    guard let text = try? String(contentsOf: folder.appending(path: "hosts"), encoding: .utf8) else { return nil }
    // Authorities are the connection's own settings, not keys ssh learned.
    let lines = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") && !$0.hasPrefix("@") }.joined(separator: "\n")
    return lines.isEmpty ? nil : lines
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
    if let known = reasons.first(where: { text.localizedCaseInsensitiveContains($0.0) })?.1 { return known }
    // Through the relay, ssh only sees the connection end. When the route was why, it says so.
    if !host.isEmpty, let refusal = router.refusal(.sftp, to: host) { return refusal }
    return .offline
  }
}

/// Gives a secret to a program that asks for it, through a named pipe that never holds it on disk.
final class SecretPipe: Sendable {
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
      // The answer doesn't stay in memory once it's been given.
      defer { bytes.wipe() }
      while !isOver.isSet {
        // Waits here until someone reads.
        let pipe = Darwin.open(path, O_WRONLY)
        guard pipe >= 0 else { return }
        _ = fcntl(pipe, F_SETNOSIGPIPE, 1)
        if !isOver.isSet { _ = bytes.withUnsafeBytes { Darwin.write(pipe, $0.baseAddress, $0.count) } }
        Darwin.close(pipe)
        if isOnce {
          bytes.wipe()
          bytes = Array("\n".utf8)
        }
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
