import Foundation
import Glibc
import OSLog
import ServerCore
import TorrentEngine

/// Where things are when the settings don't say: next to the program, as a package or the image has them.
enum Defaults {
  static let configuration = "/etc/swirl/server.toml"
  /// `<prefix>/bin/swirl-server` has `<prefix>/lib/swirl` and `<prefix>/share/swirl` beside it.
  static let prefix: String = {
    let program = (Posix.executable() as NSString).deletingLastPathComponent
    return (program as NSString).deletingLastPathComponent
  }()
  static var tools: String { prefix + "/lib/swirl/tools" }
  static var strings: String { prefix + "/share/swirl/strings" }
}

/// The version that runs, which Server/package.sh writes beside the program, as `<prefix>/share/swirl/version`.
enum Version {
  static let number: String = {
    let text = (try? String(contentsOfFile: Defaults.prefix + "/share/swirl/version", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let text, !text.isEmpty, text.count <= 32, text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) }) else {
      return "development"
    }
    return text
  }()
}

/// `swirl-server` and what it can be asked to do. Docs/SERVER.md describes each.
@MainActor
enum Commands {
  static let usage = """
    Usage: swirl-server [command] [--config <file>]

      run              Runs the server: an engine for each person, the status address, streaming (the usual)
      check            Checks the settings file and the key of the saved passwords, and starts nothing
      health           Asks the running server whether all is well, for a container's health check
      make-key [file]  Makes a key file for the saved passwords
      restore <ver>    Puts back each person's library as version <ver> left it, after going back to it
      pair             Pairs a device for remote control: a QR code and a code (--user <name>, --rights <right>)
      devices          Lists the paired devices (--user <name>, --json); devices rights|rename|remove <id> … changes them
      invite <user>    Invites a browser to the web page: a link and a code (--rights <right>, --name <sign-in>)
      connections      The cloud connections: list, add, change, test or remove one, as swirl connections does
      version          Says the version

    The settings are in /etc/swirl/server.toml, or where --config or SWIRL_CONFIG says.
    """

  /// What the words ask for: a command with the settings file and the words that are its own, help, or a mistake to say.
  enum Request: Equatable {
    case command(String, config: String?, rest: [String])
    case help
    case wrong(String)
  }

  static func request(_ arguments: [String]) -> Request {
    let commands: Set<String> = ["run", "check", "health", "make-key", "restore", "version", "engine", "pair", "devices", "invite", "connections"]
    var command: String?, config: String?, rest: [String] = []
    var index = 0
    reading: while index < arguments.count {
      let argument = arguments[index]
      switch argument {
      case "--config", "-c":
        guard index + 1 < arguments.count else { return .wrong(usage) }
        config = arguments[index + 1]
        index += 1
      case "--help", "-h", "help": return .help
      case "--version": command = "version"
      default:
        // Remote control's commands have options of their own.
        if argument.hasPrefix("-"), command != "pair", command != "devices", command != "invite", command != "connections" {
          return .wrong("Unknown option \(argument).\n\n\(usage)")
        }
        if command == nil {
          guard commands.contains(argument) else { return .wrong("Unknown command \(argument).\n\n\(usage)") }
          command = argument
          // Everything after it is swirl's, --help, --version and --config too, as swirl connections takes them.
          if argument == "connections" {
            rest = Array(arguments[(index + 1)...])
            break reading
          }
        } else {
          rest.append(argument)
        }
      }
      index += 1
    }
    return .command(command ?? "run", config: config, rest: rest)
  }

