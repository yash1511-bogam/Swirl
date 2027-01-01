import CloudStorage
import Foundation

/// SSH for ConnectionPage.kt and the question dialog: what servers ask while signing in, keys in Android's Keystore,
/// certificates, authorities and the server in between. Kotlin signs with the Keystore; Swift asks it to, and checks what
/// comes back. Nothing that signs in is ever in an answer or an event, and what the person answers only goes to the server.
extension Engine {
  /// Hands what servers ask, and what's to be signed in the Keystore, to the app.
  func startSecureShell() {
    ShellQuestions.shared.onChange { Events.send("ssh.questions", ["questions": ShellQuestions.shared.waiting.map(JSON.question)]) }
    DeviceKeySigner.shared.onRequest { request in
      Events.send(
        "ssh.sign",
        JSON.object(["id": request.id.uuidString, "alias": request.alias, "data": request.data.base64EncodedString(), "server": request.server, "asks": request.asks]))
    }
  }

  /// `ssh.answer` {id, answers}: the person's answers, one for each prompt.
  /// `ssh.decline` {id}: the person doesn't answer, and signing in ends.
  /// `ssh.signed` {id, signature?}: what the Keystore signed, DER in base64, or nothing when it couldn't.
  /// `ssh.deviceKey` {publicKey, comment?} → {line, fingerprint}: the line for authorized_keys of a key Kotlin made.
  /// `ssh.certificate` {text, publicKey?} → {identity, principals, validFrom?, validUntil?, isValid, options, matches?}: what a
  /// certificate the person chose says; `matches` whether it's for the key of the line in `publicKey`.
  /// `ssh.authority` {text} → {fingerprint, names?}: an authority's key as the form shows it; `invalidCertificate` if it isn't one.
  func secureShellCall(_ method: String, _ a: Arguments) async throws -> Any? {
    switch method {
    case "ssh.answer":
      // Answers are the person's, but the call is a stranger's until counted.
      let answers = a.texts("answers")
      guard answers.count <= 10 else { throw BridgeError.missing("answers") }
      ShellQuestions.shared.answer(try a.uuid(), with: answers)
    case "ssh.decline": ShellQuestions.shared.decline(try a.uuid())
    case "ssh.signed":
      let signature = a.optionalText("signature").flatMap { Data(base64Encoded: $0) }
      DeviceKeySigner.shared.finish(try a.uuid(), signature: signature)
    case "ssh.deviceKey":
      guard let der = Data(base64Encoded: try a.text("publicKey")) else { throw BridgeError.missing("publicKey") }
      let key = try DeviceKey(alias: "swirl.ssh.preview", publicKey: der, isStrongBox: false, protection: .none, comment: a.optionalText("comment") ?? "")
      return ["line": key.line, "fingerprint": key.fingerprint]
    case "ssh.certificate":
      let certificate = try UserCertificate(try a.text("text"))
      var result = JSON.certificate(certificate)
      if let line = a.optionalText("publicKey") { result["matches"] = certificate.isFor(line: line) }
      return result
    case "ssh.authority":
      let text = try a.text("text")
      guard let authority = SSHOptions(authorities: [text]).trustedAuthorities.first else { throw CloudError.invalidCertificate }
      return JSON.object(["fingerprint": authority.fingerprint, "names": authority.names])
    default: throw BridgeError.unknownMethod(method)
    }
    return nil
  }

