import CloudStorage
import Foundation
import RemoteKit
import RemoteModel

/// Adding, changing and testing a paired server's cloud connections from this device's forms, with the right to manage
/// it there. The form goes to the server as the bridge's `cloud.connect`, over the encrypted connection only (RemoteKit's
/// ConnectionForm.swift). The server checks the connection by saving something there, as this device does with its own, and
/// keeps it in its own encrypted store. What it has of a connection's credentials never comes here, so one that's left empty
/// stays as it is there. A key in this device's secure hardware can't sign for the server: a password or a private key goes
/// instead.
extension ServerMirror {
  /// Whether this device may add, change and test the server's connections: `manage`.
  var canChangeConnections: Bool { link.allows("cloud.connect") }

  /// What the server's state says of one of its connections beyond its fields, for its form.
  func saved(_ id: UUID) -> RemoteConnectionForm.Saved? {
    guard let state = link.states["cloud"] else { return nil }
    return RemoteConnectionForm.Saved(id, in: state)
  }

  /// Checks a connection on the server, which keeps it once a file could really be saved there.
  /// - Parameters:
  ///   - fingerprint: Of the SFTP server's key, which the server named before and the person compared.
  ///   - shell: What the form changed of an SFTP connection's SSH options. Nil keeps them.
  /// - Returns: Whether its keys can also delete files.
  func connect(_ account: CloudAccount, trusting fingerprint: String?, shell: ServerShellDraft?) async throws -> Bool {
    guard canChangeConnections else { throw ServerLinkError.connectHere }
    let existing = cloud.accounts.first { $0.id == account.id }
    let form = ServerConnecting.form(account, existing: existing, saved: existing.flatMap { saved($0.id) }, shell: shell, trusting: fingerprint)
    let answer: JSONValue
    do {
      answer = try await call("cloud.connect", form.arguments.objectValue ?? [:])
    } catch {
      throw ServerConnecting.explained(error, server: link.name)
    }
    let result: RemoteConnectionForm.Answer
    do { result = try RemoteConnectionForm.Answer(answer) } catch { throw ServerLinkError.unreadable }
    // Shown at once, before the server's state says so too.
    if let shown = (try? RemoteStates.cloud(["accounts": [answer]]))?.accounts.first.flatMap(Self.account) {
      var accounts = cloud.accounts
      if let index = accounts.firstIndex(where: { $0.id == shown.id }) { accounts[index] = shown } else { accounts.append(shown) }
      cloud.show(server: accounts)
    }
    return result.canDelete
  }
}

extension CloudStore {
  /// Checks and keeps a connection: on the paired server this copy shows, with what the form changed of its SSH options there,
  /// or on this device, where the form's SSH options are in the connection itself.
  func connect(_ account: CloudAccount, trusting fingerprint: String?, shell: ServerShellDraft?) async throws -> Bool {
    if let server { return try await server.connect(account, trusting: fingerprint, shell: shell) }
    return try await connect(account, trusting: fingerprint)
  }
}

/// What a server's connection form sends, and what this device says of the server's answer, apart from the connection there,
/// so that it can be checked on its own.
enum ServerConnecting {
  /// The form as the bridge reads it. A credential that's left empty in a connection the server has stays as it's saved there;
  /// the other fields always go, so that one can be emptied. The connection's own SSH options are this device's, such as a key
  /// in its Secure Enclave, and never go: `shell` says what changes there.
  static func form(
    _ account: CloudAccount, existing: CloudAccount?, saved: RemoteConnectionForm.Saved?, shell: ServerShellDraft?, trusting fingerprint: String?
  ) -> RemoteConnectionForm {
    var values: [String: String] = [:]
    for field in account.provider.fields {
      let value = account[field]
      if existing != nil, field.isCredential, value.isEmpty { continue }
      values[field.rawValue] = value
    }
    var encryption: RemoteConnectionForm.Encryption?
    if let chosen = account.encryption {
      encryption = RemoteConnectionForm.Encryption(
        isOn: true, password: chosen.password, salt: chosen.salt, names: chosen.names.rawValue, encryptsFolderNames: chosen.encryptsFolderNames,
        encoding: chosen.encoding.rawValue, folder: chosen.folder)
    } else if saved?.encryption != nil {
      // Turned off in the form. Files that are there already stay as they are.
      encryption = .off
    }
    return RemoteConnectionForm(
      id: account.id, provider: account.provider.rawValue, name: account.name, values: values, trusts: fingerprint, encryption: encryption,
      shell: account.provider == .sftp ? shell?.shell : nil)
  }

