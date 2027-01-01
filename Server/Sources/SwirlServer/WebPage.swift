import Foundation
import Glibc
import OSLog
import RemoteKit
import ServerCore
import ServerWeb
import Synchronization

/// Why the web page can't start, in words for the owner.
struct WebProblem: Error, CustomStringConvertible {
  let description: String

  init(_ description: String) { self.description = description }
}

/// The server's half of the web page (Docs/REMOTE.md, "The web page"): HTTPS on its own port, the page's files, invitations,
/// passkeys and passwords with codes, sessions, the socket that `RemoteServer` serves as it serves the apps, and playing. A web
/// device is a paired device of its person's `RemoteServer` with `system` "web"; what proves who it is, its passkeys or its
/// password with the authenticator's secret, and its sessions, are only here (`WebSignIns`).
actor WebPage {
  private struct Person {
    let number: Int
    let name: String
    let server: RemoteServer
    let file: WebSignInFile
    var signIns: WebSignIns
    /// False when a newer version wrote the file: it's left as it is.
    var canSave: Bool
    var lastSave: Date
    var isUseUnsaved = false
  }

  /// A session the request's cookie stands for, with the device as its person's server has it now.
  private struct Found {
    let person: Int
    let token: String
    let session: WebSignIns.Session
    let device: RemoteDevice
  }

  /// The methods devices may call on a server with the web page: all of RemoteKit's, with `remote.invite`.
  static let methods = Set(RemoteMethods.all.keys)
  static let system = "web"
  static let app = "Swirl web page"
  /// Answers to sign-ins with a password take this long at least, whatever was wrong.
  static let signInTime: Duration = .seconds(1)

  /// The web devices, which the servers' calls ask about on their own threads.
  nonisolated let devices = WebDevices()
  nonisolated let connections = WebConnectionCount()
  private nonisolated let settings: ServerSettings
  private nonisolated let hostBox = Box<any ServerHost>()
  private let files: WebFiles
  private let context: SocketWebContext
  private let sealKey: Data?
  /// The SHA-256 of the server's key, which the apps know as its id, and in hexadecimal.
  private let serverKey: Data
  private let serverID: String
  private let log = Logger(subsystem: "Swirl", category: "Web")

  private var people: [Int: Person] = [:]
  private var listener: SocketListener?
  private var ports: [UInt16] = []
  private var rules = WebRules(hosts: [])
  private var lastHosts = Date.distantPast
  private var invitations = WebInvitations()
  private var challenges = WebChallenges()
  private var waits = WebWaits()
  /// Sign-ins that are being checked, by address and by name, so that guesses can't run side by side.
  private var checking: Set<String> = []
  /// The open sockets of each session, by the SHA-256 of its cookie.
  private var sockets: [Data: [WebSocketLink]] = [:]
  private var saving: [Int: Task<Void, Never>] = [:]
  private var sweeper: Task<Void, Never>?
  private var isStopped = false

  /// Reads the page's files and makes its TLS now, so that a missing file or a certificate that can't be used stops the
  /// server before anything runs.
  /// - Parameters:
  ///   - key: Remote control's key, for the self-signed certificate when the settings name none.
  ///   - serverKey: The key of the saved passwords, which the sign-ins are sealed with; nil with `kind = "none"`.
  init(settings: ServerSettings, key: SoftwareKey, serverKey: Data?) throws {
    self.settings = settings
    files = try Self.files(settings)
    if let certificate = settings.web.certificate, let keyFile = settings.web.key {
      context = try Self.ownersContext(certificate: certificate, key: keyFile)
    } else {
      do {
        context = try SocketWebContext(selfSigned: key)
      } catch {
        throw WebProblem("The web page's TLS can't be set up: \(error)")
      }
    }
    sealKey = serverKey
    self.serverKey = key.fingerprint
    serverID = key.fingerprint.map { String(format: "%02x", $0) }.joined()
  }

  /// What `swirl-server check` says about the web page: whether its files are there, and the certificate of the settings works.
  static func problem(_ settings: ServerSettings) -> String? {
    guard settings.web.isEnabled else { return nil }
    do {
      _ = try files(settings)
      if let certificate = settings.web.certificate, let key = settings.web.key { _ = try ownersContext(certificate: certificate, key: key) }
    } catch {
      return "\(error)"
    }
    return nil
  }

  private static func files(_ settings: ServerSettings) throws -> WebFiles {
    let folder = settings.web.files ?? Defaults.prefix + "/share/swirl/web"
    do {
      return try WebFiles(folder: folder)
    } catch {
      throw WebProblem("\(error) Install Swirl Server's package again, or say where they are with [web] files.")
    }
  }

  private static func ownersContext(certificate: String, key: String) throws -> SocketWebContext {
    do {
      return try SocketWebContext(certificateChainFile: certificate, keyFile: key)
    } catch {
      throw WebProblem("The web page's certificate \(certificate) and key \(key) can't be used: \(error)")
    }
  }

  // MARK: Starting and stopping

  /// Reads each person's sign-ins, lets go of those whose web device is gone, and listens.
  func start(host: any ServerHost, servers: [Int: RemoteServer]) async throws {
    hostBox.set(host)
    for (number, server) in servers.sorted(by: { $0.key < $1.key }) {
      guard let user = settings.users.first(where: { $0.number == number }) else { continue }
      let file = WebSignInFile(data: user.data, secret: sealKey)
      var signIns = WebSignIns()
      var canSave = true
      do {
        signIns = try file.load()
      } catch WebSignInFile.Problem.newer {
        canSave = false
        log.error("The web page's sign-ins of user \(number, privacy: .public) were saved by a newer Swirl Server: they're kept as they are, and its browsers can't sign in")
      } catch {
        log.error("The web page's sign-ins of user \(number, privacy: .public) couldn't be read: the file was put aside, and browsers need a new invitation")
      }
      let paired = await server.pairedDevices
      let ids = Set(paired.map(\.id))
      signIns.devices.removeAll { !ids.contains($0.device) }
      let kept = Set(signIns.devices.map(\.device))
      signIns.sessions.removeAll { !kept.contains($0.device) }
      people[number] = Person(number: number, name: user.name, server: server, file: file, signIns: signIns, canSave: canSave, lastSave: Date())
      for device in kept { devices.insert(device) }
      // A web device that can't sign in any more, such as after its sign-ins were put aside, is no use in the list.
      if canSave {
        for device in paired where device.system == Self.system && !kept.contains(device.id) { await server.remove(device.id) }
      }
      save(number)
    }

    let web = settings.web
    var addresses = web.listen.compactMap { RemoteAddress(host: $0.host, port: $0.port) }
    let gates = servers.values.map { $0.gate }
    do {
      listener = try makeListener(addresses, gates: gates)
    } catch where !web.isListenGiven {
      // The usual addresses leave out IPv6 on a computer without it.
      addresses = addresses.filter { $0.bytes?.count == 4 }
      listener = try makeListener(addresses, gates: gates)
      log.notice("The web page listens on IPv4 only, since this computer has no IPv6")
    }
    ports = listener?.ports ?? []
    refreshHosts(Date())
    sweeper = Task { [weak self] in
      while !Task.isCancelled {
        guard (try? await Task.sleep(for: .seconds(30))) != nil else { return }
        await self?.sweep()
      }
    }
    let certificate = web.certificate == nil ? "the server's own certificate, which browsers warn about" : "the certificate of the settings"
    log.notice("The web page listens on port \(self.ports.first ?? web.port, privacy: .public), with \(certificate, privacy: .public)")
  }

  private func makeListener(_ addresses: [RemoteAddress], gates: [RemoteGate]) throws -> SocketListener {
    let connections = self.connections
    return try SocketListener(
      web: context, addresses: addresses,
      admits: { address in
        // Whom remote control's reach lets in, while no failed try of theirs makes them wait.
        guard gates.allSatisfy({ $0.allows(address) }) else { return false }
        return connections.open(address.host)
      },
      finished: { address, succeeded in
        // A browser that doesn't trust the certificate yet ends the handshake, which is no failure of anyone's.
        if !succeeded { connections.close(address.host) }
      },
      take: { [weak self] stream in
        if let self {
          await WebConnection.serve(stream, page: self)
        } else {
          stream.close()
        }
        connections.close(stream.address?.host)
      })
  }

  /// Ends every socket, stops listening, and waits until the sign-ins are saved.
  func stop() async {
    guard !isStopped else { return }
    isStopped = true
    listener?.stop()
    sweeper?.cancel()
    for links in sockets.values {
      for link in links { link.end(.shutdown) }
    }
    sockets = [:]
    for number in people.keys where people[number]?.isUseUnsaved == true { save(number) }
    for task in saving.values { await task.value }
  }

  // MARK: Requests

  /// What a request gets, after the rules of "Headers".
  func handle(_ head: HTTPRequestHead, body: Data, peer: RemoteAddress?) async -> WebOutcome {
    let now = Date()
    if now.timeIntervalSince(lastHosts) > 30 { refreshHosts(now) }
    let host: String
    switch rules.check(method: head.method, headers: head.headers, isUpgrade: head.path == "/api/socket") {
    case .allowed(let allowed): host = allowed
    case .refused(.method):
      return .answer(WebAnswer.error(405, "invalid", "The page only sends GET, HEAD and POST.", host: nil, headers: ["Allow: GET, HEAD, POST"]))
    case .refused:
      return .answer(WebAnswer.error(403, "forbidden", "That request doesn't come from Swirl Server's own page.", host: nil))
    }
    if head.path.hasPrefix("/api/") { return await api(head, body: body, host: host, peer: peer, now: now) }
    if head.path.hasPrefix("/play/") { return await play(head, host: host, peer: peer, now: now) }
    guard head.method == "GET" || head.method == "HEAD" else { return .answer(WebAnswer.error(405, "invalid", "Files are only read.", host: host)) }
    return .answer(file(head, host: host))
  }

  private func file(_ head: HTTPRequestHead, host: String) -> WebAnswer {
    guard let found = files.answer(path: head.path, ifNoneMatch: head.headers["if-none-match"]) else {
      return WebAnswer(status: 404, type: "text/plain; charset=utf-8", body: Data("Not Found\n".utf8), host: host)
    }
    var answer = WebAnswer(
      status: found.status, type: found.file.type, body: found.status == 304 ? Data() : found.file.data, cache: WebFiles.cacheControl(for: head.path), host: host)
    if !found.file.hash.isEmpty { answer.headers.append("ETag: \(found.file.etag)") }
    return answer
  }

  private func api(_ head: HTTPRequestHead, body: Data, host: String, peer: RemoteAddress?, now: Date) async -> WebOutcome {
    let address = "address " + (peer?.host ?? "?")
    switch (head.method, head.path) {
    case ("GET", "/api/session"), ("HEAD", "/api/session"): return .answer(await currentSession(head, host: host, now: now))
    case ("GET", "/api/socket"): return await socket(head, host: host, peer: peer, now: now)
    case ("POST", _): break
    default: return .answer(WebAnswer.error(404, "invalid", "There's no such request.", host: host))
    }
    guard let request = try? JSONValue(parsing: body, depth: 16), request.objectValue != nil else {
      return .answer(WebAnswer.error(400, "invalid", "The request isn't a JSON object.", host: host))
    }
    let answer: WebAnswer
    switch head.path {
    case "/api/invite": answer = takeInvitation(request, host: host, address: address, now: now)
    case "/api/passkey/register-options": answer = registrationOptions(request, host: host, now: now)
    case "/api/passkey/register": answer = await registerPasskey(request, host: host, address: address, now: now)
    case "/api/password/register": answer = await registerPassword(request, host: host, address: address, now: now)
    case "/api/passkey/options": answer = signInOptions(host: host, now: now)
    case "/api/passkey/sign-in": answer = await signInWithPasskey(request, host: host, address: address, now: now)
    case "/api/password/sign-in": answer = await signInWithPassword(request, host: host, address: address)
    case "/api/sign-out": answer = signOut(head, request, host: host)
    default: answer = WebAnswer.error(404, "invalid", "There's no such request.", host: host)
    }
    return .answer(answer)
  }

  private func waitAnswer(_ seconds: Int, host: String) -> WebAnswer {
    WebAnswer.error(429, "wait", "Too many tries. Try again in \(seconds) seconds.", host: host, retryAfter: seconds)
  }

  // MARK: Invitations

  /// Opens an invitation for one of a person's browsers, which ends any other: the link with its secret in the fragment, the
  /// code, and when both stop working.
  func invite(person number: Int, rights: RemoteRight, name: String?) -> (link: String, code: String, expires: Date)? {
    guard !isStopped, people[number] != nil else { return nil }
    let suggested = name.flatMap { WebNames.isValid($0) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
    let invitation = invitations.make(person: number, rights: rights.rawValue, name: suggested, now: Date())
    log.notice("An invitation for a browser of user \(number, privacy: .public) is open for five minutes")
    return (pageAddress() + "/#invite=" + invitation.secret, invitation.code, invitation.expires)
  }

  /// `swirl-server invite` through remote control's socket: `invite` {user, rights} is answered `invited` {link, code, expires,
  /// user, rights}, or `problem` {message}.
  func invite(_ request: ControlRequest) -> Data {
    let named = request.user.flatMap { name in people.values.first { $0.name == name } }
    let chosen = named ?? (request.user == nil && people.count == 1 ? people.values.first : nil)
    guard let person = chosen else {
      let names = people.values.sorted { $0.number < $1.number }.map(\.name).joined(separator: ", ")
      let message =
        request.user.map { "There's no user \($0) in the settings file. The users are: \(names)." }
        ?? "Whose browser? swirl-server invite NAME, with one of: \(names)."
      return ControlConnection.frame("problem", ["message": message])
    }
    guard let rights = RemoteRight(rawValue: request.rights ?? settings.remote.rights) else {
      return ControlConnection.frame("problem", ["message": "Rights are one of look, add, control and manage."])
    }
    guard let made = invite(person: person.number, rights: rights, name: request.name) else {
      return ControlConnection.frame("problem", ["message": "The server is stopping."])
    }
    return ControlConnection.frame(
      "invited",
      ["link": made.link, "code": made.code, "expires": made.expires.timeIntervalSince1970, "user": person.name, "rights": rights.rawValue])
  }

  /// `POST /api/invite`: the link's secret or the typed code, once.
  private func takeInvitation(_ request: JSONValue, host: String, address: String, now: Date) -> WebAnswer {
    if let seconds = waits.retryAfter([address], now: now) { return waitAnswer(seconds, host: host) }
    let secret = request["secret"]?.stringValue, code = request["code"]?.stringValue
    guard (secret == nil) != (code == nil), (secret ?? code ?? "").utf8.count <= 64 else {
      return WebAnswer.error(400, "invalid", "An invitation has its secret or its code.", host: host)
    }
    let deviceName = String((request["device"]?["name"]?.stringValue ?? "").prefix(128))
    switch invitations.take(secret: secret, code: code, deviceName: deviceName, now: now) {
    case .expired:
      waits.failed(address, now: now)
      return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host)
    case .wrong:
      waits.failed(address, now: now)
      return WebAnswer.error(401, "wrong", "That isn't the invitation's code.", host: host)
    case .taken(let token, let setup):
      waits.succeeded(address)
      guard let person = people[setup.person] else {
        _ = invitations.finish(token)
        return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host)
      }
      let taken = takenNames()
      let name = setup.name.flatMap { taken.contains(WebNames.key($0)) ? nil : $0 } ?? WebNames.suggestion(for: person.name, taken: taken)
      log.notice("An invitation of user \(setup.person, privacy: .public) was taken: the browser has ten minutes to set itself up")
      let answer: JSONValue = [
        "invite": .string(token), "person": .string(person.name), "name": .string(name), "rights": .string(setup.rights),
        "expires": .integer(Int64(setup.expires.timeIntervalSince1970)), "passkeys": .bool(WebRules.isName(host)),
        "totp": ["secret": .string(Base32.encode(setup.totp)), "uri": .string(TOTP.uri(name: name, secret: setup.totp))],
      ]
      return WebAnswer.json(200, answer, host: host)
    }
  }

  /// The names that password sign-ins have, as they're compared.
  private func takenNames() -> Set<String> {
    Set(people.values.flatMap { $0.signIns.devices.compactMap { $0.password.map { WebNames.key($0.name) } } })
  }

  // MARK: Passkeys

  /// `POST /api/passkey/register-options`: what `navigator.credentials.create()` needs for the setup's web device.
  private func registrationOptions(_ request: JSONValue, host: String, now: Date) -> WebAnswer {
    guard let token = request["invite"]?.stringValue, var setup = invitations.setup(token, now: now), let person = people[setup.person] else {
      return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host)
    }
    guard WebRules.isName(host) else { return Self.needsName(host) }
    let challenge = WebRandom.bytes(32)
    setup.challenge = challenge
    setup.challengeHost = host
    setup.challengeExpires = now.addingTimeInterval(WebChallenges.lifetime)
    invitations.update(token, setup)
    let label = person.name.isEmpty ? "Swirl" : person.name
    let options: JSONValue = [
      "rp": ["id": .string(WebRules.name(of: host)), "name": .string(settings.name)],
      "user": ["id": .string(Base64URL.encode(Self.handle(setup.device))), "name": .string(label), "displayName": .string(label)],
      "challenge": .string(Base64URL.encode(challenge)),
      "pubKeyCredParams": .array(WebAuthn.algorithms.map { JSONValue.object(["type": .string("public-key"), "alg": .integer(Int64($0))]) }),
      "timeout": .integer(Int64(WebChallenges.lifetime * 1000)),
      // A new device has none yet, so its own can't be made twice.
      "excludeCredentials": .array([]),
      "authenticatorSelection": ["residentKey": "required", "requireResidentKey": true, "userVerification": "required"],
      "attestation": "none",
    ]
    return WebAnswer.json(200, ["publicKey": options], host: host)
  }

  /// `POST /api/passkey/register`: the new passkey, checked against the setup's challenge, which works once.
  private func registerPasskey(_ request: JSONValue, host: String, address: String, now: Date) async -> WebAnswer {
    guard let token = request["invite"]?.stringValue, var setup = invitations.setup(token, now: now) else {
      return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host)
    }
    guard let challenge = setup.challenge, let expires = setup.challengeExpires, setup.challengeHost == host else {
      return WebAnswer.error(401, "expired", "That took too long. Try again.", host: host)
    }
    setup.challenge = nil
    setup.challengeHost = nil
    setup.challengeExpires = nil
    invitations.update(token, setup)
    guard expires > now else { return WebAnswer.error(401, "expired", "That took too long. Try again.", host: host) }
    guard let credential = WebCredential(request["credential"]), let attestation = credential.attestationObject else {
      waits.failed(address, now: now)
      return WebAnswer.error(400, "invalid", "That isn't a passkey's answer.", host: host)
    }
    let passkey: WebAuthn.Passkey
    do throws(WebAuthn.Failure) {
      passkey = try WebAuthn.register(
        clientDataJSON: credential.clientDataJSON, attestationObject: attestation, transports: credential.transports, challenge: challenge,
        party: Self.party(host), now: now)
    } catch {
      waits.failed(address, now: now)
      return Self.failureAnswer(error, host: host)
    }
    guard passkey.id == credential.rawId else {
      waits.failed(address, now: now)
      return WebAnswer.error(400, "invalid", "That isn't a passkey's answer.", host: host)
    }
    guard locatePasskey(passkey.id) == nil else {
      return WebAnswer.error(400, "invalid", "This passkey belongs to another browser of the server already.", host: host)
    }
    guard let finished = invitations.finish(token) else { return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host) }
    return await create(finished, passkey: passkey, password: nil, host: host, now: now)
  }

  /// `POST /api/passkey/options`: a challenge for any of the server's passkeys, which the browser offers by itself.
  private func signInOptions(host: String, now: Date) -> WebAnswer {
    guard WebRules.isName(host) else { return Self.needsName(host) }
    let challenge = challenges.make(now: now)
    let options: JSONValue = [
      "challenge": .string(Base64URL.encode(challenge)), "rpId": .string(WebRules.name(of: host)), "allowCredentials": .array([]),
      "userVerification": "required", "timeout": .integer(Int64(WebChallenges.lifetime * 1000)),
    ]
    return WebAnswer.json(200, ["publicKey": options], host: host)
  }

  /// `POST /api/passkey/sign-in`.
  private func signInWithPasskey(_ request: JSONValue, host: String, address: String, now: Date) async -> WebAnswer {
    if let seconds = waits.retryAfter([address], now: now) { return waitAnswer(seconds, host: host) }
    guard WebRules.isName(host) else { return Self.needsName(host) }
    // The page names no passkey beforehand, so the passkey has to say whose it is (WebAuthn §7.2, step 6).
    guard let credential = WebCredential(request["credential"]), let authenticatorData = credential.authenticatorData,
      let signature = credential.signature, let userHandle = credential.userHandle, let challenge = WebCredential.challenge(in: credential.clientDataJSON)
    else {
      waits.failed(address, now: now)
      return WebAnswer.error(400, "invalid", "That isn't a passkey's answer.", host: host)
    }
    guard challenges.take(challenge, now: now) else { return WebAnswer.error(401, "expired", "That took too long. Try again.", host: host) }
    guard let place = locatePasskey(credential.rawId), let person = people[place.person] else {
      waits.failed(address, now: now)
      return WebAnswer.error(401, "wrong", "This passkey isn't one of the server's.", host: host)
    }
    let credentials = person.signIns.devices[place.device]
    let passkey = credentials.passkeys[place.passkey]
    let counter: UInt32
    do throws(WebAuthn.Failure) {
      counter = try WebAuthn.signIn(
        clientDataJSON: credential.clientDataJSON, authenticatorData: authenticatorData, signature: signature, userHandle: userHandle,
        expectedUser: Self.handle(credentials.device), challenge: challenge, party: Self.party(host), passkey: passkey)
    } catch {
      waits.failed(address, now: now)
      return Self.failureAnswer(error, host: host)
    }
    var changed = person
    changed.signIns.devices[place.device].passkeys[place.passkey].signCount = counter
    people[place.person] = changed
    waits.succeeded(address)
    return await signedIn(person: place.person, device: credentials.device, host: host, now: now)
  }

  /// Where a passkey is: its person, its web device and its place among the device's passkeys.
  private func locatePasskey(_ id: Data) -> (person: Int, device: Int, passkey: Int)? {
    for (number, person) in people {
      for (index, credentials) in person.signIns.devices.enumerated() {
        if let place = credentials.passkeys.firstIndex(where: { $0.id == id }) { return (number, index, place) }
      }
    }
    return nil
  }

  private static func party(_ host: String) -> WebAuthn.Party { WebAuthn.Party(id: WebRules.name(of: host), origin: "https://" + host) }

  /// A web device's id as its passkeys' user handle: its 16 bytes.
  static func handle(_ device: UUID) -> Data { withUnsafeBytes(of: device.uuid) { Data($0) } }

  private static func failureAnswer(_ failure: WebAuthn.Failure, host: String) -> WebAnswer {
    switch failure {
    case .invalid: WebAnswer.error(400, "invalid", "That isn't a passkey's answer.", host: host)
    case .wrong: WebAnswer.error(401, "wrong", "The passkey didn't prove itself.", host: host)
    case .expired: WebAnswer.error(401, "expired", "That took too long. Try again.", host: host)
    }
  }

  private static func needsName(_ host: String) -> WebAnswer {
    WebAnswer.error(400, "invalid", "Passkeys need the server's name, not an address: use the password and the code here.", host: host)
  }

  // MARK: Passwords

  /// `POST /api/password/register`: a name, a password of at least 10 characters, and a code that proves the authenticator
  /// app has the setup's secret.
  private func registerPassword(_ request: JSONValue, host: String, address: String, now: Date) async -> WebAnswer {
    guard let token = request["invite"]?.stringValue, let setup = invitations.setup(token, now: now) else {
      return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host)
    }
    if let seconds = waits.retryAfter([address], now: now) { return waitAnswer(seconds, host: host) }
    guard let typed = request["name"]?.stringValue, WebNames.isValid(typed), let password = request["password"]?.stringValue,
      WebPasswords.isAcceptable(password), let code = request["code"]?.stringValue
    else {
      return WebAnswer.error(400, "invalid", "The sign-in needs a name and a password of at least \(WebPasswords.minimum) characters.", host: host)
    }
    let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !takenNames().contains(WebNames.key(name)) else {
      return WebAnswer.error(400, "invalid", "Another sign-in has this name already: choose another.", host: host)
    }
    guard let step = TOTP.check(code, secret: setup.totp, at: now, after: nil) else {
      waits.failed(address, now: now)
      return WebAnswer.error(401, "wrong", "That isn't the code the authenticator app shows now.", host: host)
    }
    guard let made = await WebPasswordHash.make(password) else {
      return WebAnswer.error(503, "busy", "The server checks many passwords right now. Try again in a moment.", host: host, retryAfter: 5)
    }
    // While the password was hashed, the setup may have been used, or the name taken.
    guard !takenNames().contains(WebNames.key(name)) else {
      return WebAnswer.error(400, "invalid", "Another sign-in has this name already: choose another.", host: host)
    }
    guard let finished = invitations.finish(token) else { return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host) }
    let signIn = WebSignIns.PasswordSignIn(
      name: name, salt: made.salt, hash: made.hash, logN: WebPasswordHash.logN, r: WebPasswordHash.r, p: WebPasswordHash.p, totp: finished.totp,
      lastStep: step)
    return await create(finished, passkey: nil, password: signIn, host: host, now: now)
  }

  /// `POST /api/password/sign-in`: a wrong name, password or code get the same answer after the same time.
  private func signInWithPassword(_ request: JSONValue, host: String, address: String) async -> WebAnswer {
    let started = ContinuousClock.now
    let now = Date()
    guard let typed = request["name"]?.stringValue, typed.utf8.count <= 4 * WebNames.limit, let password = request["password"]?.stringValue,
      password.utf8.count <= WebPasswords.maximumBytes, let code = request["code"]?.stringValue, code.utf8.count <= 16
    else {
      return WebAnswer.error(400, "invalid", "A sign-in has a name, a password and a code.", host: host)
    }
    let key = WebNames.key(typed)
    let nameKey = "name " + key
    if let seconds = waits.retryAfter([address, nameKey], now: now) { return waitAnswer(seconds, host: host) }
    // One try at a time for an address and for a name, so that guesses can't run side by side before the first one counts.
    guard !checking.contains(address), !checking.contains(nameKey) else { return waitAnswer(1, host: host) }
    checking.insert(address)
    checking.insert(nameKey)
    defer {
      checking.remove(address)
      checking.remove(nameKey)
    }
    let found = locatePassword(key)
    let signIn = found.flatMap { people[$0.person]?.signIns.devices[$0.device].password }
    let matches = await WebPasswordHash.check(password, against: signIn)
    // The code is checked here, with the step that worked last as it is now, so that a code works once even for two tries at once.
    var device: (person: Int, id: UUID)?
    if matches == true, let signIn, let place = locatePassword(key), var person = people[place.person],
      let current = person.signIns.devices[place.device].password, current.hash == signIn.hash
    {
      if let step = TOTP.check(code, secret: current.totp, at: Date(), after: current.lastStep) {
        person.signIns.devices[place.device].password?.lastStep = step
        people[place.person] = person
        device = (place.person, person.signIns.devices[place.device].device)
      }
    } else {
      _ = TOTP.check(code, secret: WebPasswordHash.nobodysCode, at: Date(), after: nil)
    }
    try? await Task.sleep(until: started + Self.signInTime, clock: .continuous)
    guard matches != nil else {
      return WebAnswer.error(503, "busy", "The server checks many passwords right now. Try again in a moment.", host: host, retryAfter: 5)
    }
    let after = Date()
    guard let device else {
      waits.failed(address, now: after)
      waits.failed(nameKey, now: after)
      return WebAnswer.error(401, "wrong", "The name, password or code isn't right.", host: host)
    }
    waits.succeeded(address)
    waits.succeeded(nameKey)
    save(device.person)
    return await signedIn(person: device.person, device: device.id, host: host, now: after)
  }

  private func locatePassword(_ key: String) -> (person: Int, device: Int)? {
    for (number, person) in people {
      if let index = person.signIns.devices.firstIndex(where: { $0.password.map { WebNames.key($0.name) == key } ?? false }) { return (number, index) }
    }
    return nil
  }

  // MARK: Sessions

  /// A new web device from a setup, with its passkey or its password, and its first session.
  private func create(_ setup: WebInvitations.Setup, passkey: WebAuthn.Passkey?, password: WebSignIns.PasswordSignIn?, host: String, now: Date) async -> WebAnswer {
    guard let person = people[setup.person] else { return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host) }
    let rights = RemoteRight(rawValue: setup.rights) ?? .look
    let name = setup.deviceName.isEmpty ? "Browser" : setup.deviceName
    let device = await person.server.addDevice(id: setup.device, name: name, system: Self.system, app: Self.app, rights: rights)
    guard var current = people[setup.person] else { return WebAnswer.error(401, "expired", "This invitation has expired. Ask for a new one.", host: host) }
    current.signIns.devices.append(WebSignIns.Credentials(device: device.id, passkeys: passkey.map { [$0] } ?? [], password: password))
    people[setup.person] = current
    devices.insert(device.id)
    log.notice("A browser of user \(setup.person, privacy: .public) was set up with \(passkey == nil ? "a password and a code" : "a passkey", privacy: .public)")
    return sessionAnswer(person: setup.person, device: device, token: makeSession(person: setup.person, device: device.id, now: now), now: now, host: host)
  }

  /// A session for a web device that proved who it is, if it's still paired.
  private func signedIn(person number: Int, device id: UUID, host: String, now: Date) async -> WebAnswer {
    guard let server = people[number]?.server, let device = await server.pairedDevices.first(where: { $0.id == id }),
      people[number]?.signIns.devices.contains(where: { $0.device == id }) == true
    else {
      return WebAnswer.error(401, "wrong", "This browser was removed from the server. Ask for a new invitation.", host: host)
    }
    return sessionAnswer(person: number, device: device, token: makeSession(person: number, device: id, now: now), now: now, host: host)
  }

  /// A new session's cookie. A web device has at most 16 sessions; more push out the oldest, whose sockets end.
  private func makeSession(person number: Int, device: UUID, now: Date) -> String {
    let token = WebCookie.token()
    guard var person = people[number] else { return token }
    let hash = WebCookie.hash(token)
    person.signIns.sessions.append(WebSignIns.Session(hash: hash, device: device, created: now, lastUsed: now))
    let own = person.signIns.sessions.filter { $0.device == device }.sorted { $0.lastUsed < $1.lastUsed }
    for old in own.prefix(max(own.count - WebSessionTime.perDevice, 0)) {
      person.signIns.sessions.removeAll { $0.hash == old.hash }
      endSockets(old.hash, .expired)
    }
    people[number] = person
    save(number)
    return token
  }

  /// The session a request's cookie stands for, while it lasts and its web device is paired. Its use is noted, and one that
  /// ended goes, with its sockets.
  private func session(_ head: HTTPRequestHead, now: Date) async -> Found? {
    guard let token = WebCookie.token(in: head.headers["cookie"]) else { return nil }
    let hash = WebCookie.hash(token)
    guard let (number, session) = locateSession(hash), let server = people[number]?.server else { return nil }
    guard WebSessionTime.end(created: session.created, used: session.lastUsed) > now else {
      endSession(hash, of: number, .expired)
      return nil
    }
    let device = await server.pairedDevices.first { $0.id == session.device }
    // While the server was asked, the session may have ended.
    guard let (_, current) = locateSession(hash) else { return nil }
    guard let device, people[number]?.signIns.devices.contains(where: { $0.device == device.id }) == true else {
      endSession(hash, of: number, .removed)
      return nil
    }
    var used = current
    if now.timeIntervalSince(current.lastUsed) > 60 {
      used.lastUsed = now
      update(used, of: number)
    }
    return Found(person: number, token: token, session: used, device: device)
  }

  private func locateSession(_ hash: Data) -> (Int, WebSignIns.Session)? {
    for (number, person) in people {
      if let session = person.signIns.sessions.first(where: { $0.hash == hash }) { return (number, session) }
    }
    return nil
  }

  private func update(_ session: WebSignIns.Session, of number: Int) {
    guard var person = people[number], let index = person.signIns.sessions.firstIndex(where: { $0.hash == session.hash }) else { return }
    person.signIns.sessions[index] = session
    person.isUseUnsaved = true
    people[number] = person
  }

  private func endSession(_ hash: Data, of number: Int, _ reason: ByeReason) {
    guard var person = people[number] else { return }
    person.signIns.sessions.removeAll { $0.hash == hash }
    people[number] = person
    endSockets(hash, reason)
    save(number)
  }

  private func endSockets(_ hash: Data, _ reason: ByeReason) {
    for link in sockets.removeValue(forKey: hash) ?? [] { link.end(reason) }
  }

  /// The answer that's "a session": the person, the web device, when the session ends and the server, with the cookie.
  private func sessionAnswer(person number: Int, device: RemoteDevice, token: String, now: Date, host: String) -> WebAnswer {
    let hash = WebCookie.hash(token)
    let session = people[number]?.signIns.sessions.first { $0.hash == hash }
    let created = session?.created ?? now, used = session?.lastUsed ?? now
    return WebAnswer.json(
      200, sessionJSON(person: number, device: device, ends: WebSessionTime.end(created: created, used: used)), host: host,
      headers: ["Set-Cookie: " + WebCookie.header(token, maxAge: WebSessionTime.maxAge(created: created, used: used, now: now))])
  }

  private func sessionJSON(person number: Int, device: RemoteDevice, ends: Date) -> JSONValue {
    [
      "person": .string(people[number]?.name ?? ""),
      "device": ["id": .string(device.id.uuidString), "name": .string(device.name), "rights": .string(device.rights.rawValue)],
      "expires": .integer(Int64(ends.timeIntervalSince1970)),
      "server": ["id": .string(serverID), "name": .string(settings.name), "version": .string(Version.number)],
    ]
  }

  /// `GET /api/session`. The cookie is set again with what's left of the session, so that the browser keeps it as long as the
  /// server does.
  private func currentSession(_ head: HTTPRequestHead, host: String, now: Date) async -> WebAnswer {
    guard let found = await session(head, now: now) else {
      let forget = WebCookie.token(in: head.headers["cookie"]) == nil ? [] : ["Set-Cookie: " + WebCookie.expired]
      return WebAnswer.json(401, ["passkeys": .bool(WebRules.isName(host))], host: host, headers: forget)
    }
    return sessionAnswer(person: found.person, device: found.device, token: found.token, now: now, host: host)
  }

  /// `POST /api/sign-out`: the session ends, or with `everywhere` every session of the web device, and their sockets with it.
  private func signOut(_ head: HTTPRequestHead, _ request: JSONValue, host: String) -> WebAnswer {
    if let token = WebCookie.token(in: head.headers["cookie"]), let (number, session) = locateSession(WebCookie.hash(token)) {
      if request["everywhere"]?.boolValue == true {
        let all = people[number]?.signIns.sessions.filter { $0.device == session.device } ?? []
        for each in all { endSession(each.hash, of: number, .expired) }
      } else {
        endSession(session.hash, of: number, .expired)
      }
    }
    return WebAnswer(status: 204, headers: ["Set-Cookie: " + WebCookie.expired, "Clear-Site-Data: \"cache\", \"storage\""], host: host)
  }

  // MARK: The socket

  /// `GET /api/socket`: the upgrade, for a session only. The link says the web device's key, which only this server hands out,
  /// so `RemoteServer` greets it as that device.
  private func socket(_ head: HTTPRequestHead, host: String, peer: RemoteAddress?, now: Date) async -> WebOutcome {
    let accept: String
    do {
      accept = try WebSocket.accept(method: head.method, headers: head.headers)
    } catch WebSocket.Refusal.version {
      return .answer(WebAnswer.error(426, "invalid", "The page speaks WebSocket version 13.", host: host, headers: ["Sec-WebSocket-Version: 13"]))
    } catch {
      return .answer(WebAnswer.error(400, "invalid", "That isn't the page's socket.", host: host))
    }
    guard !isStopped, let found = await session(head, now: now), let server = people[found.person]?.server else {
      return .answer(WebAnswer.json(401, ["passkeys": .bool(WebRules.isName(host))], host: host))
    }
    let facts = LinkFacts(peerKey: found.device.key, ownKey: serverKey, binding: WebRandom.bytes(32), address: peer)
    let response =
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n"
      + "Sec-WebSocket-Protocol: \(WebSocket.subprotocol)\r\nCache-Control: no-store\r\n\r\n"
    return .socket(WebSocketStart(person: found.person, server: server, facts: facts, session: found.session.hash, response: Data(response.utf8)))
  }

  /// Whether a socket may begin: its session is still there. It ends with the session.
  func opened(_ link: WebSocketLink) -> Bool {
    guard !isStopped, people[link.person]?.signIns.sessions.contains(where: { $0.hash == link.session }) == true else { return false }
    sockets[link.session, default: []].append(link)
    return true
  }

  func closed(_ link: WebSocketLink) {
    sockets[link.session]?.removeAll { $0 === link }
    if sockets[link.session]?.isEmpty == true { sockets[link.session] = nil }
  }

  // MARK: Playing

  /// `/play/<secret>/<name>` on the web port: the session's cookie and the secret of one of its person's files.
  private func play(_ head: HTTPRequestHead, host: String, peer: RemoteAddress?, now: Date) async -> WebOutcome {
    guard head.method == "GET" || head.method == "HEAD" else { return .answer(WebAnswer.error(405, "invalid", "Files are only read.", host: host)) }
    guard let found = await session(head, now: now) else { return .answer(WebAnswer.error(401, "expired", "Sign in again to play.", host: host)) }
    let parts = head.path.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
    let peerText = peer?.host ?? "?"
    guard parts.count >= 3, let server = hostBox.value, let link = await server.open(String(parts[2]), peer: peerText), link.user == found.person else {
      return .answer(WebAnswer(status: 404, type: "text/plain; charset=utf-8", body: Data("Not Found\n".utf8), host: host))
    }
    return .play(WebPlayStart(head: head, peer: peerText, host: host, server: server))
  }

  // MARK: What the servers ask

  /// The calls that the web page's host answers for a person's server: `remote.invite` for every device that manages, and for
  /// web devices the addresses of the web port to play from, which `cloud.stopPlaying` turns back into the engine's own. Nil
  /// for everything else, which the engine answers.
  nonisolated func answer(_ call: RemoteCall, user: Int) async throws -> JSONValue? {
    if call.method == "remote.invite" {
      guard let rights = RemoteRight(rawValue: call.arguments["rights"]?.stringValue ?? "control") else { throw RemoteError.invalidArgument("rights") }
      guard let made = await invite(person: user, rights: rights, name: call.arguments["name"]?.stringValue) else { throw RemoteError.busy }
      return JSONValue.object(["link": .string(made.link), "code": .string(made.code), "expires": .integer(Int64(made.expires.timeIntervalSince1970))])
    }
    guard devices.contains(call.device.id), let host = hostBox.value else { return nil }
    switch call.method {
    case "torrent.streamURL", "media.playURL", "cloud.playURL":
      let value = try Self.unwrap(await host.engineCall(user: user, method: call.method, arguments: call.arguments.serialized))
      guard case .object(var members) = value, let url = members["url"]?.stringValue else { return value }
      guard let path = await host.webPlayPath(user: user, for: url) else {
        // A file that only the server has is read through the connection, as the apps read it: the engine, asked again, gives it
        // as a stream. A website's address stays as it is; the page doesn't play it.
        return RemoteStreamSource(url) == nil ? value : nil
      }
      members["url"] = .string(path)
      // What it converts to, as the apps are told (ServerConverter): none without FFmpeg's guard among the tools.
      let converts = settings.conversions > 0 && PlayServer.ffmpeg(settings.tools) != nil
      members["conversions"] = .array(converts ? PlayServer.profiles.map { JSONValue.string($0.name) } : [])
      return JSONValue.object(members)
    case "cloud.stopPlaying":
      guard let url = call.arguments["url"]?.stringValue, url.hasPrefix("/play/") else { return nil }
      let parts = url.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
      // An address that no longer works has nothing left to stop.
      guard parts.count >= 3, let link = await host.open(String(parts[2]), peer: "web " + call.device.id.uuidString), link.user == user else { return JSONValue.null }
      var arguments = call.arguments.objectValue ?? [:]
      arguments["url"] = .string(link.target)
      return try Self.unwrap(await host.engineCall(user: user, method: call.method, arguments: JSONValue.object(arguments).serialized))
    default:
      return nil
    }
  }

  /// A person's server's handler: what the web page answers first, then the engine.
  static func handler(_ web: WebPage?, _ engine: @escaping RemoteHandler, user: Int) -> RemoteHandler {
    guard let web else { return engine }
    return { call in
      if call.method == "remote.invite" || web.devices.contains(call.device.id), let answer = try await web.answer(call, user: user) { return answer }
      return try await engine(call)
    }
  }

  /// The value of an answer as the bridge gives it, or the error it carries.
  static func unwrap(_ answer: Data) throws -> JSONValue {
    guard let envelope = try? JSONValue(parsing: answer), envelope.objectValue != nil else { throw RemoteFailure(RemoteError.invalidMessage) }
    if let error = envelope["error"] {
      throw RemoteFailure(
        code: String((error["code"]?.stringValue ?? "failed").prefix(64)), message: error["message"]?.stringValue ?? "", detail: error["detail"]?.stringValue)
    }
    return envelope["ok"] ?? .null
  }

  /// A person's paired devices changed: the passkeys, password and sessions of a web device that's gone go too, with its sockets.
  func devicesChanged(person number: Int) async {
    guard let server = people[number]?.server else { return }
    // What was there before asking: a web device that's made meanwhile is in the server's list before it's here.
    let before = Set(people[number]?.signIns.devices.map(\.device) ?? [])
    let paired = Set(await server.pairedDevices.map(\.id))
    let gone = before.subtracting(paired)
    guard !gone.isEmpty, var person = people[number] else { return }
    let ended = person.signIns.sessions.filter { gone.contains($0.device) }.map(\.hash)
    person.signIns.devices.removeAll { gone.contains($0.device) }
    person.signIns.sessions.removeAll { gone.contains($0.device) }
    people[number] = person
    for id in gone { devices.remove(id) }
    for hash in ended { endSockets(hash, .removed) }
    save(number)
    log.notice("A browser of user \(number, privacy: .public) was removed: its passkeys, password and sessions are gone")
  }

  // MARK: Keeping

  /// Ends what's old every 30 seconds: invitations, challenges and sessions, and notes that open sockets use their session.
  private func sweep() {
    guard !isStopped else { return }
    let now = Date()
    invitations.sweep(now: now)
    challenges.sweep(now: now)
    refreshHosts(now)
    for number in people.keys.sorted() {
      guard var person = people[number] else { continue }
      var ended: [Data] = []
      for index in person.signIns.sessions.indices {
        let session = person.signIns.sessions[index]
        if WebSessionTime.end(created: session.created, used: session.lastUsed) <= now {
          ended.append(session.hash)
        } else if sockets[session.hash] != nil, now.timeIntervalSince(session.lastUsed) > 60 {
          person.signIns.sessions[index].lastUsed = now
          person.isUseUnsaved = true
        }
      }
      person.signIns.sessions.removeAll { ended.contains($0.hash) }
      people[number] = person
      for hash in ended { endSockets(hash, .expired) }
      // When a session was last used only needs to be right to about ten minutes.
      if !ended.isEmpty || (person.isUseUnsaved && now.timeIntervalSince(person.lastSave) > 600) { save(number) }
    }
  }

  /// Saves a person's sign-ins off the actor, one after another.
  private func save(_ number: Int) {
    guard var person = people[number], person.canSave else { return }
    person.isUseUnsaved = false
    person.lastSave = Date()
    people[number] = person
    let snapshot = person.signIns, file = person.file, previous = saving[number]
    saving[number] = Task.detached {
      await previous?.value
      do {
        try file.save(snapshot)
      } catch {
        Logger(subsystem: "Swirl", category: "Web").error(
          "The web page's sign-ins of user \(number, privacy: .public) can't be saved: \(error, privacy: .private)")
      }
    }
  }

  // MARK: Names

  /// The Host headers that are the server's own: the names of the settings, the computer's name, the home network's name of
  /// remote control's announcement, `localhost`, and every address of the computer, each with the port it listens on.
  private func refreshHosts(_ now: Date) {
    lastHosts = now
    var names = settings.web.names + ["localhost", "127.0.0.1", "::1"]
    if let name = WebHosts.hostName() {
      names.append(name)
      if !name.contains(".") { names.append(name + ".local") }
    }
    if settings.remote.isEnabled, settings.remote.announce { names.append("swirl-" + String(serverID.prefix(8)) + ".local") }
    names += WebHosts.addresses()
    rules = WebRules(hosts: WebRules.hosts(names: names, ports: ports.isEmpty ? [settings.web.port] : ports))
  }

  /// Where invitations send browsers: the first name of the settings, or else the computer's first address.
  private func pageAddress() -> String {
    let host = settings.web.names.first ?? WebHosts.addresses().first(where: { !$0.hasPrefix("127.") && $0 != "::1" }) ?? "localhost"
    let shown = host.contains(":") ? "[\(host)]" : host
    let port = ports.first ?? settings.web.port
    return port == 443 ? "https://\(shown)" : "https://\(shown):\(port)"
  }
}

