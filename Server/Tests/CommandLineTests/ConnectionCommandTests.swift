import Foundation
import RemoteKit
import Testing

@testable import SwirlCLI

/// `swirl connections`: its words, the secrets it asks for and never takes from the arguments, the server's key, and what
/// it shows of the server's list.
@Suite("The command line's cloud connections", .timeLimit(.minutes(1)))
struct ConnectionCommandTests {
  private func parsed(_ arguments: [String]) throws -> ConnectionCommand {
    guard case .connections(let command) = try Invocation.parse(arguments).command else { throw UsageError("Not swirl connections.") }
    return command
  }

  /// A reader that only has these lines, as standard input would, and records whether the terminal was asked.
  private final class Lines: @unchecked Sendable {
    var lines: [String]
    var prompts: [String] = []
    init(_ lines: [String]) { self.lines = lines }

    func reader(isTerminal: Bool, typed: String = "") -> SecretReader {
      SecretReader(
        isTerminal: isTerminal, line: { self.lines.isEmpty ? nil : self.lines.removeFirst() },
        hidden: { prompt in
          self.prompts.append(prompt)
          return typed
        })
    }
  }

  @Test func readsTheActionsAndTheFields() throws {
    #expect(try parsed(["connections"]) == ConnectionCommand(action: .list))
    #expect(try parsed(["connection", "list", "--json"]) == ConnectionCommand(action: .list))
    let add = try parsed([
      "connections", "add", "sftp", "--name", "NAS", "--host", "nas.local", "--port", "2222", "--username", "anna", "--private-key", "/home/anna/.ssh/id_ed25519",
      "--password", "--trust", "SHA256:abc",
    ])
    #expect(add.action == .add(provider: "sftp"))
    #expect(add.name == "NAS")
    #expect(add.values == ["host": "nas.local", "port": "2222", "username": "anna"])
    #expect(add.privateKeyFile == "/home/anna/.ssh/id_ed25519")
    #expect(add.asks == ["password"])
    #expect(add.trust == "SHA256:abc")
    // Another name for a service, Azure's container, and a security in any case.
    #expect(try parsed(["connections", "add", "b2", "--key-id", "k", "--bucket", "films"]).action == .add(provider: "backblaze"))
    #expect(try parsed(["connections", "add", "azure", "--account-name", "anna", "--container", "films"]).values == ["accountName": "anna", "bucket": "films"])
    #expect(try parsed(["connections", "add", "smb", "--host", "nas", "--share", "Media", "--security", "GUEST"]).values["security"] == "guest")
    #expect(try parsed(["connections", "change", "NAS", "--username", "bob", "--password", "--stdin"]).fromInput)
    #expect(try parsed(["connections", "test", "nas", "--trust", "SHA256:new"]).action == .test("nas"))
    #expect(try parsed(["connections", "remove", "8c1f"]).action == .remove("8c1f"))
    #expect(Invocation.commands.contains("connections"))
    #expect(Help.text(for: "connections") != Help.overview)
  }

  @Test func refusesWhatDoesntFit() {
    for arguments in [
      ["connections", "add"],
      ["connections", "add", "dropbox"],
      ["connections", "add", "s3", "--host", "nas.local"],
      ["connections", "add", "ftp", "--security", "sometimes"],
      ["connections", "add", "sftp", "--port", "70000"],
      ["connections", "add", "s3", "--private-key", "/tmp/key"],
      ["connections", "add", "s3", "--password"],
      ["connections", "test", "NAS", "--host", "other"],
      ["connections", "test", "NAS", "--password"],
      ["connections", "remove", "NAS", "--trust", "SHA256:x"],
      ["connections", "rename", "NAS"],
    ] {
      #expect(throws: UsageError.self, "\(arguments)") { try Invocation.parse(arguments) }
    }
  }

  @Test func neverTakesASecretFromTheArguments() throws {
    // A value after a flag that asks for a secret is a word too many, a secret as an option's value is refused, and an option
    // for a secret doesn't exist.
    for arguments in [
      ["connections", "add", "s3", "--secret", "wJalrXUtnFEMI"],
      ["connections", "add", "sftp", "--password", "hunter2", "--host", "nas"],
      ["connections", "add", "sftp", "--password=hunter2"],
      ["connections", "add", "s3", "--secret=wJalrXUtnFEMI"],
      ["connections", "add", "s3", "--secret-key", "wJalrXUtnFEMI"],
      ["connections", "add", "s3", "--secretKey", "wJalrXUtnFEMI"],
      ["connections", "add", "ftp", "--pass", "hunter2"],
      ["connections", "add", "sftp", "--private-key-text", "-----BEGIN"],
      ["connections", "change", "NAS", "hunter2"],
      ["connections", "add", "webdav", "https://anna:hunter2@cloud.example.org"],
      ["connections", "add", "webdav", "--host", "https://anna:hunter2@cloud.example.org"],
    ] {
      #expect(throws: UsageError.self, "\(arguments)") { try Invocation.parse(arguments) }
    }
    // The fields that options fill are never secrets, whatever is given.
    #expect(Set(ConnectionCommand.fieldOptions.values).isDisjoint(with: ["secretKey", "password", "privateKey"]))
    let every = ConnectionCommand.fieldOptions.keys.filter { $0 != "port" && $0 != "security" }.flatMap { ["--\($0)", "x"] }
    let command = try parsed(["connections", "change", "NAS"] + every + ["--password", "--secret"])
    #expect(Set(command.values.keys).isDisjoint(with: ["secretKey", "password", "privateKey"]))
    #expect(command.values["host"] == "x" && command.values["username"] == "x")
    // A user name in an address is fine.
    let address = "https://cloud.example.org/remote.php/dav/files/anna@example.org/"
    #expect(try parsed(["connections", "add", "webdav", "--host", address]).values["host"] == address)
  }

