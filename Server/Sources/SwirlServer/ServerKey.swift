import CloudStorage
import Foundation
import Glibc
import OSLog
import ServerCore

/// Where the key of the saved passwords comes from on a server (`[keys] kind`, Docs/SERVER.md "Saved passwords"), and the
/// check that it's the one they were saved with. Each person's engine gets a key of its own from it (`ServerKeys`).
enum ServerKey {
  struct Problem: Error, CustomStringConvertible {
    let description: String
  }

  /// What shows that a key is the one the saved passwords were locked with, kept beside the keys.
  struct Check: Codable {
    var kind: String
    var check: Data
  }

  private static let log = Logger(subsystem: "Swirl", category: "Keys")

  /// The server's key, or nil without one (`none`). Asks for the password when that's the kind, if `mayAsk`.
  static func obtain(_ settings: ServerSettings, mayAsk: Bool) throws -> Data? {
    switch settings.keys {
    case .none: return nil
    case .file:
      let path = settings.keyFile
      // The usual file is made at the first start; one that the settings name has to be there.
      if path == settings.keyFolder + "/vault.key", access(path, F_OK) != 0 {
        do { try KeyFile.make(path) } catch { throw Problem(description: "\(path): \(error)") }
        log.notice("Made a new key file for the saved passwords")
      }
      return try ServerKeys.serverKey(fromFile: Data(read(path)))
    case .system:
      guard let folder = Posix.environment["CREDENTIALS_DIRECTORY"] else {
        throw Problem(
          description: "kind = \"system\" takes the key from systemd's credentials, which this service has none of: add "
            + "LoadCredentialEncrypted=\(settings.credential) to it (Docs/SERVER.md, \"Saved passwords\").")
      }
      return try ServerKeys.serverKey(fromFile: Data(read(folder + "/" + settings.credential)))
    case .password:
      guard mayAsk else { return nil }
      return try password(settings)
    }
  }

  private static func read(_ path: String) throws -> [UInt8] {
    do { return try KeyFile.read(path) } catch let problem as KeyFileProblem { throw Problem(description: "\(path): \(problem)") }
  }