  /// For `cloud.connect`: {ssh: {deviceKey?, certificate?, authorities?, jump?}} for an SFTP connection. `deviceKey` is
  /// {alias, publicKey, isStrongBox, protection, comment} of a key Kotlin made, or null to stop using it; `certificate` the text
  /// of a -cert.pub file, "" to remove it; `authorities` the lines of all authorities; `jump` {host, port?, username, password?,
  /// privateKey?} of the server in between, or null for none, whose empty password and key keep the saved ones. Without
  /// `ssh`, or without one of these, a saved connection keeps what it has.
  func applySecureShell(_ a: Arguments, to account: inout CloudAccount, saved: CloudAccount?) throws {
    guard account.provider == .sftp, let values = a.values["ssh"] as? JSON.Object else { return }
    var options = account.ssh ?? SSHOptions()
    if values.keys.contains("deviceKey") {
      if let key = values["deviceKey"] as? JSON.Object {
        let given = Arguments(object: key)
        guard let der = Data(base64Encoded: try given.text("publicKey")),
          let protection = DeviceKey.Protection(rawValue: given.optionalText("protection") ?? "none")
        else { throw BridgeError.missing("deviceKey") }
        options.deviceKey = try DeviceKey(
          alias: try given.text("alias"), publicKey: der, isStrongBox: given.flag("isStrongBox"), protection: protection, comment: given.optionalText("comment") ?? "")
      } else {
        options.deviceKey = nil
      }
    }
    if let text = values["certificate"] as? String {
      // One that can't be read is said so now, not when signing in.
      if !text.isEmpty { _ = try UserCertificate(text) }
      options.certificate = text.isEmpty ? nil : text
    }
    if let lines = values["authorities"] as? [Any] {
      let texts = lines.compactMap { $0 as? String }.prefix(16)
      guard texts.allSatisfy({ !SSHOptions(authorities: [$0]).trustedAuthorities.isEmpty }) else { throw CloudError.invalidCertificate }
      options.authorities = texts.isEmpty ? nil : Array(texts)
    }
    if values.keys.contains("jump") {
      if let jump = values["jump"] as? JSON.Object {
        let given = Arguments(object: jump), before = saved?.ssh?.jumpHost
        var server = before ?? CloudAccount(provider: .sftp, name: "")
        for field in [CloudField.host, .port, .username, .password, .privateKey] {
          let value = given.optionalText(field.rawValue) ?? ""
          // Saved credentials aren't shown again, so an empty one stays as it is.
          if before != nil, field.isCredential, value.isEmpty { continue }
          server[field] = value
        }
        // Another server in between has another key.
        if before?[.host] != server[.host] || before?[.port] != server[.port] { server.hostKey = nil }
        options.jumpHost = server
      } else {
        options.jumpHost = nil
      }
    }
    account.ssh = options.isEmpty ? nil : options
  }
}

extension JSON {
  /// What a server asks, as the dialog shows it.
  static func question(_ question: ShellQuestions.Question) -> Object {
    [
      "id": question.id.uuidString, "server": question.server, "title": question.title, "instruction": question.instruction,
      "prompts": question.prompts.map { object(["text": $0.text, "isShown": $0.isShown]) },
    ]
  }

  static func certificate(_ certificate: UserCertificate) -> Object {
    let inside = certificate.certificate
    return object([
      "identity": inside.identity, "principals": inside.principals, "validFrom": inside.validFrom?.timeIntervalSince1970,
      "validUntil": inside.validUntil?.timeIntervalSince1970, "isValid": inside.isValid(), "authority": inside.authorityFingerprint,
      "options": inside.criticalOptions.map { $0.value.isEmpty ? $0.name : "\($0.name) \($0.value)" },
    ])
  }

  /// An SFTP connection's SSH options as the form shows them, without anything that signs in.
  static func secureShell(_ account: CloudAccount) -> Any? {
    guard let options = account.ssh else { return nil }
    var result: Object = [:]
    if let key = options.deviceKey {
      result["deviceKey"] = object([
        "line": key.line, "fingerprint": key.fingerprint, "protection": key.protection.rawValue, "isStrongBox": key.store == .androidStrongBox,
        "isThisDevice": key.store != .secureEnclave, "created": key.created.timeIntervalSince1970,
        // The Keystore's name for it, so the app can remove it once it's replaced. It signs nothing by itself.
        "alias": key.store == .secureEnclave ? nil : key.alias,
      ])
    }
    if let text = options.certificate, let certificate = try? UserCertificate(text) { result["certificate"] = Self.certificate(certificate) }
    let authorities = options.trustedAuthorities
    if !authorities.isEmpty { result["authorities"] = authorities.map { object(["line": $0.line, "fingerprint": $0.fingerprint, "names": $0.names]) } }
    if let jump = options.jumpHost {
      // Like the connection's own fields, its user name, password and key aren't shown again.
      result["jump"] = object([
        "host": jump[.host], "port": jump[.port].isEmpty ? nil : jump[.port], "hasUsername": !jump[.username].isEmpty, "hasPassword": !jump[.password].isEmpty,
        "hasKey": !jump[.privateKey].isEmpty, "isTrusted": jump.hostKey?.isEmpty == false,
      ])
    }
    return result
  }
}

extension Arguments {
  /// The arguments inside another's, such as the server in between of `cloud.connect`.
  init(object: JSON.Object) { values = object }
}
