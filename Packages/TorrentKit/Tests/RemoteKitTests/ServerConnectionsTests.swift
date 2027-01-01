import Foundation
import Synchronization
import Testing

@testable import RemoteKit

/// Plays the bridge's `cloud.connect` on a server: asks for the SFTP server's key until the device trusts it, then answers with
/// the connection as `JSON.account` does, and with a password where none may be, which must never reach the device.
final class ConnectDispatch: Sendable {
  static let fingerprint = "SHA256:uNiVztksCsDhcc0u9e8BrFJkxA3SVBtgPYdFqpBOwpg"
  private let calls = Mutex<[(method: String, arguments: JSONValue)]>([])

  func arguments(_ method: String) -> [JSONValue] { calls.withLock { $0.filter { $0.method == method }.map(\.arguments) } }

  var dispatcher: EngineDispatcher {
    { [self] method, data in
      let arguments = (try? JSONValue(parsing: data)) ?? .null
      calls.withLock { $0.append((method, arguments)) }
      let answer: JSONValue
      switch method {
      case "cloud.connect" where arguments["trusts"] == nil:
        answer = [
          "error": [
            "code": "unknownServer", "message": .string("You’re connecting to “nas.local” for the first time. \(Self.fingerprint)"), "detail": .string(Self.fingerprint),
          ]
        ]
      case "cloud.connect":
        answer = ["ok": ["id": arguments["id"] ?? .null, "provider": "sftp", "name": "NAS", "canDelete": true, "password": "hunter2"]]
      default: answer = ["ok": .null]
      }
      return answer.serialized
    }
  }
}

/// Adding, changing and testing a server's cloud connections from afar: who may, what the server takes before its engine
/// reads it, and what the device reads of the answers and the state.
@Suite("A server's cloud connections from afar", .timeLimit(.minutes(1)))
struct ServerConnectionsTests {
  private func server(_ dispatch: ConnectDispatch) -> RemoteServer {
    let clock = TestClock()
    let engine = RemoteEngine(dispatcher: dispatch.dispatcher)
    let configuration = RemoteServer.Configuration(name: "NAS", version: "1.0", folders: [], extraAddresses: [RemoteAddress("192.168.1.5:7443")!])
    let server = RemoteServer(configuration: configuration, key: .random(32), store: MemoryStore(), handler: engine.handler, now: { clock.now })
    engine.attach(server)
    return server
  }

  private func connect(_ server: RemoteServer, _ rights: RemoteRight) async throws -> RemoteConnection {
    let (paired, connector) = try await Harness.pair(server, rights: rights)
    return try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
  }

  private func failure(_ connection: RemoteConnection, _ arguments: JSONValue) async -> RemoteError? {
    do {
      _ = try await connection.call("cloud.connect", arguments, once: UUID().uuidString)
      return nil
    } catch {
      return error as? RemoteError
    }
  }

  private static let form = RemoteConnectionForm(
    id: UUID(), provider: "sftp", name: "NAS",
    values: ["host": "nas.local", "port": "22", "username": "anna", "password": "correct horse", "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\nb3Blbg==\n-----END OPENSSH PRIVATE KEY-----\n"])

  // MARK: Rights

  @Test func onlyADeviceThatManagesChangesConnections() throws {
    for method in ["cloud.connect", "cloud.remove"] {
      let rule = try #require(RemoteMethods.all[method])
      #expect(rule.right == .manage, "\(method)")
      // Whatever it carries: a fingerprint to trust, an address in the home network, a key.
      for arguments: JSONValue in [[:], ["trusts": "SHA256:x"], ["values": ["host": "192.168.1.1"]], Self.form.arguments] {
        #expect(rule.needs(arguments) == .manage, "\(method)")
      }
      // A connection's address is the engine's to reach, never a path of the server's.
      #expect(rule.paths.isEmpty)
    }
    // Seeing them, without their credentials, is looking.
    #expect(RemoteMethods.all["cloud.accounts"]?.right == .look)
  }