  static func main(_ arguments: [String]) async -> Int32 {
    let asked = request(arguments)
    if case .wrong(let text) = asked {
      Logging.say(text)
      return 64
    }
    guard case .command(let command, let config, let rest) = asked else {
      Logging.say(usage)
      return 0
    }
    switch command {
    case "run": return await run(config)
    case "check": return check(config)
    case "health": return health(config)
    case "make-key": return makeKey(config, rest.first)
    case "restore":
      guard let version = rest.first else {
        Logging.say("Which version? swirl-server restore <version>")
        return 64
      }
      return restore(config, version)
    case "version":
      print(Version.number)
      return 0
    case "engine": return await EngineChild.run()
    case "pair": return RemoteCommands.pair(config, rest)
    case "devices": return RemoteCommands.devices(config, rest)
    case "invite": return WebCommands.invite(config, rest)
    case "connections": return ConnectionCommands.run(config, rest)
    default:
      Logging.say("Unknown command \(command).\n\n\(usage)")
      return 64
    }
  }

  // MARK: The settings file

  static func load(_ config: String?, quietly: Bool = false) -> ServerSettings? {
    let environment = Posix.environment
    let isNamed = config != nil || environment["SWIRL_CONFIG"] != nil
    let path = config ?? environment["SWIRL_CONFIG"] ?? Defaults.configuration
    let defaults = ServerDefaults.from(environment)
    do {
      guard FileManager.default.fileExists(atPath: path) else {
        guard !isNamed else {
          Logging.say("There's no settings file at \(path).")
          return nil
        }
        if !quietly { Logging.say("There's no \(path): the server runs as Docs/SERVER.md describes it without one.") }
        return try ServerSettings.make(TOMLTable(), file: path, defaults: defaults)
      }
      let data = try Data(contentsOf: URL(filePath: path))
      return try ServerSettings.read(data, file: path, defaults: defaults)
    } catch let problems as SettingsProblems {
      Logging.say(problems.description)
    } catch {
      Logging.say("\(path) can't be read: \(error.localizedDescription)")
    }
    return nil
  }

  /// The engine's settings are checked with settings of their own, which go into a home folder of their own.
  static func privateHome(_ folder: String) {
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    setenv("HOME", folder, 1)
    setenv("XDG_CONFIG_HOME", folder + "/.config", 1)
  }

  // MARK: Commands

  static func check(_ config: String?) -> Int32 {
    guard let settings = load(config) else { return 78 }
    let home = FileManager.default.temporaryDirectory.appending(path: "swirl-check-\(UUID().uuidString)").path
    privateHome(home)
    defer { try? FileManager.default.removeItem(atPath: home) }
    let problems = SettingsCheck.problems(settings)
    guard problems.isEmpty else {
      Logging.say(SettingsProblems(file: config ?? Posix.environment["SWIRL_CONFIG"] ?? Defaults.configuration, problems: problems).description)
      return 78
    }
    do {
      switch settings.keys {
      case .file where access(settings.keyFile, F_OK) != 0 && settings.keyFile == settings.keyFolder + "/vault.key":
        Logging.say("Saved passwords: a key file is made at \(settings.keyFile) at the first start.")
      case .password: Logging.say("Saved passwords: the password is asked for at each start.")
      case .none: Logging.say("Saved passwords: none are saved (kind = \"none\").")
      default:
        if let key = try ServerKey.obtain(settings, mayAsk: false) { try ServerKey.verify(key, settings, writing: false) }
        Logging.say("Saved passwords: the key is there, and it's the one they were saved with.")
      }
    } catch {
      Logging.say("\(error)")
      return 77
    }
    Logging.say("yt-dlp, FFmpeg and QuickJS run with: \(ToolIsolation.report(tools: settings.tools)).")
    if let problem = WebPage.problem(settings) {
      Logging.say(problem)
      return 78
    }
    let status = settings.status.map(\.description).joined(separator: ", ")
    let streaming = settings.streaming.isEmpty ? "off" : settings.streaming.map(\.description).joined(separator: ", ")
    Logging.say("The settings are fine: \(settings.users.count) people, status on \(status.isEmpty ? "nothing" : status), streaming \(streaming).")
    return 0
  }

