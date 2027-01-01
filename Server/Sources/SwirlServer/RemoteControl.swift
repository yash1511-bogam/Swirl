import Foundation
import Glibc
import OSLog
import RemoteKit
import ServerCore
import Synchronization
import TorrentCore

/// Remote control on Swirl Server (Docs/REMOTE.md "Linux"): a `RemoteServer` for each person, whose devices pair with that
/// person's engine and have rights of their own, behind one TLS listener with the server's key. Each connection goes to the
/// person whose device it is, or to the one whose pairing is open (`RemoteRoutes`). RemoteKit's `RemoteEngine` joins each server
/// to the person's engine through `ServerHost`, as on the Mac: calls once RemoteServer checked the rights and folders, events as
/// states, and addresses that only work on the server as streams through the connection.
actor RemoteControl: RemoteAttachment {
  private struct Person {
    let number: Int
    let name: String
    let server: RemoteServer
    let engine: RemoteEngine
    var configuration: RemoteServer.Configuration
  }

  /// A `swirl-server pair` that waits for the pairing it opened.
  private struct Waiter {
    let person: Int
    let connection: ControlConnection
    let secret: Data
    let expires: Date
  }

  static let playing: Set<String> = ["torrent.streamURL", "media.playURL", "cloud.playURL"]

  private let settings: ServerSettings
  private let identity: SocketIdentity
  /// Read on the threads that read the engines' messages.
  private nonisolated let engines = Mutex<[Int: RemoteEngine]>([:])
  private var people: [Int: Person] = [:]
  private var routes = RemoteRoutes()
  /// The pairing that each server said it opened last, by its secret, so that its end isn't taken for a newer one's.
  private var opened: [Int: Data] = [:]
  private var waiter: Waiter?
  private var listener: SocketListener?
  private var announcer: ServiceAnnouncer?
  private var control: ControlSocket?
  private var tasks: [Task<Void, Never>] = []
  private var isStopped = false
  /// The web page for browsers (WebPage.swift), whose devices are the servers' too.
  private let web: WebPage?
  private let log = Logger(subsystem: "Swirl", category: "Remote")

  /// Loads remote control's key, or makes it the first time (RemoteKeyFile), with the key of the saved passwords. It runs for
  /// `[remote]`, for `[web]`, or for both: the apps' TLS listener only with `[remote]`.
  init(settings: ServerSettings, serverKey: Data?) throws {
    self.settings = settings
    let key = try RemoteKeyFile.load(settings, serverKey: serverKey)
    do {
      identity = try SocketIdentity(key)
    } catch {
      throw ServerKey.Problem(description: "Remote control's TLS can't be set up: \(error)")
    }
    web = try settings.web.isEnabled ? WebPage(settings: settings, key: key, serverKey: serverKey) : nil
  }

  // MARK: Starting and stopping

  func start(_ host: any ServerHost) async throws {
    let remote = settings.remote
    let reach = RemoteReach(rawValue: remote.reach) ?? .homeNetwork
    let outside = remote.addresses.compactMap { RemoteAddress($0) }
    let service = remote.announce ? ServiceAnnouncer.instanceName(settings.name) : nil
    // The welcome and the QR code name only where the listener listens: on one address, only that one.
    var addresses = remote.listen.compactMap { RemoteAddress(host: $0.host, port: $0.port) }
    for person in host.people {
      guard let user = settings.users.first(where: { $0.number == person.number }) else { continue }
      let engine = RemoteEngine(dispatcher: Self.dispatcher(host, user: person.number), converter: host.converter)
      let configuration = RemoteServer.Configuration(
        name: settings.name, version: Version.number, port: remote.port, service: service, reach: reach, folders: person.folders,
        extraAddresses: outside, methods: web == nil ? nil : WebPage.methods, listening: addresses)
      let store = RemoteDeviceFile(url: URL(filePath: user.data + "/Remote Devices.json"))
      let server = RemoteServer(
        configuration: configuration, key: identity.key, store: store, handler: WebPage.handler(web, engine.handler, user: person.number))
      engine.attach(server)
      await server.start()
      let keys = Set(await server.pairedDevices.map(\.key))
      routes.update(person: person.number, keys: keys)
      people[person.number] = Person(number: person.number, name: person.name, server: server, engine: engine, configuration: configuration)
      engines.withLock { $0[person.number] = engine }
      let number = person.number
      tasks.append(
        Task { [weak self] in
          for await notice in server.notices { await self?.noticed(notice, from: number) }
        })
      // Every state as the engine has it, so that a device sees it at once when it connects.
      await host.watch(user: person.number, events: RemoteTopics.all, all: false)
    }
    // The web page's sign-ins and its port (WebPage.swift), for the same servers.
    try await web?.start(host: host, servers: people.mapValues { $0.server })
    do {
      control = try ControlSocket(path: ControlSocket.path(settings)) { [weak self] connection in self?.serve(connection) }
    } catch {
      log.error("swirl-server pair and devices can't reach the server: \(error.kindForLog, privacy: .public) \(error, privacy: .private)")
    }
    // Without [remote], only the web page and the control socket run, for swirl-server invite and devices.
    guard remote.isEnabled else { return }

    do {
      listener = try SocketListener(identity: identity, addresses: addresses, rules: rules())
    } catch where !remote.isListenGiven {
      // The usual addresses leave out IPv6 on a computer without it.
      addresses = addresses.filter { $0.bytes?.count == 4 }
      listener = try SocketListener(identity: identity, addresses: addresses, rules: rules())
      log.notice("Remote control listens on IPv4 only, since this computer has no IPv6")
      for number in people.keys {
        guard var person = people[number] else { continue }
        person.configuration.listening = addresses
        people[number] = person
        await person.server.update(person.configuration)
      }
    }
    let port = listener?.ports.first ?? remote.port
    if let service {
      do {
        let announcer = try ServiceAnnouncer(name: service, port: port, key: identity.key) { [weak self] name in
          Task { [weak self] in await self?.renamed(name) }
        }
        announcer.start()
        self.announcer = announcer
      } catch {
        log.notice("Remote control isn't announced in the home network (\(error.kindForLog, privacy: .public)): devices pair by the QR code or an address")
      }
    }
    let reachText = remote.reach == "homeNetwork" ? "the home network" : remote.reach == "homeAndVPN" ? "the home network and Tailscale" : "anywhere"
    log.notice("Remote control listens on port \(port, privacy: .public) for \(self.people.count, privacy: .public) people, from \(reachText, privacy: .public)")
  }

  func stop() async {
    guard !isStopped else { return }
    isStopped = true
    if let waiter {
      waiter.connection.send("ended", ["reason": "stopping"])
      waiter.connection.finish()
    }
    waiter = nil
    await web?.stop()
    control?.stop()
    listener?.stop()
    announcer?.stop()
    for person in people.values {
      await person.server.stop()
      person.engine.detach()
    }
    engines.withLock { $0 = [:] }
    for task in tasks { task.cancel() }
  }

  /// The listener's rules: every person's gate has to let an address start, so that waits and limits hold for the whole server,
  /// and any of them lets a key finish, since a key belongs to one person (`RemoteGates`).
  private func rules() -> SocketListener.Rules {
    let gates = RemoteGates(people.values.sorted { $0.number < $1.number }.map(\.server.gate))
    return SocketListener.Rules(
      admits: { gates.admits($0) }, accepts: { gates.accepts(key: $0) }, finished: { gates.finished($0, succeeded: $1) },
      take: { [weak self] link in
        guard let self else { return link.close() }
        await self.route(link)
      })
  }

  private func route(_ link: any RemoteLink) async {
    guard !isStopped, let number = routes.person(for: link.facts.peerKey) ?? people.keys.min(), let person = people[number] else { return link.close() }
    await person.server.accept(link)
  }

  // MARK: The engines

  nonisolated func event(user: Int, name: String, json: Data) { engines.withLock { $0[user] }?.event(name, json) }

  /// Calls go to the engine as it answers them, so that `RemoteEngine` makes streams through the connection of its addresses.
  private static func dispatcher(_ host: any ServerHost, user: Int) -> EngineDispatcher {
    { method, arguments in
      let answer = await host.engineCall(user: user, method: method, arguments: arguments)
      guard playing.contains(method) else { return answer }
      return await withPlayAddress(answer, host: host, user: user)
    }
  }

  /// A player that can't use the connection, such as a TV, gets the streaming address's link as well, where there is one.
  private static func withPlayAddress(_ answer: Data, host: any ServerHost, user: Int) async -> Data {
    guard let envelope = try? JSONValue(parsing: answer), case .object(var outer) = envelope, case .object(var ok)? = outer["ok"],
      let url = ok["url"]?.stringValue, let address = await host.playAddress(user: user, for: url)
    else { return answer }
    ok["playAddress"] = .string(address)
    outer["ok"] = .object(ok)
    return JSONValue.object(outer).serialized
  }

  // MARK: What the servers say

  private func noticed(_ notice: RemoteServer.Notice, from number: Int) async {
    guard let person = people[number] else { return }
    switch notice {
    case .devices(let list):
      let moved = routes.update(person: number, keys: Set(list.map(\.key)))
      await person.engine.devicesChanged(list)
      // A removed web device's passkeys, password and sessions go with it.
      await web?.devicesChanged(person: number)
      // A device belongs to one person: the one it paired with last.
      for (key, owner) in moved {
        guard let other = people[owner], let device = await other.server.pairedDevices.first(where: { $0.key == key }) else { continue }
        await other.server.remove(device.id)
      }
    case .connected(let devices):
      person.engine.setActive(!devices.isEmpty)
    case .pairingOpened(let invitation):
      opened[number] = invitation.link.secret
    case .paired(let device):
      log.notice("A device paired with user \(number, privacy: .public)")
      guard let waiter, waiter.person == number, opened[number] == waiter.secret else { return }
      waiter.connection.send("paired", ["name": device.name, "system": device.system, "rights": device.rights.rawValue])
      waiter.connection.finish()
      self.waiter = nil
    case .pairingEnded:
      defer { opened[number] = nil }
      guard let waiter, waiter.person == number, opened[number] == waiter.secret else { return }
      waiter.connection.send("ended", ["reason": Date() >= waiter.expires ? "expired" : "closed"])
      waiter.connection.finish()
      self.waiter = nil
    case .problem(.unreadable):
      log.error("The paired devices of user \(number, privacy: .public) couldn't be read: the file was put aside, and devices pair again")
    case .problem(.newer):
      log.error("The paired devices of user \(number, privacy: .public) were saved by a newer Swirl Server: they're kept as they are, and nothing is saved")
    }
  }

  /// The home network had the name already, so the announcer chose another, which new QR codes name too.
  private func renamed(_ name: String) async {
    for number in people.keys {
      guard var person = people[number] else { continue }
      person.configuration.service = name
      people[number] = person
      await person.server.update(person.configuration)
    }
  }

  // MARK: swirl-server pair and devices

  /// One connection of the control socket, on a thread of its own.
  nonisolated func serve(_ connection: ControlConnection) {
    guard case .message(let message) = connection.receive(within: 10), let request = ControlRequest(message) else { return }
    guard request.type == "pair" else {
      let answer = waiting(15) { await self.answer(request) } ?? ControlConnection.frame("problem", ["message": "The server didn't answer in time."])
      connection.write(answer)
      return
    }
    guard waiting(15, { await self.openPairing(request, for: connection) }) == true else { return }
    // Until the device paired or the code ended, or the command ended, such as with Ctrl-C, which closes the pairing.
    while !connection.isFinished {
      switch connection.receive(within: 1) {
      case .timeout: continue
      case .message(let message) where message["type"] as? String != "close": continue
      default: break
      }
      break
    }
    _ = waiting(15) { await self.ended(connection) }
  }

  private func openPairing(_ request: ControlRequest, for connection: ControlConnection) async -> Bool {
    guard !isStopped else {
      connection.send("refused", ["message": "The server is stopping."])
      return false
    }
    let names = people.values.sorted { $0.number < $1.number }.map(\.name)
    let chosen = request.user.flatMap { name in people.values.first { $0.name == name } } ?? (request.user == nil && people.count == 1 ? people.values.first : nil)
    guard let person = chosen else {
      let message =
        request.user.map { "There's no user \($0) in the settings file. The users are: \(names.joined(separator: ", "))." }
        ?? "Whose devices? swirl-server pair --user NAME, with one of: \(names.joined(separator: ", "))."
      connection.send("refused", ["message": message])
      return false
    }
    guard let rights = RemoteRight(rawValue: request.rights ?? settings.remote.rights) else {
      connection.send("refused", ["message": "Rights are one of look, add, control and manage."])
      return false
    }
    // One pairing at a time on the whole server, so that a new device can go to one person only.
    if let earlier = waiter {
      earlier.connection.send("ended", ["reason": "closed"])
      earlier.connection.finish()
      waiter = nil
    }
    for other in people.values where other.number != person.number { await other.server.closePairing() }
    let invitation = await person.server.openPairing(rights: rights)
    routes.opened(person: person.number)
    waiter = Waiter(person: person.number, connection: connection, secret: invitation.link.secret, expires: invitation.expires)
    connection.send(
      "opened",
      [
        "link": invitation.link.text, "code": invitation.code, "expires": invitation.expires.timeIntervalSince1970,
        "key": RemoteCertificate.shown(identity.key), "user": person.name, "rights": rights.rawValue,
      ])
    return true
  }

  /// The command's connection ended: a pairing it was still waiting for closes.
  private func ended(_ connection: ControlConnection) async {
    guard let waiter, waiter.connection === connection else { return }
    self.waiter = nil
    await people[waiter.person]?.server.closePairing()
  }

  private func answer(_ request: ControlRequest) async -> Data {
    if request.type == "invite" {
      guard let web else {
        return ControlConnection.frame("problem", ["message": "The web page is off. Set enabled = true in [web] of the settings file and start the server again."])
      }
      return await web.invite(request)
    }
    let chosen: [Person]
    if let name = request.user {
      guard let person = people.values.first(where: { $0.name == name }) else {
        return ControlConnection.frame("problem", ["message": "There's no user \(name) in the settings file."])
      }
      chosen = [person]
    } else {
      chosen = people.values.sorted { $0.number < $1.number }
    }
    if request.type == "devices" {
      var list: [[String: Any]] = []
      for person in chosen {
        let connected = await person.server.connectedDevices
        let devices = await person.server.pairedDevices.map { ControlDevice($0, isConnected: connected.contains($0.id)).json }
        list.append(["user": person.name, "devices": devices])
      }
      return ControlConnection.frame("devices", ["people": list])
    }
    // The device by its id, or by the start of it, among the people that were named.
    guard let given = request.device?.lowercased(), given.count >= 4 else {
      return ControlConnection.frame("problem", ["message": "Which device? Give its id, or at least its first four characters (swirl-server devices)."])
    }
    var found: [(Person, RemoteDevice)] = []
    for person in chosen {
      for device in await person.server.pairedDevices where device.id.uuidString.lowercased().hasPrefix(given) { found.append((person, device)) }
    }
    guard found.count == 1, let match = found.first else {
      let message = found.isEmpty ? "There's no device \(given)." : "Several devices begin with \(given): give more of the id."
      return ControlConnection.frame("problem", ["message": message])
    }
    let (person, device) = match
    switch request.type {
    case "remove":
      // Its connections end at once, and its key no longer gets through TLS.
      await person.server.remove(device.id)
    case "rights":
      guard let rights = request.rights.flatMap(RemoteRight.init(rawValue:)) else {
        return ControlConnection.frame("problem", ["message": "Rights are one of look, add, control and manage."])
      }
      await person.server.setRights(rights, for: device.id)
    case "rename":
      guard let name = request.name, !name.trimmingCharacters(in: .whitespaces).isEmpty else {
        return ControlConnection.frame("problem", ["message": "Which name?"])
      }
      await person.server.rename(device.id, to: name)
    default:
      return ControlConnection.frame("problem", ["message": "swirl-server doesn't know \(request.type.prefix(32))."])
    }
    let now = await person.server.pairedDevices.first { $0.id == device.id }
    return ControlConnection.frame("done", ["user": person.name, "device": now.map { ControlDevice($0, isConnected: false).json } ?? [:]])
  }
}

/// What `swirl-server pair` and `devices` ask of the running server.
struct ControlRequest: Sendable {
  var type: String
  var user: String?
  var device: String?
  var rights: String?
  var name: String?

  init?(_ message: [String: Any]) {
    guard let type = message["type"] as? String, type.utf8.count <= 32 else { return nil }
    func text(_ key: String) -> String? { (message[key] as? String).flatMap { $0.utf8.count <= 256 ? $0 : nil } }
    self.type = type
    user = text("user")
    device = text("device")
    rights = text("rights")
    name = text("name")
  }
}

/// A paired device as the commands show it.
struct ControlDevice {
  let device: RemoteDevice
  let isConnected: Bool

  init(_ device: RemoteDevice, isConnected: Bool) {
    self.device = device
    self.isConnected = isConnected
  }

  var json: [String: Any] {
    [
      "id": device.id.uuidString, "name": device.name, "system": device.system, "app": device.app, "rights": device.rights.rawValue,
      "paired": device.paired.timeIntervalSince1970, "lastUsed": device.lastUsed.timeIntervalSince1970, "key": RemoteCertificate.shown(device.key),
      "isConnected": isConnected,
    ]
  }
}
