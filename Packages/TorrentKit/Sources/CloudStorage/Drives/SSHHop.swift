#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// What macOS's ssh needs for one server, in the connection's private folder: the keys and authorities the server is known
/// by, the way the person's key is proven, and what answers ssh's questions. A connection through another server has one for
/// each, so each server's key is checked against its own list and each gets its own password and questions.
final class SSHHop: @unchecked Sendable {
  /// ssh's settings for this server, as its options name them.
  let settings: [(String, String)]
  /// What the ssh for this server gets in its environment, besides the connection's.
  let environment: [String: String]
  /// The system's ssh-agent, which reads an imported key from a pipe, or Swirl's own, which also signs with the Secure Enclave.
  private let systemAgent: Process?
  private let ownAgent: SSHAgent?
  private let askPass: AskPass

  /// What every server gets: only the keys that are saved and what authorities vouch for, and no SHA-1, CBC or DSA.
  static let common: [(String, String)] =
    [
      ("GlobalKnownHostsFile", "/dev/null"), ("HashKnownHosts", "no"), ("StrictHostKeyChecking", "yes"), ("NumberOfPasswordPrompts", "1"),
      ("ConnectTimeout", "20"), ("ServerAliveInterval", "15"), ("ServerAliveCountMax", "4"), ("IdentityFile", "none"), ("LogLevel", "ERROR"),
    ] + stride(from: 0, to: SSHSession.algorithms.count - 1, by: 2).compactMap { index -> (String, String)? in
      let option = SSHSession.algorithms[index + 1]
      guard let equals = option.firstIndex(of: "=") else { return nil }
      return (String(option[..<equals]), String(option[option.index(after: equals)...]))
    }

  /// - Parameters:
  ///   - prefix: In front of the names of its files: "" for the server, "jump-" for the one in between.
  ///   - base: The connection's environment, which ssh-add gets too.
  init(_ account: CloudAccount, prefix: String, folder: URL, base: [String: String], questions: ShellQuestions, signer: DeviceKeySigner) throws {
    let host = account.sshTarget.host
    let hosts = folder.appending(path: prefix + "hosts")
    let known = Self.knownHosts(account)
    if !known.isEmpty { try Data((known + "\n").utf8).write(to: hosts) }
    var settings = [("UserKnownHostsFile", hosts.path)]
    let key = account[.privateKey], text = account.ssh?.certificate ?? ""
    let certificate = try text.isEmpty ? nil : UserCertificate(text)
    var systemAgent: Process?, ownAgent: SSHAgent?
    do {
      if let device = account.ssh?.deviceKey {
        let imported = try key.isEmpty ? nil : SSHUserKey(key, passphrase: account[.password])
        let socket = folder.appending(path: prefix + "own")
        ownAgent = try SSHAgent(at: socket, device: device, imported: imported, certificate: certificate, server: host, signer: signer)
        settings += [("IdentityAgent", socket.path), ("PubkeyAuthentication", "yes")]
      } else if !key.isEmpty {
        let socket = folder.appending(path: prefix + "agent")
        systemAgent = try Self.startAgent(socket, key, passphrase: account[.password], folder: folder, base: base)
        settings += [("IdentityAgent", socket.path), ("PubkeyAuthentication", "yes")]
        // ssh pairs the certificate with the agent's key itself.
        if let certificate {
          let file = folder.appending(path: prefix + "cert.pub")
          try Data(("\(certificate.certificate.type) \(certificate.certificate.blob.base64EncodedString())\n").utf8).write(to: file)
          settings.append(("CertificateFile", file.path))
        }
      } else {
        settings += [("IdentityAgent", "none"), ("PubkeyAuthentication", "no")]
      }
    } catch {
      systemAgent?.terminate()
      ownAgent?.stop()
      throw error
    }
    let hasKey = account.ssh?.deviceKey != nil || !key.isEmpty
    settings.append(("PreferredAuthentications", (hasKey ? "publickey," : "") + "password,keyboard-interactive"))
    self.settings = settings
    self.systemAgent = systemAgent
    self.ownAgent = ownAgent
    let askPass = AskPass(folder: folder, prefix: prefix, password: account[.password], server: host, questions: questions)
    self.askPass = askPass
    environment = askPass.environment
    askPass.start()
  }