  static func health(_ config: String?) -> Int32 {
    guard let settings = load(config, quietly: true) else { return 2 }
    guard let address = settings.status.first?.local else {
      Logging.say("The settings have no status address ([status] listen).")
      return 2
    }
    guard let connection = try? Posix.connect(to: address, timeout: 5) else { return 1 }
    defer { close(connection) }
    guard Posix.writeAll(connection, Data("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)) else { return 1 }
    var answer = Data()
    while answer.count < 4096, let data = Posix.read(connection) { answer.append(data) }
    let text = String(decoding: answer, as: UTF8.self)
    if let body = text.range(of: "\r\n\r\n").map({ text[$0.upperBound...] }) { Logging.say(String(body.prefix(200))) }
    return text.hasPrefix("HTTP/1.1 200") ? 0 : 1
  }

  static func makeKey(_ config: String?, _ path: String?) -> Int32 {
    let file: String
    if let path {
      guard let checked = ServerSettings.path(path) else {
        Logging.say("The key file needs a full path.")
        return 64
      }
      file = checked
    } else {
      guard let settings = load(config) else { return 78 }
      file = settings.keyFile
    }
    guard access(file, F_OK) != 0 else {
      Logging.say("\(file) is there already, and stays as it is.")
      return 1
    }
    do {
      try KeyFile.make(file)
    } catch {
      Logging.say("\(file): \(error)")
      return 73
    }
    Logging.say("Made \(file). Keep a copy somewhere safe: without it, the saved passwords can't be opened.")
    return 0
  }

  static func restore(_ config: String?, _ version: String) -> Int32 {
    guard let settings = load(config) else { return 78 }
    guard Lock.take(settings.data) else {
      Logging.say("The server runs: stop it first, with systemctl stop swirl or docker stop.")
      return 75
    }
    do {
      for line in try Rollback.restore(version, settings) { Logging.say(line) }
      return 0
    } catch {
      Logging.say("\(error)")
      return 74
    }
  }

  // MARK: Running

  static func run(_ config: String?) async -> Int32 {
    signal(SIGPIPE, SIG_IGN)
    let journal = Logging.isJournal
    Logging.use(level: "notice", journal: journal, user: nil)
    guard let settings = load(config) else { return 78 }
    Logging.use(level: settings.logLevel.rawValue, journal: journal, user: nil)
    let log = Logger(subsystem: "Swirl", category: "Server")
    do {
      try FileManager.default.createDirectory(atPath: settings.data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o750])
      try FileManager.default.createDirectory(atPath: settings.cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o750])
      for user in settings.users {
        for (folder, mode) in [(user.data, 0o700), (user.cache, 0o700), (user.downloads, 0o750)] {
          try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        }
      }
    } catch {
      Logging.say("A folder of the settings can't be made: \(error.localizedDescription)")
      return 73
    }
    guard Lock.take(settings.data) else {
      Logging.say("Another swirl-server uses \(settings.data) already.")
      return 75
    }
    privateHome(settings.cache + "/server")
    let problems = SettingsCheck.problems(settings)
    guard problems.isEmpty else {
      Logging.say(SettingsProblems(file: config ?? Posix.environment["SWIRL_CONFIG"] ?? Defaults.configuration, problems: problems).description)
      return 78
    }
    var keys: [Int: Data] = [:]
    var remote: RemoteControl?
    do {
      let serverKey = try ServerKey.obtain(settings, mayAsk: true)
      if let key = serverKey {
        try ServerKey.verify(key, settings)
        for user in settings.users { keys[user.number] = try ServerKey.person(key, user) }
      } else if settings.keys == .none {
        log.notice("Passwords aren't saved: [keys] kind is none")
      }
      // Remote control's key is kept with the other secrets (RemoteKeyFile.swift). The web page shares its devices.
      if settings.remote.isEnabled || settings.web.isEnabled { remote = try RemoteControl(settings: settings, serverKey: serverKey) }
    } catch {
      Logging.say("\(error)")
      return 77
    }

    // Before the reaper, which would collect the guard's answer otherwise.
    let isolation = ToolIsolation.report(tools: settings.tools)
    log.notice("yt-dlp, FFmpeg and QuickJS run with: \(isolation, privacy: .public)")
    Reaper.start()
    let memory = MemoryShare.split(settings)
    var starts: [Int: Data] = [:]
    for user in settings.users {
      starts[user.number] = startMessage(user, settings, memory: memory[user.number], key: keys[user.number], journal: journal)
    }
    let supervisor = Supervisor(settings: settings, starts: starts, executable: Posix.executable(), environment: childEnvironment())

    let ended = AsyncStream<Void>.makeStream()
    let signals = DispatchQueue(label: "Swirl.signals")
    for each in [SIGTERM, SIGINT] {
      signal(each, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: each, queue: signals)
      // Sendable, so that the handler isn't the main actor's: it runs on the signals' queue.
      source.setEventHandler { @Sendable in
        Task {
          await supervisor.stop()
          ended.continuation.yield()
        }
      }
      source.resume()
      Signals.keep(source)
    }
    signal(SIGHUP, SIG_IGN)
    let reload = DispatchSource.makeSignalSource(signal: SIGHUP, queue: signals)
    reload.setEventHandler { @Sendable in Task { @MainActor in await Commands.reload(config, supervisor) } }
    reload.resume()
    Signals.keep(reload)

    let failures = await supervisor.start()
    // Told to stop while the engines started: that's an ordinary end.
    if await supervisor.isStopping {
      for await _ in ended.stream { break }
      return 0
    }
    for (number, problem) in failures.sorted(by: { $0.key < $1.key }) {
      log.error("The engine of user \(number, privacy: .public) didn't start: \(problem, privacy: .private)")
    }
    guard failures.count < settings.users.count else {
      Logging.say("No engine started.")
      await supervisor.stop()
      return 70
    }
    var listeners: [Listener] = []
    do {
      for address in settings.status {
        listeners.append(try Listener(address, limit: 16) { client, _ in StatusServer.serve(client, supervisor: supervisor) })
      }
      for address in settings.streaming {
        if !address.isLoopback { log.notice("Streaming listens beyond this computer, without encryption: only for the home network or a VPN") }
        listeners.append(try Listener(address, limit: 64) { client, peer in PlayServer.serve(client, peer: peer, supervisor: supervisor) })
      }
      // Transmission's and qBittorrent's interfaces, and the command line's socket (Compatibility+Server.swift).
      listeners += try CompatibilityServer.start(settings, supervisor: supervisor)
    } catch {
      Logging.say("\(error)")
      await supervisor.stop()
      return 71
    }
    if let remote {
      do {
        try await supervisor.attach(remote)
      } catch {
        Logging.say("Remote control or the web page can't listen: \(error)")
        for listener in listeners { listener.stop() }
        await supervisor.stop()
        return 71
      }
    }
    SystemNotify.send("READY=1\nSTATUS=Running for \(settings.users.count - failures.count) of \(settings.users.count) people")
    log.notice("Swirl Server \(Version.number, privacy: .public) runs for \(settings.users.count - failures.count, privacy: .public) people")

    // systemd's watchdog hears from the server only while it answers itself.
    let watchdog = SystemNotify.watchdogInterval.map { interval in
      Task {
        while !Task.isCancelled {
          try? await Task.sleep(for: interval)
          guard await !supervisor.isStopping else { return }
          SystemNotify.send("WATCHDOG=1")
        }
      }
    }
    for await _ in ended.stream { break }
    watchdog?.cancel()
    for listener in listeners { listener.stop() }
    return 0
  }