  /// The server's words for what went wrong there, and this device's own where the reason is that it's another device.
  static func explained(_ error: any Error, server name: String) -> any Error {
    guard let remote = error as? RemoteError else { return error }
    switch remote {
    case .forbidden: return ServerLinkError.connectHere
    case .failed(let failure) where failure.code == "vaultUnavailable": return ServerConnectionProblem.keepsNoPasswords(name)
    case .failed(let failure) where failure.code == "questionUnanswered": return ServerConnectionProblem.asksSomething(name)
    default: return error
    }
  }
}

/// Why a paired server didn't keep a connection, in this device's words.
enum ServerConnectionProblem: LocalizedError, Equatable {
  /// It has no key for saved passwords: Swirl Server's `[keys] kind = "none"`, or a Mac without a Secure Enclave.
  case keepsNoPasswords(String)
  /// The SFTP server asked something while the server signed in, which nobody can answer from here.
  case asksSomething(String)

  var errorDescription: String? {
    switch self {
    case .keepsNoPasswords(let name):
      String(localized: "“\(name)” can’t save passwords, so the connection wasn’t kept. On Swirl Server, [keys] in its settings file chooses how they’re kept.")
    case .asksSomething(let name):
      String(localized: "The SFTP server asked something before it lets “\(name)” in, such as a code, and that can’t be answered from another device. Use a password or a key that it takes without asking.")
    }
  }
}

/// What a form changes of a paired server's SFTP connection's SSH options: its certificate, the authorities that vouch for
/// its server, and the server in between. A key in this device's secure hardware can't sign for the server, so there's none to
/// make, and a key of the server's own stays as it is.
struct ServerShellDraft: Equatable {
  /// What the server has, as its state says.
  let saved: RemoteConnectionForm.Saved
  /// A new certificate's text, or "" to remove the saved one. Nil keeps it.
  var certificate: String?
  var authorities: [String]
  var isThrough: Bool
  /// The server in between as typed. Its saved user name, password and key aren't shown, and stay unless one is typed.
  var jump: [CloudField: String]

  static let jumpFields: [CloudField] = [.host, .port, .username, .password, .privateKey]

  init(_ saved: RemoteConnectionForm.Saved? = nil) {
    let kept = saved ?? RemoteConnectionForm.Saved()
    self.saved = kept
    authorities = kept.authorities.map(\.line)
    isThrough = kept.jump != nil
    jump = [.host: kept.jump?.host ?? "", .port: kept.jump?.port ?? ""]
  }

  /// The server's own key that it signs in with, if it has one.
  var serversKey: String? { saved.serversKey }

  /// The certificate that's saved, unless one was chosen or it was removed.
  var savedCertificate: RemoteConnectionForm.SavedCertificate? { certificate == nil ? saved.certificate : nil }

  /// The new certificate, read, when one was chosen.
  var chosenCertificate: UserCertificate? { certificate.flatMap { text in text.isEmpty ? nil : (try? UserCertificate(text)) } }