  @Test func aDeviceThatDoesntManageCantHaveTheServerVisitItsNetwork() async throws {
    let dispatch = ConnectDispatch()
    let server = server(dispatch)
    for rights in [RemoteRight.look, .add, .control] {
      let connection = try await connect(server, rights)
      let refused = await failure(connection, Self.form.arguments)
      #expect(refused == .forbidden, "\(rights)")
      do {
        _ = try await connection.call("cloud.remove", ["id": .string(UUID().uuidString)], once: UUID().uuidString)
        Issue.record("A device that may \(rights) removed a connection")
      } catch {
        #expect(error as? RemoteError == .forbidden)
      }
      await connection.close()
    }
    // None of it reached the engine, which would have tried the address.
    #expect(dispatch.arguments("cloud.connect").isEmpty)
    #expect(dispatch.arguments("cloud.remove").isEmpty)
  }

  // MARK: Through the server

  @Test func asksForTheServersKeyThenKeepsIt() async throws {
    let dispatch = ConnectDispatch()
    let connection = try await connect(server(dispatch), .manage)
    // The first time, the server says which key it found, and nothing else happens.
    let question = try #require(await failure(connection, Self.form.arguments))
    #expect(RemoteConnectionForm.fingerprint(in: question) == ConnectDispatch.fingerprint)
    // The person compared it: the same form again, with it.
    var trusted = Self.form
    trusted.trusts = ConnectDispatch.fingerprint
    let answer = try RemoteConnectionForm.Answer(try await connection.call("cloud.connect", trusted.arguments, once: UUID().uuidString))
    #expect(answer == RemoteConnectionForm.Answer(id: Self.form.id, canDelete: true))
    // The engine got the password and the key as they were typed, and the second time the fingerprint.
    let sent = dispatch.arguments("cloud.connect")
    #expect(sent.count == 2)
    #expect(sent.last?["values"]?["password"] == "correct horse")
    #expect(sent.last?["values"]?["privateKey"]?.stringValue?.contains("\n") == true)
    #expect(sent.last?["trusts"] == .string(ConnectDispatch.fingerprint))
    #expect(sent.first?["trusts"] == nil)
  }

  @Test func neverSendsAPasswordBack() async throws {
    let dispatch = ConnectDispatch()
    let connection = try await connect(server(dispatch), .manage)
    var trusted = Self.form
    trusted.trusts = ConnectDispatch.fingerprint
    let answer = try await connection.call("cloud.connect", trusted.arguments, once: UUID().uuidString)
    #expect(answer["password"] == nil)
    #expect(answer["id"] == .string(Self.form.id.uuidString))
  }