  /// SIGHUP: the settings file is read and checked again, and each person's changed settings apply now.
  static func reload(_ config: String?, _ supervisor: Supervisor) async {
    let log = Logger(subsystem: "Swirl", category: "Server")
    SystemNotify.send("RELOADING=1")
    defer { SystemNotify.send("READY=1") }
    guard let settings = load(config) else {
      log.error("The settings file has problems: nothing changed")
      return
    }
    let problems = SettingsCheck.problems(settings)
    guard problems.isEmpty else {
      Logging.say(SettingsProblems(file: config ?? Posix.environment["SWIRL_CONFIG"] ?? Defaults.configuration, problems: problems).description)
      log.error("The settings file has problems: nothing changed")
      return
    }
    await supervisor.reload(settings)
    log.notice("Read the settings file again")
  }

  /// What each engine starts with: Android's start options, its settings, its key and limits.
  static func startMessage(_ user: ServerSettings.User, _ settings: ServerSettings, memory: Int?, key: Data?, journal: Bool) -> Data {
    var options: [String: Any] = [
      "dataDir": user.data, "cacheDir": user.cache, "downloadDir": user.downloads, "language": user.language, "deviceClass": "server",
      "libraryDir": settings.tools ?? Defaults.tools,
    ]
    if let zone = settings.timeZone { options["timeZone"] = zone }
    if let strings = strings(user.language, settings) { options["strings"] = strings }
    var message: [String: Any] = [
      "type": "start", "user": user.number, "options": options, "settings": user.settings.json, "logLevel": settings.logLevel.rawValue,
      "journal": journal, "version": Version.number,
    ]
    if let memory { message["memory"] = memory }
    if let space = user.space { message["space"] = space }
    if let key { message["key"] = key.base64EncodedString() }
    return (try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
  }

  /// The engine's messages in a language, from the same catalog as the apps' (Android/app/src/main/assets/engine).
  static func strings(_ language: String, _ settings: ServerSettings) -> [String: String]? {
    guard language != "en" else { return nil }
    let folder = settings.strings ?? Defaults.strings
    for name in [language, String(language.prefix { $0 != "-" })] {
      let url = URL(filePath: folder + "/" + name + ".json")
      guard let data = try? Data(contentsOf: url), data.count < 8 << 20 else { continue }
      if let strings = try? JSONDecoder().decode([String: String].self, from: data) { return strings }
    }
    return nil
  }

  /// Only what the engines need of the environment: proxies of the system's would send traffic around Swirl's own rules.
  static func childEnvironment() -> [String] {
    let environment = Posix.environment
    var result = ["PATH=" + (environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"), "LANG=C.UTF-8"]
    for name in ["TZ", "SSL_CERT_FILE", "SSL_CERT_DIR", "JOURNAL_STREAM"] {
      if let value = environment[name] { result.append("\(name)=\(value)") }
    }
    return result
  }
}

/// One server for each data folder, so that two never open the same library.
enum Lock {
  nonisolated(unsafe) private static var descriptors: [Int32] = []

  @MainActor
  static func take(_ folder: String) -> Bool {
    let descriptor = open(folder + "/server.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return false }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      return false
    }
    descriptors.append(descriptor)
    return true
  }
}

/// The memory for what's on its way, shared between the people's engines: the file's amount, or a quarter of what the
/// server has left (its own limit, in a container or a service with one), at most 512 MB.
enum MemoryShare {
  static func split(_ settings: ServerSettings) -> [Int: Int] {
    let total = settings.memory ?? automatic()
    let own = settings.users.compactMap(\.memory).reduce(0, +)
    let shared = settings.users.filter { $0.memory == nil }
    let each = shared.isEmpty ? 0 : max((total - own) / shared.count, 32 << 20)
    return Dictionary(uniqueKeysWithValues: settings.users.map { ($0.number, $0.memory ?? each) })
  }

  static func automatic() -> Int {
    var available = MemoryBudget.availableMemory()
    if let folder = (try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8)).flatMap(MemoryPressureRule.cgroupFolder),
      let limit = (try? String(contentsOfFile: folder + "/memory.max", encoding: .utf8)).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
    {
      let used = (try? String(contentsOfFile: folder + "/memory.current", encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
      available = min(available, max(limit - used, 0))
    }
    return min(max(available / 4, 64 << 20), MemoryClass.server.ceiling)
  }
}