  /// Whether the server in between has what it needs: a name, a user, and a password or key, typed or saved.
  var isComplete: Bool {
    guard isThrough else { return true }
    let kept = saved.jump
    func typed(_ field: CloudField) -> Bool { !(jump[field] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return typed(.host) && (typed(.username) || kept?.hasUsername == true)
      && (typed(.password) || typed(.privateKey) || kept?.hasPassword == true || kept?.hasKey == true)
  }

  /// Adds an authority's line, if it reads as one.
  /// - Returns: Whether it did.
  mutating func addAuthority(_ text: String) -> Bool {
    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !line.isEmpty, !SSHOptions(authorities: [line]).trustedAuthorities.isEmpty else { return false }
    if !authorities.contains(line), authorities.count < 16 { authorities.append(line) }
    return true
  }

  /// An authority as the form shows it: the key's fingerprint and the names it vouches for, from the server's description of it,
  /// or this device's of one that was added. Nil names are for this connection's own server.
  func authority(_ line: String) -> (fingerprint: String, names: String?)? {
    if let known = saved.authorities.first(where: { $0.line == line }) { return (known.fingerprint, known.names) }
    return SSHOptions(authorities: [line]).trustedAuthorities.first.map { ($0.fingerprint, $0.names) }
  }

  /// What goes with `cloud.connect`: only what changed, and the server in between whenever there is one, whose empty credentials
  /// keep the saved ones.
  var shell: RemoteConnectionForm.Shell {
    var through: [String: String] = [:]
    for field in Self.jumpFields {
      let text = jump[field] ?? ""
      through[field.rawValue] = field == .privateKey ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return RemoteConnectionForm.Shell(
      certificate: certificate, authorities: authorities == saved.authorities.map(\.line) ? nil : authorities,
      jump: isThrough ? .through(through) : saved.jump == nil ? .keep : .none)
  }

  /// "Valid until 1 March 2027", or what keeps the server's certificate from being valid now.
  static func validity(of certificate: RemoteConnectionForm.SavedCertificate) -> String {
    let now = Date.now
    if let until = certificate.validUntil, until <= now { return String(localized: "Expired on \(until.formatted(date: .long, time: .shortened))") }
    if let from = certificate.validFrom, from > now { return String(localized: "Valid from \(from.formatted(date: .long, time: .shortened))") }
    if let until = certificate.validUntil { return String(localized: "Valid until \(until.formatted(date: .long, time: .shortened))") }
    return String(localized: "Valid without end")
  }

  /// "For: alice, backup", or for anyone.
  static func principals(of certificate: RemoteConnectionForm.SavedCertificate) -> String {
    let names = certificate.principals.joined(separator: ", ")
    return certificate.principals.isEmpty ? String(localized: "For any user name") : String(localized: "For: \(names)")
  }
}

extension RemoteConnectionForm.SavedEncryption {
  /// As this device's forms show it: without the passwords, which stay on the server (`EncryptionDraft(server:)`).
  var settings: CloudEncryption {
    CloudEncryption(
      password: "", names: CloudEncryption.Names(rawValue: names) ?? .standard, encryptsFolderNames: encryptsFolderNames,
      encoding: CloudEncryption.Encoding(rawValue: encoding) ?? .base32, folder: folder)
  }
}

extension CloudAccount {
  /// The first field that's needed but empty, in a form whose saved credentials are elsewhere: a paired server's connection,
  /// whose credentials never come here, keeps them unless new ones are typed.
  func missingField(keepingCredentials: Bool) -> CloudField? {
    guard keepingCredentials else { return missingField }
    if provider == .smb, SMBSecurity(self) == .guest { return [CloudField.host, .share].first { self[$0].isEmpty } }
    return provider.fields.first { !$0.isCredential && self[$0].isEmpty && !provider.isOptional($0) && $0 != .security }
  }
}

extension Error {
  /// The fingerprint of an SFTP server's key that waits for the person's yes: from this device's own check, or from a paired
  /// server's answer when the connection is the server's.
  var fingerprintToCompare: String? { (self as? CloudError)?.serverFingerprint ?? RemoteConnectionForm.fingerprint(in: self) }
}