/// A passkey's answer as the page sends it (`PublicKeyCredential.toJSON()`): binary members in base64url, each with a size limit.
struct WebCredential {
  let rawId: Data
  let clientDataJSON: Data
  let attestationObject: Data?
  let authenticatorData: Data?
  let signature: Data?
  let userHandle: Data?
  let transports: [String]

  init?(_ value: JSONValue?) {
    func bytes(_ member: JSONValue?, limit: Int) -> Data? {
      guard let text = member?.stringValue, text.utf8.count <= (limit * 4 + 2) / 3 + 1, let data = Base64URL.decode(text), data.count <= limit else { return nil }
      return data
    }
    guard let value, value["type"]?.stringValue == "public-key", let raw = bytes(value["rawId"], limit: 1023), !raw.isEmpty, let response = value["response"],
      let client = bytes(response["clientDataJSON"], limit: 16 << 10)
    else { return nil }
    // `id` is the same as `rawId`, where the browser sends it.
    if let id = value["id"]?.stringValue, Base64URL.decode(id) != raw { return nil }
    rawId = raw
    clientDataJSON = client
    attestationObject = bytes(response["attestationObject"], limit: 64 << 10)
    authenticatorData = bytes(response["authenticatorData"], limit: 16 << 10)
    signature = bytes(response["signature"], limit: 1024)
    userHandle = response["userHandle"].flatMap { $0.isNull ? nil : bytes($0, limit: 64) }
    transports = (response["transports"]?.arrayValue ?? []).prefix(16).compactMap(\.stringValue)
  }

