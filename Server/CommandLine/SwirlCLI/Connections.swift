#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RemoteKit
import ServerCore

/// `swirl connections`: the server's cloud connections. It lists them, adds, changes, tests and removes them with the
/// bridge's `cloud.connect` and `cloud.remove`, as the apps' forms do (RemoteKit's ConnectionForm.swift). Secrets never come as
/// arguments, which everyone on the computer sees while the command runs and the shell keeps in its history: they're asked for
/// in the terminal without being shown, or read from standard input, one line each. Who may is the server's usual rule: its
/// socket's permissions on the server itself, and the right to manage it from a paired computer.
public struct ConnectionCommand: Sendable, Equatable {
  public enum Action: Sendable, Equatable {
    case list
    /// A new connection to a service, by the bridge's name for it.
    case add(provider: String)
    case change(String)
    /// Checks a connection with what's saved, by really saving a small file there.
    case test(String)
    case remove(String)
  }

  public var action: Action
  /// A new name, for one that's added or changed.
  public var name: String?
  /// The fields given as options, by `CloudField`'s names. Never a secret: those are asked for (`asks`).
  public var values: [String: String] = [:]
  /// A file with an SFTP connection's private key, which is read here.
  public var privateKeyFile: String?
  /// The secrets to ask for besides those that a new connection needs: "password", "secretKey".
  public var asks: Set<String> = []
  /// The fingerprint of the SFTP server's key that the person compared before.
  public var trust: String?
  /// Secrets come from standard input, one line each, instead of the terminal.
  public var fromInput = false

  public init(action: Action) { self.action = action }

  /// The services, by the bridge's names (`CloudProvider`), with their fields in the order the apps ask for them.
  static let providers: [String: (title: String, fields: [String])] = [
    "backblaze": ("Backblaze B2", ["keyID", "secretKey", "bucket"]),
    "r2": ("Cloudflare R2", ["accountID", "keyID", "secretKey", "bucket"]),
    "s3": ("Amazon S3", ["keyID", "secretKey", "region", "bucket"]),
    "gcs": ("Google Cloud Storage", ["keyID", "secretKey", "bucket"]),
    "azure": ("Azure Blob Storage", ["accountName", "secretKey", "bucket"]),
    "sftp": ("SFTP", ["host", "port", "username", "password", "privateKey"]),
    "ftp": ("FTP", ["host", "port", "security", "username", "password"]),
    "smb": ("SMB", ["host", "port", "share", "folder", "security", "username", "password", "domain"]),
    "webdav": ("WebDAV", ["host", "username", "password"]),
  ]
  static let aliases = ["b2": "backblaze", "cloudflare": "r2", "google": "gcs", "nextcloud": "webdav"]
  static let securities = ["ftp": ["explicitTLS", "implicitTLS", "none"], "smb": ["automatic", "encrypted", "guest"]]

  /// The options for fields that aren't secret, with the field each one fills.
  static let fieldOptions = [
    "key-id": "keyID", "account-id": "accountID", "account-name": "accountName", "region": "region", "bucket": "bucket", "container": "bucket",
    "host": "host", "port": "port", "security": "security", "username": "username", "share": "share", "folder": "folder", "domain": "domain",
  ]
  /// The options of its own that have a value, and the flags that ask for a secret.
  public static let valued: Set<String> = Set(fieldOptions.keys).union(["name", "private-key", "trust"])
  public static let flags: Set<String> = ["password", "secret"]

  static func title(_ provider: String) -> String { providers[provider]?.title ?? provider }

