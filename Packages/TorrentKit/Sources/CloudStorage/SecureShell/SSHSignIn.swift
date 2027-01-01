import Foundation

/// Signing in (RFC 4252), for `SecureShell`: with the person's key, made on this device or imported, its certificate first
/// where there is one, then the password, then the server's questions (keyboard-interactive, RFC 4256), for as long as the
/// server wants more. A server can want several one after the other (partial success), such as a key and then a code.
extension SecureShell {
  /// What the server said to the last try.
  private enum Outcome {
    case success
    /// What can go on, and whether the last try counted though more is needed (partial success).
    case failure(methods: [String], partial: Bool)
  }

  /// One way of proving a key: the algorithm as it's sent, the key or certificate, the algorithm of the signature, and what signs.
  private struct Proof {
    let algorithm: String
    let blob: Data
    let plain: String
    let signer: Signer
  }

  private enum Signer {
    case imported(SSHUserKey)
    case device(DeviceKey)
  }

  func signIn() async throws {
    let password = account[.password]
    var proofs: [Proof]?, problem: CloudError?
    var hasProvenKey = false, hasSentPassword = false, questionTries = 0
    try send(request("none").data)
    var outcome = try await answer()
    // Every try gets an answer. More than these aren't a sign-in that's getting anywhere.
    for _ in 0..<32 {
      guard case .failure(let allowed, _) = outcome else { return }
      if allowed.contains("publickey"), !hasProvenKey {
        if proofs == nil {
          let made = try makeProofs(password)
          proofs = made.proofs
          problem = made.problem
        }
        if let proof = proofs?.first {
          proofs?.removeFirst()
          do {
            outcome = try await prove(proof)
          } catch CloudError.deviceKeyMissing {
            // A key that's kept elsewhere, or is gone, doesn't keep the password or the server's questions from being tried.
            problem = problem ?? .deviceKeyMissing
            continue
          }
          if case .failure(_, true) = outcome { hasProvenKey = true }
          continue
        }
      }
      if allowed.contains("password"), !hasSentPassword, !password.isEmpty {
        hasSentPassword = true
        var writer = request("password", room: 5 + password.utf8.count)
        writer.flag(false)
        writer.string(password)
        try send(writer.data)
        writer.wipe()
        // 60 is the server wanting a new password here (RFC 4252 8).
        let reply = try await message([51, 52, 60])
        guard reply[0] != 60 else { throw CloudError.passwordExpired }
        outcome = try Self.outcome(of: reply)
        continue
      }
      if allowed.contains("keyboard-interactive"), questionTries < 2 {
        questionTries += 1
        var writer = request("keyboard-interactive")
        writer.string("")  // The language, which RFC 4256 leaves empty.
        writer.string("")  // Submethods: whatever the server has.
        try send(writer.data)
        outcome = try await answerQuestions(password, hasSentPassword: &hasSentPassword)
        continue
      }
      break
    }
    if case .success = outcome { return }
    throw problem ?? CloudError.invalidCredentials
  }

  private func request(_ method: String, room: Int = 0) -> SSHWriter {
    let user = account[.username]
    var writer = SSHWriter(50, capacity: 64 + user.utf8.count + method.utf8.count + room)
    writer.string(user)
    writer.string("ssh-connection")
    writer.string(method)
    return writer
  }

  /// The server's answer to a try. Greetings on the way are passed over.
  private func answer() async throws -> Outcome { try Self.outcome(of: try await message([51, 52])) }

  private static func outcome(of reply: Data) throws -> Outcome {
    guard reply[0] == 51 else { return .success }
    var reader = SSHReader(Data(reply.dropFirst()))
    let methods = Array(try reader.names().prefix(32))
    return .failure(methods: methods, partial: (try? reader.byte()).map { $0 != 0 } ?? false)
  }