  @Test func asksForTheSecretsItsServiceNeeds() throws {
    #expect(try parsed(["connections", "add", "s3"]).secretsToAsk(for: "s3", isNew: true) == ["secretKey"])
    #expect(try parsed(["connections", "add", "webdav"]).secretsToAsk(for: "webdav", isNew: true) == ["password"])
    #expect(try parsed(["connections", "add", "sftp"]).secretsToAsk(for: "sftp", isNew: true) == ["password"])
    // A key needs no password, unless it has a passphrase, and a guest none at all.
    #expect(try parsed(["connections", "add", "sftp", "--private-key", "/k"]).secretsToAsk(for: "sftp", isNew: true) == [])
    #expect(try parsed(["connections", "add", "sftp", "--private-key", "/k", "--password"]).secretsToAsk(for: "sftp", isNew: true) == ["password"])
    #expect(try parsed(["connections", "add", "smb", "--security", "guest"]).secretsToAsk(for: "smb", isNew: true) == [])
    // A change keeps what's saved, unless it's asked to replace it.
    #expect(try parsed(["connections", "change", "x"]).secretsToAsk(for: "s3", isNew: false) == [])
    #expect(try parsed(["connections", "change", "x", "--password", "--secret"]).secretsToAsk(for: "s3", isNew: false) == ["secretKey", "password"])
  }