  /// Once signed in, nothing is asked anymore, and no key is needed.
  func finish() {
    askPass.stop()
    if systemAgent?.isRunning == true { systemAgent?.terminate() }
    ownAgent?.stop()
  }

  /// The saved keys as known_hosts lines, and a "@cert-authority" line for each authority: one that came as a bare key vouches
  /// for this server's name only.
  static func knownHosts(_ account: CloudAccount) -> String {
    let (host, port) = account.sshTarget
    let name = port == 22 ? host : "[\(host)]:\(port)"
    var lines = (account.hostKey ?? "").split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("@") }
    for authority in account.ssh?.hostAuthorities ?? [] {
      guard let type = SSHHostKey.type(of: authority.key), isPlain(authority.patterns ?? name) else { continue }
      lines.append("@cert-authority \(authority.patterns ?? name) \(type) \(authority.key.base64EncodedString())")
    }
    return lines.joined(separator: "\n")
  }

  /// Whether text can go into a command line or a setting of ssh's as it is: no spaces, quotes, newlines or tokens.
  static func isPlain(_ text: String) -> Bool {
    !text.isEmpty && text.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "/._-:[]@,*?!+=".unicodeScalars.contains($0)) }
  }

  /// The settings as `-o` options.
  static func options(_ settings: [(String, String)]) -> [String] { settings.flatMap { ["-o", "\($0.0)=\($0.1)"] } }

  /// A file of ssh's settings for the server in between, which the ssh that reaches it reads, under the name "swirl-jump".
  static func configuration(_ account: CloudAccount, _ settings: [(String, String)]) -> String {
    let (host, port) = account.sshTarget
    let lines = [("HostName", host), ("Port", "\(port)"), ("User", account[.username])] + settings
    return "Host swirl-jump\n" + lines.map { "  \($0.0) \($0.1)\n" }.joined()
  }

  /// ssh-agent with the key, which ssh-add reads from a pipe and decrypts with the passphrase from another.
  private static func startAgent(_ socket: URL, _ key: String, passphrase: String, folder: URL, base: [String: String]) throws -> Process {
    func process(_ tool: String, _ arguments: [String], _ extra: [String: String] = [:]) -> Process {
      let process = Process()
      process.executableURL = URL(filePath: "/usr/bin/\(tool)")
      process.arguments = arguments
      process.currentDirectoryURL = folder
      process.environment = base.merging(extra) { $1 }
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      return process
    }
    let agent = process("ssh-agent", ["-D", "-a", socket.path])
    try agent.run()
    for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket.path) { usleep(20_000) }
    let pipe = folder.appending(path: socket.lastPathComponent + "-secret")
    let secret = SecretPipe(pipe)
    // Ten minutes, for a server in between whose questions the person takes their time to answer first.
    let adding = process("ssh-add", ["-q", "-t", "600", "-"], ["SSH_AUTH_SOCK": socket.path, "SWIRL_PIPE": pipe.path])
    let input = Pipe()
    adding.standardInput = input
    secret.offer(passphrase, isOnce: true)
    do { try adding.run() } catch {
      secret.withdraw()
      agent.terminate()
      throw error
    }
    // Keys copied from elsewhere may have Windows line ends or lack the last one.
    var text = Data((key.replacingOccurrences(of: "\r\n", with: "\n") + "\n").utf8)
    try? input.fileHandleForWriting.write(contentsOf: text)
    text.wipe()
    try? input.fileHandleForWriting.close()
    adding.waitUntilExit()
    secret.withdraw()
    guard adding.terminationStatus == 0 else {
      agent.terminate()
      throw CloudError.invalidPrivateKey
    }
    return agent
  }
}