  static func parse(_ rest: [String], options: [String: String], flags: Set<String>) throws(UsageError) -> ConnectionCommand {
    let usage = "swirl connections [list | add <service> | change <connection> | test <connection> | remove <connection>]"
    let action = rest.first ?? "list"
    var command: ConnectionCommand
    var provider: String?
    switch action {
    case "list":
      guard rest.count == 1 || rest.isEmpty else { throw UsageError("swirl connections list takes no \(rest[1].prefix(40)).", topic: "connections") }
      return ConnectionCommand(action: .list)
    case "add":
      // Anything more would be a secret typed where everyone sees it.
      guard rest.count == 2 else {
        throw UsageError("swirl connections add <service> [--name …] [--host …] …. Passwords and keys are asked for, never given here.", topic: "connections")
      }
      let given = rest[1].lowercased()
      let name = aliases[given] ?? given
      guard providers[name] != nil else {
        throw UsageError("The services are \(providers.keys.sorted().joined(separator: ", ")).", topic: "connections")
      }
      provider = name
      command = ConnectionCommand(action: .add(provider: name))
    case "change", "test", "remove":
      guard rest.count == 2 else {
        throw UsageError("swirl connections \(action) <connection>. Passwords and keys are asked for, never given here.", topic: "connections")
      }
      command = ConnectionCommand(action: action == "change" ? .change(rest[1]) : action == "test" ? .test(rest[1]) : .remove(rest[1]))
    default:
      throw UsageError(usage, topic: "connections")
    }
    let fields = options.compactMap { key, value in fieldOptions[key].map { ($0, value) } }
    let ownOptions = options.keys.filter { valued.contains($0) }
    if action == "test" || action == "remove" {
      // A test tries what's saved; only a server key that changed may be trusted on the way.
      let allowed: Set<String> = action == "test" ? ["trust"] : []
      guard ownOptions.allSatisfy(allowed.contains), flags.isDisjoint(with: Self.flags) else {
        throw UsageError("swirl connections \(action) takes no fields or secrets: change the connection for that.", topic: "connections")
      }
    }
    for (field, value) in fields {
      if let provider {
        guard providers[provider]?.fields.contains(field) == true else { throw UsageError("\(title(provider)) has no \(field).", topic: "connections") }
      }
      command.values[field] = value
    }
    if let security = command.values["security"] {
      let known = securities[provider ?? ""] ?? securities.values.flatMap { $0 }
      guard let exact = known.first(where: { $0.lowercased() == security.lowercased() }) else {
        throw UsageError("--security is one of \(known.joined(separator: ", ")).", topic: "connections")
      }
      command.values["security"] = exact
    }
    if let port = command.values["port"], !port.isEmpty {
      guard let number = Int(port), (1...65_535).contains(number) else { throw UsageError("--port is a number from 1 to 65535.", topic: "connections") }
    }
    // An address such as https://anna:secret@… has its password where everyone sees it.
    if let host = command.values["host"], Redaction.withoutPassword(host) != host {
      throw UsageError("Give the user name with --username, and leave the password out of the address: it's asked for.", topic: "connections")
    }
    command.name = options["name"]
    command.privateKeyFile = options["private-key"]
    if command.privateKeyFile != nil, let provider, provider != "sftp" { throw UsageError("Only SFTP signs in with a private key.", topic: "connections") }
    command.trust = options["trust"]
    if flags.contains("password") { command.asks.insert("password") }
    if flags.contains("secret") { command.asks.insert("secretKey") }
    if let provider {
      for secret in command.asks where providers[provider]?.fields.contains(secret) != true {
        throw UsageError("\(title(provider)) has no \(secret == "password" ? "password" : "secret key").", topic: "connections")
      }
    }
    command.fromInput = flags.contains("stdin")
    return command
  }

  static let help = """
    Usage: swirl connections [list]
           swirl connections add <service> [--name <name>] [fields] [--private-key <file>] [--password] [--trust <fingerprint>] [--stdin]
           swirl connections change <connection> [--name <name>] [fields] [--private-key <file>] [--password] [--secret] [--stdin]
           swirl connections test <connection> [--trust <fingerprint>]
           swirl connections remove <connection>

    The server's cloud connections, as the apps show them. A connection is its name or the start of its id. The server keeps
    a connection only once it could really save a small file there, as the apps do, and keeps its passwords and keys in its
    own encrypted store; they never come back.

    Services: s3, backblaze (b2), r2, gcs, azure, sftp, ftp, webdav, smb.
    Fields:   --key-id, --account-id, --account-name, --region, --bucket (--container for Azure), --host (WebDAV's whole
              address), --port, --security (FTP: explicitTLS, implicitTLS, none; SMB: automatic, encrypted, guest),
              --username, --share, --folder (inside SMB's share), --domain

    Passwords and secret keys are never arguments, which anyone on this computer can see while the command runs: add asks for
    those its service needs, without showing them, and change asks for --password and --secret. --stdin reads them from
    standard input instead, one line each, in the order they're asked for. An SFTP key is read from its file here; with
    --password, the password is the key's passphrase. A key in this computer's or a phone's secure hardware can't sign in for
    the server.

    An SFTP server that's new, or whose key changed, shows its key's fingerprint first, and nothing else is sent. Compare it
    with the one its owner gives you: in a terminal, type yes or paste theirs; otherwise run the command again with --trust.
    On the server itself this needs its user or group, as every swirl command there does; with --server, the right to
    manage it.
    """
}

/// One of the server's connections as `cloud.accounts` lists it: never with anything that signs in.
struct ListedConnection: Sendable, Equatable {
  var id: UUID
  var provider: String
  var name: String
  /// Its bucket or server, as the apps show it.
  var place: String
  /// Why it can only be removed: a service Swirl no longer works with.
  var retired: String?
  var isEncrypted: Bool