  @Test func readsSecretsFromStandardInputOrTheTerminal() throws {
    let input = Lines(["wJalrXUtnFEMI/K7MDENG"])
    var values: [String: String] = [:]
    let s3 = try parsed(["connections", "add", "s3", "--key-id", "AKIA", "--bucket", "films", "--stdin"])
    try s3.readSecrets(into: &values, provider: "s3", isNew: true, reader: input.reader(isTerminal: true))
    #expect(values["secretKey"] == "wJalrXUtnFEMI/K7MDENG")
    // --stdin reads standard input even in a terminal, and asks nothing there.
    #expect(input.prompts.isEmpty)

    let terminal = Lines([])
    var ftp: [String: String] = [:]
    let command = try parsed(["connections", "add", "ftp", "--host", "ftp.example.org", "--username", "anna"])
    try command.readSecrets(into: &ftp, provider: "ftp", isNew: true, reader: terminal.reader(isTerminal: true, typed: "hunter2"))
    #expect(ftp["password"] == "hunter2")
    #expect(terminal.prompts == ["Password: "])
    // Standard input that ends, and nothing typed where something is needed, stop it.
    #expect(throws: Failure.self) {
      var none: [String: String] = [:]
      try s3.readSecrets(into: &none, provider: "s3", isNew: true, reader: Lines([]).reader(isTerminal: false))
    }
    #expect(throws: Failure.self) {
      var none: [String: String] = [:]
      try command.readSecrets(into: &none, provider: "ftp", isNew: true, reader: Lines([]).reader(isTerminal: true, typed: ""))
    }
    // An SMB password may be empty.
    var smb: [String: String] = [:]
    try parsed(["connections", "add", "smb", "--host", "nas", "--share", "Media"]).readSecrets(into: &smb, provider: "smb", isNew: true, reader: Lines([""]).reader(isTerminal: false))
    #expect(smb["password"] == "")
  }

  @Test func readsAPrivateKeyOnlyFromItsFile() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "swirl-keys-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = folder.appending(path: "id_ed25519"), other = folder.appending(path: "notes.txt"), large = folder.appending(path: "large")
    try Data("-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blbg==\n-----END OPENSSH PRIVATE KEY-----\n".utf8).write(to: key)
    try Data("not a key".utf8).write(to: other)
    try Data(("-----BEGIN OPENSSH PRIVATE KEY-----\n" + String(repeating: "A", count: 70_000)).utf8).write(to: large)
    #expect(try ConnectionCommand.privateKey(at: key.path).contains("PRIVATE KEY"))
    for path in [other.path, large.path, folder.appending(path: "missing").path] {
      #expect(throws: Failure.self, "\(path)") { try ConnectionCommand.privateKey(at: path) }
    }
    var values: [String: String] = [:]
    try parsed(["connections", "add", "sftp", "--host", "nas", "--username", "anna", "--private-key", key.path]).readSecrets(
      into: &values, provider: "sftp", isNew: true, reader: Lines([]).reader(isTerminal: false))
    #expect(values["privateKey"]?.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n") == true)
    #expect(values["password"] == nil)
  }

  @Test func asksAboutTheServersKeyOnlyInATerminal() throws {
    let fingerprint = "SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg"
    do throws(Failure) {
      _ = try SwirlCommandLine.confirmKey("You’re connecting to “nas” for the first time.", fingerprint: fingerprint, fromInput: false, reader: Lines([]).reader(isTerminal: false))
      Issue.record("Trusted a key without asking")
    } catch {
      #expect(error.description.contains("--trust \(fingerprint)"))
    }
    #expect(throws: Failure.self) { try SwirlCommandLine.confirmKey("…", fingerprint: fingerprint, fromInput: true, reader: Lines(["yes"]).reader(isTerminal: true)) }
    #expect(try SwirlCommandLine.confirmKey("…", fingerprint: fingerprint, fromInput: false, reader: Lines(["yes"]).reader(isTerminal: true)) == fingerprint)
    #expect(try SwirlCommandLine.confirmKey("…", fingerprint: fingerprint, fromInput: false, reader: Lines([" SHA256:theirs "]).reader(isTerminal: true)) == "SHA256:theirs")
    for answer in ["no", ""] {
      #expect(throws: Failure.self) { try SwirlCommandLine.confirmKey("…", fingerprint: fingerprint, fromInput: false, reader: Lines([answer]).reader(isTerminal: true)) }
    }
    // The fingerprint comes with the server's error, from its socket and through remote control alike.
    let local = Failure(answer: ["message": "First time.", "code": "unknownServer", "detail": .string(fingerprint)])
    #expect(RemoteConnectionForm.fingerprint(code: local.reason, detail: local.detail) == fingerprint)
    let paired = Failure(RemoteError.failed(RemoteFailure(code: "serverKeyChanged", message: "Changed.", detail: fingerprint)))
    #expect(RemoteConnectionForm.fingerprint(code: paired.reason, detail: paired.detail) == fingerprint)
    #expect(paired.code == 1)
  }

  @Test func showsTheServersListWithoutItsControls() throws {
    let nas = UUID(), old = UUID(), films = UUID()
    let list: JSONValue = [
      ["id": .string(nas.uuidString), "provider": "sftp", "name": "NAS\u{1B}[31m", "shown": ["host": "nas.local\u{7}"]],
      ["id": "not an id", "provider": "s3", "name": "Broken"],
      ["provider": "s3", "name": "No id"],
      ["id": .string(old.uuidString), "provider": "dropbox", "name": "Old", "retired": "Swirl no longer works with Dropbox."],
      ["id": .string(films.uuidString), "provider": "s3", "name": "Films", "shown": ["bucket": "films"], "encryption": ["names": "standard"]],
    ]
    let read = ListedConnection.read(list)
    #expect(read.map(\.id) == [nas, old, films])
    #expect(read[0].name == "NAS")
    #expect(read[0].place == "nas.local")
    #expect(read[1].retired == "Swirl no longer works with Dropbox.")
    #expect(read[2].isEncrypted)
    let table = ListedConnection.table(read)
    #expect(table.hasPrefix("ID"))
    #expect(table.contains("SFTP"))
    #expect(table.contains("Amazon S3"))
    #expect(!table.contains("\u{1B}"))
    #expect(ListedConnection.table([]).contains("swirl connections add"))
    #expect(ListedConnection.read("not a list").isEmpty)
    // By name, or by the start of the id.
    #expect(try ListedConnection.find("films", in: read).id == films)
    #expect(try ListedConnection.find(String(nas.uuidString.prefix(6)), in: read).id == nas)
    #expect(throws: Failure.self) { try ListedConnection.find("ab", in: read) }
    #expect(throws: Failure.self) { try ListedConnection.find("garage", in: read) }
  }

  @Test func sendsWhatTheServerTakes() throws {
    let command = try parsed(["connections", "add", "webdav", "--host", "https://cloud.example.org", "--username", "anna"])
    var form = RemoteConnectionForm(id: UUID(), provider: "webdav", name: "Nextcloud", values: command.values)
    form.values["password"] = "correct horse"
    try RemoteConnectionForm.check(form.arguments)
    // What the server would refuse is refused before it's sent.
    form.values["host"] = "https://cloud.example.org\r\nX: y"
    #expect(throws: RemoteError.invalidArgument("values.host")) { try RemoteConnectionForm.check(form.arguments) }
  }
}