  private static func password(_ settings: ServerSettings) throws -> Data {
    let recipeURL = URL(filePath: settings.keyFolder + "/password.json")
    let checkURL = URL(filePath: settings.keyFolder + "/check.json")
    if let data = try? Data(contentsOf: recipeURL), data.count < 4096 {
      guard let recipe = try? JSONDecoder().decode(ServerKeys.PasswordRecipe.self, from: data), recipe.isReasonable else {
        throw Problem(description: "\(recipeURL.path) is damaged.")
      }
      let check = (try? Data(contentsOf: checkURL)).flatMap { try? JSONDecoder().decode(Check.self, from: $0) }
      for attempt in 1...3 {
        let text = try AskPassword.ask("Password for Swirl's saved passwords: ")
        let key = try ServerKeys.serverKey(password: text, recipe: recipe)
        guard let check, !ServerKeys.isCheck(check.check, for: key) else { return key }
        if attempt < 3 { Logging.say("That's not the password.") }
      }
      throw Problem(description: "That's not the password of the saved passwords.")
    }
    // The first start with a password: it's asked twice, so that a typing mistake doesn't lock everything away.
    let first = try AskPassword.ask("A new password for Swirl's saved passwords: ")
    guard first.count >= 12 else { throw Problem(description: "The password needs at least 12 characters.") }
    guard try AskPassword.ask("The same password again: ") == first else { throw Problem(description: "The two passwords aren't the same.") }
    let recipe = ServerKeys.PasswordRecipe.new()
    let key = try ServerKeys.serverKey(password: first, recipe: recipe)
    try FileManager.default.createDirectory(atPath: settings.keyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(recipe).write(to: recipeURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recipeURL.path)
    return key
  }

  /// Refuses a key that isn't the one the saved passwords were locked with, rather than putting them aside unread. The first
  /// key that's used is written down, as a check that tells nothing about it.
  static func verify(_ key: Data, _ settings: ServerSettings, writing: Bool = true) throws {
    let url = URL(filePath: settings.keyFolder + "/check.json")
    if let data = try? Data(contentsOf: url), data.count < 4096 {
      guard let check = try? JSONDecoder().decode(Check.self, from: data) else { throw Problem(description: "\(url.path) is damaged.") }
      guard ServerKeys.isCheck(check.check, for: key) else {
        throw Problem(
          description: "The saved passwords were locked with another key (kind \"\(check.kind)\"). Use that one again, or delete \(url.path) "
            + "to start without them: they're put aside, not deleted.")
      }
      return
    }
    guard writing else { return }
    try FileManager.default.createDirectory(atPath: settings.keyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try JSONEncoder().encode(Check(kind: settings.keys.rawValue, check: ServerKeys.check(for: key))).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  /// A person's key: the server's, with a random salt of theirs that stays in their data folder.
  static func person(_ key: Data, _ user: ServerSettings.User) throws -> Data {
    let url = URL(filePath: user.data + "/Vault Salt")
    var salt = (try? Data(contentsOf: url)) ?? Data()
    if salt.count != 32 {
      var generator = SystemRandomNumberGenerator()
      salt = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
      try FileManager.default.createDirectory(atPath: user.data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try salt.write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    return ServerKeys.personKey(from: key, salt: salt)
  }
}

/// Asks the owner for a password: in the terminal without showing it, or else through systemd's agents
/// (`systemd-tty-ask-password-agent`, or the console while the computer starts).
enum AskPassword {
  static func ask(_ prompt: String) throws -> String {
    if isatty(0) == 1 { return terminal(prompt) }
    for tool in ["/usr/bin/systemd-ask-password", "/bin/systemd-ask-password"] where access(tool, X_OK) == 0 {
      return try agent(tool, prompt)
    }
    throw ServerKey.Problem(
      description: "There's nobody to ask for the password: start swirl-server in a terminal, or use kind = \"file\" or \"system\" (Docs/SERVER.md).")
  }

  private static func terminal(_ prompt: String) -> String {
    Logging.say(prompt.trimmingCharacters(in: .whitespaces))
    var original = termios()
    let canHide = tcgetattr(0, &original) == 0
    if canHide {
      var hidden = original
      hidden.c_lflag &= ~tcflag_t(ECHO)
      tcsetattr(0, TCSANOW, &hidden)
    }
    defer {
      if canHide { tcsetattr(0, TCSANOW, &original) }
    }
    var bytes: [UInt8] = []
    while bytes.count < 1024, let data = Posix.read(0, limit: 1), let byte = data.first, byte != UInt8(ascii: "\n") { bytes.append(byte) }
    return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
  }

  private static func agent(_ tool: String, _ prompt: String) throws -> String {
    let output = try Posix.pipe()
    let null = open("/dev/null", O_RDWR | O_CLOEXEC)
    defer { if null >= 0 { close(null) } }
    let pid = try Posix.spawn(
      tool, ["--id=swirl-server", "--timeout=0", prompt], environment: ["PATH=/usr/bin:/bin"],
      descriptors: [(0, null), (1, output.write), (2, 2)])
    close(output.write)
    let status = Box<Int32>()
    Reaper.watch(pid) { status.set($0) }
    var bytes = Data()
    while bytes.count < 4096, let data = Posix.read(output.read) { bytes.append(data) }
    close(output.read)
    // The password is asked for before the server's reaper runs, so the agent is collected here.
    for _ in 0..<50 where status.value == nil {
      Reaper.collect()
      if status.value == nil { usleep(100_000) }
    }
    guard let code = status.value.map(Reaper.code), code == 0 else { throw ServerKey.Problem(description: "Nobody gave the password.") }
    return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
  }
}