  /// The server's list. What isn't a connection is left out, and what's shown loses every control character and the escape
  /// sequence it starts, which a terminal would follow as a command (TerminalText).
  static func read(_ list: JSONValue) -> [ListedConnection] {
    (list.arrayValue ?? []).prefix(1_000).compactMap { item in
      guard let id = item["id"]?.stringValue.flatMap(UUID.init(uuidString:)), let provider = item["provider"]?.stringValue else { return nil }
      let shown = item["shown"]
      return ListedConnection(
        id: id, provider: clean(provider, 32), name: clean(item["name"]?.stringValue ?? "", 200),
        place: clean(shown?["bucket"]?.stringValue ?? shown?["host"]?.stringValue ?? "", 200), retired: item["retired"]?.stringValue.map { clean($0, 300) },
        isEncrypted: item["encryption"]?.objectValue != nil)
    }
  }

  static func clean(_ text: String, _ limit: Int) -> String { String(TerminalText.clean(text).prefix(limit)) }

  /// By its whole name, or the start of its id: at least four characters.
  static func find(_ given: String, in connections: [ListedConnection]) throws(Failure) -> ListedConnection {
    let lower = given.lowercased()
    let byName = connections.filter { $0.name.lowercased() == lower }
    if byName.count == 1 { return byName[0] }
    let byID = lower.count >= 4 ? connections.filter { $0.id.uuidString.lowercased().hasPrefix(lower) } : []
    if byID.count == 1 { return byID[0] }
    if byName.count + byID.count > 1 { throw .usage("Several connections could be \(given): give the start of the id (swirl connections).") }
    throw .refused("There's no connection \(given). swirl connections lists them.")
  }

  static func table(_ connections: [ListedConnection]) -> String {
    guard !connections.isEmpty else { return "No cloud connections. swirl connections add <service> adds one." }
    let rows = connections.map { connection in
      [
        String(connection.id.uuidString.lowercased().prefix(8)), ConnectionCommand.title(connection.provider), connection.isEncrypted ? "yes" : "",
        connection.retired ?? connection.place, connection.name,
      ]
    }
    return Format.table(["ID", "Service", "Encrypted", "Where", "Name"], rows, width: SwirlCommandLine.width)
  }
}

/// Reads secrets: in the terminal without showing them, or a line of standard input.
struct SecretReader {
  var isTerminal: Bool
  var line: () -> String?
  var hidden: (String) -> String

  static var standard: SecretReader {
    SecretReader(isTerminal: isatty(0) == 1, line: { readLine(strippingNewline: true) }, hidden: { SwirlCommandLine.hidden($0) })
  }
}

extension ConnectionCommand {
  /// The secrets to ask for, in this order: those a new connection of this service needs, and those the person asked to
  /// replace. An SFTP connection that signs in with a key needs no password, and an SMB guest none at all.
  func secretsToAsk(for provider: String, isNew: Bool) -> [String] {
    var wanted = asks
    if isNew {
      switch provider {
      case "sftp": if privateKeyFile == nil { wanted.insert("password") }
      case "smb": if values["security"] != "guest" { wanted.insert("password") }
      case "ftp", "webdav": wanted.insert("password")
      default: wanted.insert("secretKey")
      }
    }
    return ["secretKey", "password"].filter(wanted.contains)
  }

  /// What a connection's secret is called when it's asked for.
  static func prompt(_ secret: String, provider: String, withKey: Bool) -> String {
    switch (secret, provider) {
    case ("secretKey", "backblaze"): "Application key: "
    case ("secretKey", "azure"): "Access key: "
    case ("secretKey", "gcs"): "Secret: "
    case ("secretKey", _): "Secret access key: "
    case ("password", "sftp") where withKey: "Passphrase of the key (empty for none): "
    case ("password", "smb"): "Password (empty for none): "
    default: "Password: "
    }
  }

  /// Reads the secrets into the form's fields: never from the arguments.
  func readSecrets(into values: inout [String: String], provider: String, isNew: Bool, reader: SecretReader = .standard) throws(Failure) {
    if let privateKeyFile { values["privateKey"] = try Self.privateKey(at: privateKeyFile) }
    for secret in secretsToAsk(for: provider, isNew: isNew) {
      let prompt = Self.prompt(secret, provider: provider, withKey: privateKeyFile != nil)
      let text: String
      if fromInput || !reader.isTerminal {
        guard let line = reader.line() else { throw .input("Standard input ended before every secret was there.") }
        text = line
      } else {
        text = reader.hidden(prompt)
      }
      // A passphrase and an SMB password may be empty; nothing else may.
      let mayBeEmpty = secret == "password" && (provider == "smb" || (provider == "sftp" && privateKeyFile != nil))
      guard mayBeEmpty || !text.isEmpty else { throw .input("The \(secret == "password" ? "password" : "secret key") can't be empty.") }
      values[secret] = text
    }
  }