  /// The ways the person's keys can be proven, certificates first: a server that trusts their authority takes one, and others
  /// say no at once. RSA only with what the server says it checks (server-sig-algs), where it says anything.
  /// - Returns: Also why the certificate isn't among them, to say if nothing else works.
  private func makeProofs(_ password: String) throws -> (proofs: [Proof], problem: CloudError?) {
    let text = account.ssh?.certificate ?? ""
    let certificate = try text.isEmpty ? nil : UserCertificate(text)
    var certified: [Proof] = [], plain: [Proof] = []
    func takes(_ algorithm: String) -> Bool { signatures.isEmpty || signatures.contains(algorithm) || !algorithm.hasPrefix("rsa") }
    func add(_ algorithms: [String], _ blob: Data, _ signer: Signer) {
      for algorithm in algorithms where takes(algorithm) {
        if let certificate, certificate.isFor(blob), certificate.certificate.isValid(), let name = SSHCertificate.certified(algorithm) {
          certified.append(Proof(algorithm: name, blob: certificate.certificate.blob, plain: algorithm, signer: signer))
        }
        plain.append(Proof(algorithm: algorithm, blob: blob, plain: algorithm, signer: signer))
      }
    }
    if let device = account.ssh?.deviceKey { add(["ecdsa-sha2-nistp256"], device.publicKey, .device(device)) }
    let keyText = account[.privateKey]
    if !keyText.isEmpty {
      let key = try SSHUserKey(keyText, passphrase: password)
      add(key.algorithms, key.publicKey, .imported(key))
    }
    var problem: CloudError?
    if let certificate, certified.isEmpty {
      // One that's for neither key is a mistake to point out, and one that isn't valid now the reason if nothing else works.
      guard plain.contains(where: { certificate.isFor($0.blob) }) else { throw CloudError.invalidCertificate }
      problem = .certificateExpired
    }
    return (certified + plain, problem)
  }

  private func prove(_ proof: Proof) async throws -> Outcome {
    // A key in this device's hardware may ask the person first, so the server is asked whether it takes it before it signs
    // (RFC 4252 7). It answers with the same algorithm and key.
    if case .device = proof.signer {
      var query = request("publickey")
      query.flag(false)
      query.string(proof.algorithm)
      query.string(proof.blob)
      try send(query.data)
      let reply = try await message([51, 52, 60])
      guard reply[0] == 60 else { return try Self.outcome(of: reply) }
      var reader = SSHReader(Data(reply.dropFirst()))
      guard try reader.text() == proof.algorithm, try reader.string() == proof.blob else { throw CloudError.tampered }
    }
    var writer = request("publickey")
    writer.flag(true)
    writer.string(proof.algorithm)
    writer.string(proof.blob)
    // What's signed is the connection's identifier and this request (RFC 4252 7), so it can't be used for another.
    var signed = SSHWriter()
    signed.string(session)
    signed.data += writer.data
    switch proof.signer {
    case .imported(let key): writer.string(try key.sign(signed.data, proof.plain))
    case .device(let key):
      openTime.pause()
      defer { openTime.resume() }
      writer.string(try await key.sign(signed.data, for: host, signer: signer))
    }
    try send(writer.data)
    return try await answer()
  }

  /// Answers the server's questions until it says how it went: the saved password where one is all it asks for, and the rest
  /// as the person answers them, or as before when nobody can be asked, such as for uploads in the background.
  private func answerQuestions(_ password: String, hasSentPassword: inout Bool) async throws -> Outcome {
    for _ in 0..<16 {
      let reply = try await message([51, 52, 60])
      guard reply[0] == 60 else { return try Self.outcome(of: reply) }
      var reader = SSHReader(Data(reply.dropFirst()))
      let title = try reader.text(), instruction = try reader.text()
      _ = try reader.string()  // The language, which is left empty.
      let count = try reader.integer()
      guard count <= 10 else { throw CloudError.invalidCredentials }
      var prompts: [ShellQuestions.Prompt] = []
      for _ in 0..<count {
        let text = try reader.text()
        prompts.append(ShellQuestions.Prompt(text: text, isShown: try reader.byte() != 0))
      }
      let question = ShellQuestions.Question(server: host, title: title, instruction: instruction, prompts: prompts)
      let answers = try await answers(to: question, password, hasSentPassword: &hasSentPassword)
      var response = SSHWriter(61, capacity: 5 + answers.reduce(0) { $0 + 4 + $1.utf8.count })
      response.integer(UInt32(answers.count))
      for answer in answers { response.string(answer) }
      try send(response.data)
      response.wipe()
    }
    throw CloudError.invalidCredentials
  }

  private func answers(to question: ShellQuestions.Question, _ password: String, hasSentPassword: inout Bool) async throws -> [String] {
    let prompts = question.prompts
    // Servers end with a round without questions, which only wants to be answered.
    guard !prompts.isEmpty else { return [] }
    if prompts.count == 1, !prompts[0].isShown, !password.isEmpty, !hasSentPassword, ShellQuestions.asksForPassword(prompts[0].text) {
      hasSentPassword = true
      return [password]
    }
    guard questions.canAsk else {
      // Nobody to ask: what's saved is the only answer, given once, as Swirl always did.
      guard !password.isEmpty, !hasSentPassword, prompts.allSatisfy({ !$0.isShown }) else { throw CloudError.questionUnanswered }
      hasSentPassword = true
      return prompts.map { _ in password }
    }
    openTime.pause()
    defer { openTime.resume() }
    guard let answers = await questions.ask(question, within: limits.questionTime), answers.count == prompts.count else {
      throw CloudError.questionUnanswered
    }
    return answers
  }
}