/// Answers what ssh asks through SSH_ASKPASS, for one server: its password, and what the server asks while signing in, which
/// the person answers (`ShellQuestions`). ssh-askpass.sh writes ssh's question into one named pipe and reads the answer from
/// another, so neither is ever in a file. ssh doesn't say whether an answer may be seen, so none is shown.
final class AskPass: Sendable {
  private let questionPath: String
  private let answerPath: String
  private let password: String
  private let server: String
  private let questions: ShellQuestions
  private struct State {
    var isOver = false
    var hasSentPassword = false
  }
  private let state = Mutex(State())

  init(folder: URL, prefix: String, password: String, server: String, questions: ShellQuestions) {
    questionPath = folder.appending(path: prefix + "ask").path
    answerPath = folder.appending(path: prefix + "answer").path
    self.password = password
    self.server = server
    self.questions = questions
  }

  var environment: [String: String] { ["SWIRL_ASK": questionPath, "SWIRL_PIPE": answerPath] }
  private var isOver: Bool { state.withLock { $0.isOver } }

  func start() {
    guard mkfifo(questionPath, 0o600) == 0 || errno == EEXIST, mkfifo(answerPath, 0o600) == 0 || errno == EEXIST else { return }
    Thread.detachNewThread { [self] in
      while !isOver {
        // Waits here until the script writes a question, and reads it to its end.
        let input = Darwin.open(questionPath, O_RDONLY)
        guard input >= 0 else { return }
        var asked = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while asked.count < 8_192 {
          let count = Darwin.read(input, &buffer, buffer.count)
          guard count > 0 else { break }
          asked.append(contentsOf: buffer[0..<count])
        }
        Darwin.close(input)
        guard !isOver else { return }
        let text = String(decoding: asked, as: UTF8.self)
        let kind = text.prefix { $0 != "\n" }, prompt = String(text.drop { $0 != "\n" }.dropFirst())
        var reply = Array((respond(to: prompt, kind: String(kind)) + "\n").utf8)
        defer { reply.wipe() }
        // The script reads the answer right after it wrote the question. A script that's gone gets none.
        var output: Int32 = -1
        for _ in 0..<200 where !isOver {
          output = Darwin.open(answerPath, O_WRONLY | O_NONBLOCK)
          if output >= 0 { break }
          usleep(50_000)
        }
        guard output >= 0 else { continue }
        _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        _ = reply.withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
        Darwin.close(output)
      }
    }
  }

  func stop() {
    let wasOver = state.withLock { state -> Bool in
      defer { state.isOver = true }
      return state.isOver
    }
    guard !wasOver else { return }
    // Wakes the thread that waits for a question.
    let pipe = Darwin.open(questionPath, O_WRONLY | O_NONBLOCK)
    if pipe >= 0 { Darwin.close(pipe) }
  }

  /// The password where ssh asks for it, and where the server asks only for that; the person's answer otherwise. Nothing for
  /// confirmations, which ssh shouldn't need with these settings.
  private func respond(to prompt: String, kind: String) -> String {
    guard kind.isEmpty, !prompt.isEmpty else { return "" }
    let isPasswordPrompt = prompt.hasSuffix("'s password: ") || prompt.hasSuffix("'s password:")
    let mayUsePassword = state.withLock { state -> Bool in
      guard !password.isEmpty, !state.hasSentPassword, isPasswordPrompt || ShellQuestions.asksForPassword(prompt) || !questions.canAsk else { return false }
      state.hasSentPassword = true
      return true
    }
    if mayUsePassword { return password }
    guard questions.canAsk, !isPasswordPrompt else { return "" }
    let question = ShellQuestions.Question(server: server, title: "", instruction: "", prompts: [ShellQuestions.Prompt(text: prompt, isShown: false)])
    let box = Reply(), done = DispatchSemaphore(value: 0)
    let questions = questions
    Task {
      let answers = await questions.ask(question, within: SecureShell.Limits().questionTime)
      box.value.withLock { $0 = answers?.first }
      done.signal()
    }
    done.wait()
    return box.value.withLock { $0 } ?? ""
  }

  private final class Reply: Sendable {
    let value = Mutex<String?>(nil)
  }
}
#endif