  /// A private key from its file, at most 64 KB, with its first and last lines.
  static func privateKey(at path: String) throws(Failure) -> String {
    guard let handle = FileHandle(forReadingAtPath: path) else { throw .input("\(path) can't be read.") }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: (64 << 10) + 1), data.count <= 64 << 10, let text = String(data: data, encoding: .utf8), text.contains("PRIVATE KEY")
    else { throw .input("\(path) isn't a private key. Give the file with the whole key, including its first and last lines.") }
    return text
  }
}

extension SwirlCommandLine {
  static func connections(_ command: ConnectionCommand, on connection: any ServerConnection, _ invocation: Invocation) async throws(Failure) {
    let list = try await connection.call("cloud.accounts", [:])
    let connections = ListedConnection.read(list)
    switch command.action {
    case .list:
      show(ListedConnection.table(connections), json: list, invocation)
    case .add(let provider):
      var form = RemoteConnectionForm(id: UUID(), provider: provider, name: command.name ?? ConnectionCommand.title(provider), values: command.values)
      try command.readSecrets(into: &form.values, provider: provider, isNew: true)
      try await saveConnection(form, command, on: connection, invocation, done: "Added")
    case .change(let given), .test(let given):
      let found = try ListedConnection.find(given, in: connections)
      // One of a service Swirl no longer works with can only be removed.
      if let retired = found.retired { throw .refused(retired) }
      guard let fields = ConnectionCommand.providers[found.provider]?.fields else { throw .refused("This version of swirl doesn't know \(found.provider) connections.") }
      var form = RemoteConnectionForm(id: found.id, provider: found.provider, name: command.name ?? found.name)
      if case .change = command.action {
        for (field, value) in command.values {
          guard fields.contains(field) else { throw .usage("\(ConnectionCommand.title(found.provider)) has no \(field).") }
          form.values[field] = value
        }
        if command.privateKeyFile != nil, found.provider != "sftp" { throw .usage("Only SFTP signs in with a private key.") }
        for secret in command.asks where !fields.contains(secret) { throw .usage("\(ConnectionCommand.title(found.provider)) has no \(secret).") }
        try command.readSecrets(into: &form.values, provider: found.provider, isNew: false)
      }
      try await saveConnection(form, command, on: connection, invocation, done: command.action == .test(given) ? "It works" : "Changed")
    case .remove(let given):
      let found = try ListedConnection.find(given, in: connections)
      _ = try await connection.call("cloud.remove", ["id": .string(found.id.uuidString)])
      show("Removed \(found.name). Its files stay where they are.", json: ["removed": .string(found.id.uuidString)], invocation)
    }
  }

  /// Sends the form, and asks about an SFTP server's key when the server names one that nobody said yes to.
  static func saveConnection(
    _ form: RemoteConnectionForm, _ command: ConnectionCommand, on connection: any ServerConnection, _ invocation: Invocation, done: String
  ) async throws(Failure) {
    var form = form
    form.trusts = command.trust
    // What the server would refuse is said here, before anything leaves this computer.
    do throws(RemoteError) { try RemoteConnectionForm.check(form.arguments) } catch { throw .input(error.localizedDescription) }
    while true {
      do throws(Failure) {
        let answer = try await connection.call("cloud.connect", form.arguments)
        var text = "\(done): \(ListedConnection.clean(form.name, 200))."
        if answer["canDelete"]?.boolValue == false {
          text += "\nThese credentials can’t delete files, so Swirl can’t either. A small test file is still in your storage."
        }
        return show(text, json: answer, invocation)
      } catch {
        guard form.trusts == nil, let fingerprint = RemoteConnectionForm.fingerprint(code: error.reason, detail: error.detail) else { throw error }
        form.trusts = try confirmKey(error.description, fingerprint: fingerprint, fromInput: command.fromInput)
      }
    }
  }

  /// Asks in the terminal whether it's the server's key: yes, or the fingerprint the person was given, which the server
  /// compares with all of its keys.
  static func confirmKey(_ message: String, fingerprint: String, fromInput: Bool, reader: SecretReader = .standard) throws(Failure) -> String {
    // Without a terminal there's nobody to ask, and standard input has the secrets.
    guard !fromInput, reader.isTerminal else {
      throw .refused("\(message)\nIf it’s your server’s key, run the command again with --trust \(fingerprint).")
    }
    say(message)
    FileHandle.standardError.write(Data("Type yes if it’s your server’s key, or paste the fingerprint its owner gave you: ".utf8))
    let answer = (reader.line() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !answer.isEmpty, answer.lowercased() != "no" else { throw .refused("Nothing was sent to the server.") }
    return answer.lowercased() == "yes" ? fingerprint : answer
  }
}