  @Test func refusesAKeyOfAnotherDevicesHardware() async throws {
    let dispatch = ConnectDispatch()
    let connection = try await connect(server(dispatch), .manage)
    var arguments = Self.form.arguments.objectValue ?? [:]
    arguments["ssh"] = ["deviceKey": ["alias": "swirl.ssh.other", "publicKey": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE", "protection": "none"]]
    let refused = await failure(connection, .object(arguments))
    #expect(refused == .invalidArgument("ssh.deviceKey"))
    // Stopping to use the server's own key is the person's to choose.
    arguments["ssh"] = ["deviceKey": .null]
    arguments["trusts"] = .string(ConnectDispatch.fingerprint)
    _ = try await connection.call("cloud.connect", .object(arguments), once: UUID().uuidString)
    #expect(dispatch.arguments("cloud.connect").count == 1)
  }

  @Test func refusesDamagedFormsBeforeTheEngineReadsThem() async throws {
    let dispatch = ConnectDispatch()
    let connection = try await connect(server(dispatch), .manage)
    var arguments = Self.form.arguments.objectValue ?? [:]
    arguments["values"] = ["host": "nas.local\r\nDELE important.txt", "username": "anna"]
    #expect(await failure(connection, .object(arguments)) == .invalidArgument("values.host"))
    #expect(dispatch.arguments("cloud.connect").isEmpty)
  }

  // MARK: The check

  @Test func takesWhatTheAppsSend() throws {
    var form = Self.form
    form.trusts = ""
    form.encryption = RemoteConnectionForm.Encryption(isOn: true, password: "pässwörd\twith tab", salt: "", names: "obfuscate", encryptsFolderNames: false, encoding: "base64", folder: "Encrypted/Films")
    form.shell = RemoteConnectionForm.Shell(
      stopsUsingServersKey: true, certificate: "ssh-ed25519-cert-v01@openssh.com AAAA anna@laptop\n", authorities: ["@cert-authority *.example.org ssh-ed25519 AAAAC3Nza"],
      jump: .through(["host": "bastion.example.org", "port": "2222", "username": "anna", "password": "", "privateKey": ""]))
    try RemoteConnectionForm.check(form.arguments)
    try RemoteConnectionForm.check(RemoteConnectionForm(id: UUID(), provider: "s3", name: "", values: ["keyID": "AKIA", "secretKey": "abc/+=", "region": "eu-central-1", "bucket": "films"]).arguments)
    // An older app's form, without an ID and with null where nothing is meant.
    try RemoteConnectionForm.check(["provider": "webdav", "name": "Nextcloud", "id": .null, "trusts": .null, "values": ["host": "https://cloud.example.org"]])
  }

  @Test func refusesDamagedForms() throws {
    let base = Self.form.arguments.objectValue ?? [:]
    func changed(_ edit: (inout [String: JSONValue]) -> Void) -> JSONValue {
      var members = base
      edit(&members)
      return .object(members)
    }
    let longKey = String(repeating: "A", count: 64 << 10 + 1)
    var many: [String: JSONValue] = [:]
    for index in 0..<33 { many["field" + String(repeating: "a", count: index + 1)] = "v" }
    let authorities: [JSONValue] = (0..<17).map { .string("ssh-ed25519 AAAA\($0)") }
    let cases: [(JSONValue, String)] = [
      (.array([]), "arguments"),
      (.string("cloud.connect"), "arguments"),
      (changed { $0["provider"] = nil }, "provider"),
      (changed { $0["provider"] = "s3; rm" }, "provider"),
      (changed { $0["provider"] = .string(String(repeating: "s", count: 33)) }, "provider"),
      (changed { $0["provider"] = 3 }, "provider"),
      (changed { $0["name"] = "NAS\n" }, "name"),
      (changed { $0["name"] = .string(String(repeating: "n", count: 257)) }, "name"),
      (changed { $0["name"] = nil }, "name"),
      (changed { $0["id"] = "not a uuid" }, "id"),
      (changed { $0["id"] = 7 }, "id"),
      (changed { $0["values"] = ["host", "nas"] }, "values"),
      (changed { $0["values"] = ["port": 22] }, "values.port"),
      (changed { $0["values"] = ["password": "secret\0"] }, "values.password"),
      (changed { $0["values"] = ["username": "anna\rUSER root"] }, "values.username"),
      (changed { $0["values"] = ["host": .string(String(repeating: "h", count: 4_097))] }, "values.host"),
      (changed { $0["values"] = ["privateKey": .string(longKey)] }, "values.privateKey"),
      (changed { $0["values"] = ["private-key": "x"] }, "values.private-key"),
      (changed { $0["values"] = .object(many) }, "values"),
      (changed { $0["trusts"] = .string(String(repeating: "f", count: 513)) }, "trusts"),
      (changed { $0["trusts"] = "SHA256:abc\n" }, "trusts"),
      (changed { $0["encryption"] = "on" }, "encryption"),
      (changed { $0["encryption"] = ["on": "yes"] }, "encryption.on"),
      (changed { $0["encryption"] = ["on": true, "password": "a\0b"] }, "encryption.password"),
      (changed { $0["encryption"] = ["on": true, "names": "standard2"] }, "encryption.names"),
      (changed { $0["encryption"] = ["on": true, "folder": "Films\nRest"] }, "encryption.folder"),
      (changed { $0["ssh"] = ["certificate", "x"] }, "ssh"),
      (changed { $0["ssh"] = ["certificate": .string(String(repeating: "c", count: 32 << 10 + 1))] }, "ssh.certificate"),
      (changed { $0["ssh"] = ["authorities": .array(authorities)] }, "ssh.authorities"),
      (changed { $0["ssh"] = ["authorities": ["ssh-ed25519 AAAA\nssh-rsa BBBB"]] }, "ssh.authorities"),
      (changed { $0["ssh"] = ["authorities": [3]] }, "ssh.authorities"),
      (changed { $0["ssh"] = ["jump": ["host": "bastion\n"]] }, "ssh.jump.host"),
      (changed { $0["ssh"] = ["jump": "bastion"] }, "ssh.jump"),
      (changed { $0["ssh"] = ["deviceKey": ["alias": "x"]] }, "ssh.deviceKey"),
      (changed { $0["ssh"] = ["deviceKey": "x"] }, "ssh.deviceKey"),
    ]
    for (arguments, name) in cases {
      #expect(throws: RemoteError.invalidArgument(name), "\(name)") { try RemoteConnectionForm.check(arguments) }
    }
  }

  // MARK: The form

  @Test func sendsTheBridgesShape() throws {
    let id = UUID()
    var form = RemoteConnectionForm(id: id, provider: "azure", name: "Films", values: ["accountName": "anna", "secretKey": ""])
    var arguments = form.arguments
    #expect(arguments["id"] == .string(id.uuidString))
    #expect(arguments["values"] == ["accountName": "anna", "secretKey": ""])
    // Nothing set, nothing sent: the server keeps what it has.
    #expect(arguments["trusts"] == nil)
    #expect(arguments["encryption"] == nil)
    #expect(arguments["ssh"] == nil)
    form.shell = RemoteConnectionForm.Shell()
    #expect(form.arguments["ssh"] == nil)

    form.encryption = .off
    #expect(form.arguments["encryption"] == ["on": false])
    form.encryption = RemoteConnectionForm.Encryption(isOn: true, folder: "Vault")
    arguments = form.arguments
    #expect(arguments["encryption"]?["on"] == true)
    #expect(arguments["encryption"]?["password"] == "")
    #expect(arguments["encryption"]?["names"] == "standard")
    #expect(arguments["encryption"]?["encoding"] == "base32")
    #expect(arguments["encryption"]?["folderNames"] == true)
    #expect(arguments["encryption"]?["folder"] == "Vault")

    form.shell = RemoteConnectionForm.Shell(stopsUsingServersKey: true, jump: .none)
    arguments = form.arguments
    #expect(arguments["ssh"]?["deviceKey"] == .null)
    #expect(arguments["ssh"]?["jump"] == .null)
    #expect(arguments["ssh"]?["certificate"] == nil)
    #expect(arguments["ssh"]?["authorities"] == nil)
    form.shell = RemoteConnectionForm.Shell(certificate: "", authorities: [], jump: .through(["host": "bastion", "password": ""]))
    arguments = form.arguments
    #expect(arguments["ssh"]?["deviceKey"] == nil)
    #expect(arguments["ssh"]?["certificate"] == "")
    #expect(arguments["ssh"]?["authorities"] == [])
    #expect(arguments["ssh"]?["jump"] == ["host": "bastion", "password": ""])
  }

  // MARK: Reading what comes back

  @Test func readsTheAnswer() throws {
    let id = UUID()
    #expect(try RemoteConnectionForm.Answer(["id": .string(id.uuidString), "canDelete": false]) == RemoteConnectionForm.Answer(id: id, canDelete: false))
    #expect(try RemoteConnectionForm.Answer(["id": .string(id.uuidString)]).canDelete)
    for damaged: JSONValue in [.null, "x", [], ["id": "x"], ["id": 4], ["canDelete": true]] {
      #expect(throws: RemoteError.invalidMessage) { try RemoteConnectionForm.Answer(damaged) }
    }
  }

  @Test func readsOnlyFingerprints() {
    let shown = ConnectDispatch.fingerprint
    for code in RemoteConnectionForm.questions {
      #expect(RemoteConnectionForm.fingerprint(in: RemoteError.failed(RemoteFailure(code: code, message: "…", detail: shown))) == shown)
    }
    // Another error, one without a detail, and a detail that can't be a fingerprint.
    #expect(RemoteConnectionForm.fingerprint(in: RemoteError.failed(RemoteFailure(code: "notFound", message: "…", detail: shown))) == nil)
    #expect(RemoteConnectionForm.fingerprint(in: RemoteError.failed(RemoteFailure(code: "unknownServer", message: "…"))) == nil)
    for detail in ["", "SHA256:a b", "SHA256:\nabc", String(repeating: "f", count: 129), "SHA256:\u{202E}abc", "short"] {
      #expect(RemoteConnectionForm.fingerprint(in: RemoteError.failed(RemoteFailure(code: "unknownServer", message: "…", detail: detail))) == nil, "\(detail)")
    }
    #expect(RemoteConnectionForm.fingerprint(in: RemoteError.forbidden) == nil)
    #expect(RemoteConnectionForm.fingerprint(in: CancellationError()) == nil)
  }

  @Test func readsWhatTheServerKeeps() throws {
    let id = UUID()
    let account: JSONValue = [
      "id": .string(id.uuidString), "provider": "sftp", "name": "NAS", "shown": ["host": "nas.local"],
      "encryption": ["names": "obfuscate", "folderNames": false, "encoding": "base64", "folder": "Vault", "hasSalt": true],
      "ssh": [
        "deviceKey": ["line": "ecdsa-sha2-nistp256 AAAA", "fingerprint": "SHA256:key", "isThisDevice": true],
        "certificate": ["identity": "anna@laptop", "principals": ["anna", "backup"], "validUntil": 1_900_000_000, "isValid": true],
        "authorities": [["line": "@cert-authority *.example.org ssh-ed25519 AAAA", "fingerprint": "SHA256:ca", "names": "*.example.org"]],
        "jump": ["host": "bastion.example.org", "port": "2222", "hasUsername": true, "hasPassword": false, "hasKey": true, "isTrusted": true],
      ],
    ]
    let saved = try #require(RemoteConnectionForm.Saved(id, in: ["accounts": [["id": .string(UUID().uuidString)], account]]))
    #expect(saved.encryption == RemoteConnectionForm.SavedEncryption(names: "obfuscate", encryptsFolderNames: false, encoding: "base64", folder: "Vault", hasSalt: true))
    #expect(saved.serversKey == "SHA256:key")
    #expect(saved.certificate?.identity == "anna@laptop")
    #expect(saved.certificate?.principals == ["anna", "backup"])
    #expect(saved.certificate?.validUntil == Date(timeIntervalSince1970: 1_900_000_000))
    #expect(saved.authorities == [RemoteConnectionForm.SavedAuthority(line: "@cert-authority *.example.org ssh-ed25519 AAAA", fingerprint: "SHA256:ca", names: "*.example.org")])
    #expect(saved.jump == RemoteConnectionForm.SavedJump(host: "bastion.example.org", port: "2222", hasUsername: true, hasPassword: false, hasKey: true))
    #expect(RemoteConnectionForm.Saved(UUID(), in: ["accounts": [account]]) == nil)
    #expect(RemoteConnectionForm.Saved(id, in: "accounts") == nil)
  }

  @Test func readsAServersDamagedStateWithoutHarm() throws {
    let id = UUID()
    let principals: [JSONValue] = (0..<100).map { .string("user\($0)") }
    let authorities: [JSONValue] =
      Array(repeating: ["line": "ssh-ed25519 AAAA", "fingerprint": "f"], count: 40) + [["line": "ssh-ed25519 AAAA\n@cert-authority * ssh-rsa B"]]
    let damaged: JSONValue = [
      "id": .string(id.uuidString),
      "encryption": ["names": "obfuscate; rm", "folderNames": "no", "encoding": 32, "folder": .string("Vault\u{202E}" + String(repeating: "x", count: 5_000))],
      "ssh": [
        // Another device's key signs nothing on the server, and isn't shown as its own.
        "deviceKey": ["fingerprint": "SHA256:other", "isThisDevice": false],
        "certificate": ["identity": 5, "principals": .array(principals), "validFrom": -5, "validUntil": 1e300],
        "authorities": .array(authorities),
        "jump": ["port": "22"],
      ],
    ]
    let saved = try #require(RemoteConnectionForm.Saved(id, in: ["accounts": [damaged]]))
    // What isn't a name is the usual one, and words from the server are cleaned and cut.
    #expect(saved.encryption?.names == "standard")
    #expect(saved.encryption?.encoding == "base32")
    #expect(saved.encryption?.encryptsFolderNames == true)
    #expect(saved.encryption?.folder.count == 1_000)
    #expect(saved.encryption?.folder.contains("\u{202E}") == false)
    #expect(saved.serversKey == nil)
    #expect(saved.certificate?.identity == "")
    #expect(saved.certificate?.principals.count == 32)
    #expect(saved.certificate?.validFrom == nil)
    #expect(saved.certificate?.validUntil == nil)
    #expect(saved.authorities.count == 16)
    // A server in between needs a name.
    #expect(saved.jump == nil)
    // Without SSH options or encryption, there's simply none.
    let plain = try #require(RemoteConnectionForm.Saved(id, in: ["accounts": [["id": .string(id.uuidString), "encryption": "yes", "ssh": [1, 2]]]]))
    #expect(plain == RemoteConnectionForm.Saved())
  }
}