  /// The challenge that the browser's client data names, to find the one it answers: base64url as WebAuthn writes it.
  static func challenge(in clientData: Data) -> Data? {
    guard let value = try? JSONValue(parsing: clientData, depth: 8), let text = value["challenge"]?.stringValue, text.utf8.count <= 64 else { return nil }
    return Base64URL.decode(text)
  }
}

/// Connections to the web port, in all and from each address, counted from before TLS to the end.
final class WebConnectionCount: Sendable {
  static let total = 256
  static let perAddress = 32

  private let counts = Mutex<[String: Int]>([:])

  func open(_ host: String) -> Bool {
    counts.withLock { counts in
      guard counts.values.reduce(0, +) < Self.total, counts[host, default: 0] < Self.perAddress else { return false }
      counts[host, default: 0] += 1
      return true
    }
  }

  func close(_ host: String?) {
    guard let host else { return }
    counts.withLock { counts in
      if let count = counts[host] { counts[host] = count > 1 ? count - 1 : nil }
    }
  }
}

/// The computer's own names and addresses, for the Host headers that are its own and for invitations.
enum WebHosts {
  static func hostName() -> String? {
    var buffer = [CChar](repeating: 0, count: 256)
    guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
    let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
    return name.isEmpty || name == "localhost" || name.utf8.count > 253 ? nil : name
  }

  /// IPv4 first, without IPv6's link-local addresses, which only work with an interface's name.
  static func addresses() -> [String] {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return [] }
    defer { freeifaddrs(list) }
    var four: [String] = [], six: [String] = []
    var next = list
    while let entry = next {
      next = entry.pointee.ifa_next
      guard let address = entry.pointee.ifa_addr else { continue }
      var text = [CChar](repeating: 0, count: 64)
      switch Int32(address.pointee.sa_family) {
      case AF_INET:
        var value = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
        guard inet_ntop(AF_INET, &value, &text, socklen_t(text.count)) != nil else { continue }
        four.append(Self.string(text))
      case AF_INET6:
        var value = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        let bytes = withUnsafeBytes(of: &value) { Array($0) }
        guard !(bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) else { continue }
        guard inet_ntop(AF_INET6, &value, &text, socklen_t(text.count)) != nil else { continue }
        six.append(Self.string(text))
      default: continue
      }
    }
    var seen = Set<String>()
    return (four + six).filter { seen.insert($0).inserted }
  }

  private static func string(_ buffer: [CChar]) -> String {
    String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}
