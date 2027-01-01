#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Compatibility
import Foundation
import RemoteKit
import ServerCore

/// `swirl`: Swirl's command line, for Swirl Server on this computer and for paired servers (Docs/SERVER.md, "The command line").
public enum SwirlCommandLine {
  public static func main(_ arguments: [String]) async -> Int32 {
    let invocation: Invocation
    do throws(UsageError) {
      invocation = try Invocation.parse(arguments)
    } catch {
      say("swirl: \(error.description)\n\n\(Help.text(for: error.topic).components(separatedBy: "\n").prefix(error.topic == nil ? 4 : 40).joined(separator: "\n"))")
      return 64
    }
    do throws(Failure) {
      try await run(invocation)
      return 0
    } catch {
      if invocation.json { print(json(["error": ["message": .string(error.description), "exit": JSONValue(Int(error.code))]])) }
      // Its own line breaks stay; what the server or a name brought in loses what a terminal would follow.
      say("swirl: " + error.description.split(separator: "\n", omittingEmptySubsequences: false).map { TerminalText.clean(String($0)) }.joined(separator: "\n"))
      return error.code
    }
  }

  /// Writes to standard error, which scripts don't read as output.
  static func say(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }

  static func show(_ text: String, json value: JSONValue, _ invocation: Invocation) {
    print(invocation.json ? json(value) : text)
  }

  /// The JSON that `--json` prints: escaped as JSON escapes, and also where a terminal would still follow or turn around what
  /// a name holds (TerminalText).
  static func json(_ value: JSONValue) -> String { TerminalText.json(String(decoding: value.serialized, as: UTF8.self)) }

  static var width: Int {
    if let text = ProcessInfo.processInfo.environment["COLUMNS"], let columns = Int(text), columns >= 40 { return columns }
    var size = winsize()
    if ioctl(1, UInt(TIOCGWINSZ), &size) == 0, size.ws_col >= 40 { return Int(size.ws_col) }
    return 120
  }

  // swiftlint:disable:next cyclomatic_complexity function_body_length
  static func run(_ invocation: Invocation) async throws(Failure) {
    switch invocation.command {
    case .help(let topic):
      print(Help.text(for: topic))
      return
    case .version:
      print(Version.number)
      return
    case .completions(let shell):
      print(Completions.script(for: shell))
      return
    case .hashPassword(let cost, let fromInput):
      let password = try readPassword(fromInput: fromInput)
      do {
        print(try Password.hash(password, logCost: cost).description)
      } catch {
        throw .input("The hash can't be made with cost \(cost).")
      }
      return
    case .servers:
      let servers = PairedServers.load()
      let json = JSONValue.array(servers.map { server -> JSONValue in
        ["name": .string(server.name), "key": .string(server.id), "version": .string(server.version), "rights": .string(server.device.rights.rawValue)]
      })
      let rows = servers.map { [String($0.id.prefix(8)), $0.device.rights.rawValue, $0.version, $0.name] }
      show(servers.isEmpty ? "This computer isn't paired with a server. swirl pair <link> pairs it." : Format.table(["Key", "Rights", "Version", "Name"], rows), json: json, invocation)
      return
    case .forget(let given):
      var servers = PairedServers.load()
      let server = try PairedServers.find(given, in: servers)
      // The server forgets this computer too, when it can be reached.
      if let connection = try? await PairedConnection.open(server) {
        _ = try? await connection.call("remote.leave", [:])
        await connection.close()
      }
      servers.removeAll { $0.key == server.key }
      do { try PairedServers.save(servers) } catch { throw .refused("\(PairedServers.file.path) can't be written: \(error.localizedDescription)") }
      show("Forgot \(TerminalText.clean(server.name)).", json: ["forgot": .string(server.name)], invocation)
      return
    case .pair(let link, let code, let address):
      try await pair(link: link, code: code, address: address, invocation)
      return
    case .openPairing(let rights):
      guard invocation.server == nil else { throw .usage("Pairing for another device is opened on the server itself: run swirl pair there.") }
      try openPairing(rights: rights, invocation)
      return
    case .devices, .removeDevice, .deviceRights, .renameDevice:
      try await devices(invocation)
      return
    default: break
    }

    let connection = try await connect(invocation)
    defer { Task { await connection.close() } }
    switch invocation.command {
    case .status:
      let status = try await connection.status()
      let update = try? await connection.state("update")
      let count = update?["torrents"]?.arrayValue?.count ?? 0
      var json = status.objectValue ?? [:]
      json["statistics"] = update?["statistics"] ?? .null
      json["transfers"] = JSONValue(count)
      show(Render.status(status, statistics: update?["statistics"], transfers: count), json: .object(json), invocation)
    case .list(let filter, let category, let label, let sort):
      let update = try await connection.state("update")
      let names = category == nil ? [:] : Render.categoryNames((try? await connection.call("category.list", [:])) ?? .null)
      let transfers = Render.transfers(update, filter: filter, category: category, label: label, sort: sort, categories: names)
      show(Render.list(transfers, width: width), json: .array(transfers.map(JSONValue.object)), invocation)
    case .add(let items, let folder, let paused, let category, let labels, let sequential):
      var options: [String: JSONValue] = ["paused": .bool(paused)]
      if let folder {
        guard folder.hasPrefix("/") else { throw .usage("--folder has to be a full path on the server, starting with /.") }
        options["save"] = ["folder": .string(folder)]
        options["placeIsChosen"] = true
      }
      if let category {
        let names = Render.categoryNames(try await connection.call("category.list", [:]))
        guard let id = names.first(where: { $0.value.lowercased() == category.lowercased() })?.key else {
          throw .refused("There's no category \(category). swirl categories lists them.")
        }
        options["category"] = .string(id)
      }
      if !labels.isEmpty { options["labels"] = .array(labels.map(JSONValue.string)) }
      if sequential { options["sequential"] = true }
      var added: [JSONValue] = []
      for item in items { added.append(try await add(item, options: options, connection: connection)) }
      show(added.compactMap { $0["shown"]?.stringValue }.joined(separator: "\n"), json: .array(added), invocation)
    case .pause(let given), .resume(let given), .remove(let given, _):
      let ids = try Choose.transfers(given, in: try await connection.state("update"))
      guard !ids.isEmpty else { return show("No transfers.", json: ["ids": []], invocation) }
      var arguments: [String: JSONValue] = ["ids": .array(ids.map(JSONValue.string))]
      let method: String
      switch invocation.command {
      case .pause: method = "torrent.pause"
      case .resume: method = "torrent.resume"
      default:
        method = "torrent.remove"
        if case .remove(_, let deleteFiles) = invocation.command, deleteFiles { arguments["deleteData"] = true }
      }
      _ = try await connection.call(method, .object(arguments))
      let verb = method == "torrent.pause" ? "Paused" : method == "torrent.resume" ? "Resumed" : "Removed"
      show("\(verb): \(ids.count)", json: ["ids": .array(ids.map(JSONValue.string))], invocation)
    case .details(let given):
      let ids = try Choose.transfers([given], in: try await connection.state("update"))
      guard let id = ids.first else { throw .refused("There's no transfer \(given).") }
      let details = try await connection.call("torrent.details", ["id": .string(id)])
      show(Render.details(details), json: details, invocation)
    case .speed(let download, let upload, let alternative):
      var changes: [String: JSONValue] = [:]
      if let download {
        changes["downloadLimitEnabled"] = .bool(download > 0)
        if download > 0 { changes["downloadLimit"] = JSONValue(download) }
      }
      if let upload {
        changes["uploadLimitEnabled"] = .bool(upload > 0)
        if upload > 0 { changes["uploadLimit"] = JSONValue(upload) }
      }
      if let alternative { changes["alternativeSpeedsEnabled"] = .bool(alternative) }
      if !changes.isEmpty { _ = try await connection.call("settings.set", .object(changes)) }
      var settings = try await connection.call("settings.get", [:]).objectValue ?? [:]
      for (key, value) in changes { settings[key] = value }
      show(Render.speed(.object(settings)), json: .object(settings.filter { $0.key.contains("Limit") || $0.key == "alternativeSpeedsEnabled" }), invocation)
    case .categories:
      let state = try await connection.call("category.list", [:])
      show(Render.categories(state), json: state, invocation)
    case .addCategory(let name, let folder):
      // Before it's added, so that a wrong folder leaves nothing behind.
      if let folder, !folder.hasPrefix("/") { throw .usage("--folder has to be a full path on the server, starting with /.") }
      var category = try await connection.call("category.add", ["name": .string(name)]).objectValue ?? [:]
      if let folder {
        category["place"] = ["folder": .string(folder)]
        _ = try await connection.call("category.save", ["category": .object(category)])
      }
      show("Added the category \(name).", json: .object(category), invocation)
    case .assignCategory(let name, let given):
      let ids = try Choose.transfers(given, in: try await connection.state("update"))
      var arguments: [String: JSONValue] = ["ids": .array(ids.map(JSONValue.string))]
      if !name.isEmpty {
        let names = Render.categoryNames(try await connection.call("category.list", [:]))
        guard let id = names.first(where: { $0.value.lowercased() == name.lowercased() })?.key else { throw .refused("There's no category \(name).") }
        arguments["category"] = .string(id)
      }
      let answer = try await connection.call("category.assign", .object(arguments))
      show(name.isEmpty ? "Took \(ids.count) out of their categories." : "Put \(ids.count) into \(name).", json: answer, invocation)
    case .feeds:
      let state = try await connection.state("feeds")
      show(Render.feeds(state), json: state, invocation)
    case .addFeed(let url, let filter):
      _ = try await connection.call("feed.add", ["url": .string(url), "filter": .string(filter ?? "")])
      show("Added the feed.", json: ["url": .string(url)], invocation)
    case .removeFeed(let given), .refreshFeeds(.some(let given)):
      let id = try feed(given, in: try await connection.state("feeds"))
      let isRemoving = invocation.command == .removeFeed(given)
      _ = try await connection.call(isRemoving ? "feed.remove" : "feed.refresh", ["id": .string(id)])
      show(isRemoving ? "Removed the feed." : "Refreshed the feed.", json: ["id": .string(id)], invocation)
    case .refreshFeeds(.none):
      _ = try await connection.call("feed.refreshAll", [:])
      show("Refreshed every feed.", json: ["refreshed": true], invocation)
    case .settings(let names):
      let settings = try await connection.call("settings.get", [:])
      let json = names.isEmpty ? settings : .object((settings.objectValue ?? [:]).filter { names.contains($0.key) })
      show(Render.settings(settings, names: names), json: json, invocation)
    case .set(let settings):
      var values: [String: JSONValue] = [:]
      for setting in settings { values[setting.name] = SettingValue.parse(setting.value) }
      _ = try await connection.call("settings.set", .object(values))
      show("Changed \(settings.map(\.name).joined(separator: ", ")).", json: .object(values), invocation)
    // Backups, moving in from other apps and the proxy's password (Maintenance.swift).
    case .backups, .backup, .restore, .importFrom, .proxyPassword:
      try await maintain(invocation, connection: connection)
    // The server's cloud connections (Connections.swift).
    case .connections(let command):
      try await connections(command, on: connection, invocation)
    default:
      break
    }
  }

  // MARK: Connecting

  static func connect(_ invocation: Invocation) async throws(Failure) -> any ServerConnection {
    if let given = invocation.server {
      guard invocation.user == nil else { throw .usage("--user is for Swirl Server on this computer: a paired server is one person's already.") }
      return try await PairedConnection.open(try PairedServers.find(given, in: PairedServers.load()))
    }
    return try LocalConnection(path: ServerPaths.load(invocation).socket, user: invocation.user)
  }

  // MARK: Adding

  /// A file is read here and sent along, a magnet link is added as it is, and an address is opened by the server, along its
  /// own route, as a link pasted into the apps.
  static func add(_ item: String, options: [String: JSONValue], connection: any ServerConnection) async throws(Failure) -> JSONValue {
    var arguments = options
    let lower = item.lowercased()
    if lower.hasPrefix("magnet:") {
      arguments["uri"] = .string(item)
      let answer = try await connection.call("torrent.addMagnet", .object(arguments))
      return ["id": answer["id"] ?? .null, "shown": .string("Added \(answer["id"]?.stringValue.map { TerminalText.clean(String($0.prefix(8))) } ?? "the magnet link").")]
    }
    if ["http://", "https://", "ftp://", "ftps://", "sftp://"].contains(where: { lower.hasPrefix($0) }) {
      // A paired server doesn't open links from afar, which shows its own screens: there it's a web download of its own.
      if connection is PairedConnection {
        arguments["urls"] = [.string(item)]
        _ = try await connection.call("web.add", .object(arguments))
        return ["url": .string(item), "shown": .string("The server downloads \(item.prefix(80)).")]
      }
      arguments["url"] = .string(item)
      _ = try await connection.call("web.open", .object(arguments))
      return ["url": .string(item), "shown": .string("The server opens \(item.prefix(80)).")]
    }
    let url = URL(filePath: item)
    guard FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forReadingFrom: url) else {
      throw .input("\(item) is neither a file here, nor a magnet link, nor a web address.")
    }
    defer { try? handle.close() }
    // It goes as base64 in one message, which the server's socket takes up to 16 MB of, and remote control up to 4 MB.
    let (largest, shown) = connection is PairedConnection ? (3_000_000, "3 MB") : (11_000_000, "11 MB")
    guard let data = try? handle.read(upToCount: largest + 1), data.count <= largest else {
      throw .input("\(item) is larger than a torrent file can be here (\(shown)), or can't be read.")
    }
    let inspected = try await connection.call("torrent.inspect", ["base64": .string(data.base64EncodedString())])
    guard let token = inspected["token"]?.stringValue else { throw .input("\(item) isn't a torrent file.") }
    arguments["token"] = .string(token)
    let answer = try await connection.call("torrent.add", .object(arguments))
    return ["id": answer["id"] ?? .null, "name": inspected["name"] ?? .null, "shown": .string("Added \(TerminalText.clean(inspected["name"]?.stringValue ?? item)).")]
  }

  static func feed(_ given: String, in state: JSONValue) throws(Failure) -> String {
    let feeds = (state["feeds"]?.arrayValue ?? []).compactMap(\.objectValue)
    let lower = given.lowercased()
    let found = feeds.filter { feed in
      (feed["title"]?.stringValue?.lowercased() == lower) || (lower.count >= 4 && feed["id"]?.stringValue?.lowercased().hasPrefix(lower) == true)
    }
    guard found.count == 1, let id = found[0]["id"]?.stringValue else {
      throw found.isEmpty ? Failure.refused("There's no feed \(given). swirl feeds lists them.") : Failure.usage("\(given) names several feeds: give more of the id.")
    }
    return id
  }

  // MARK: Devices and pairing

  static func devices(_ invocation: Invocation) async throws(Failure) {
    if invocation.server != nil {
      let connection = try await connect(invocation)
      defer { Task { await connection.close() } }
      let list = try await connection.call("remote.devices", [:]).arrayValue ?? []
      func device(_ given: String) throws(Failure) -> String {
        let found = list.compactMap { $0["id"]?.stringValue }.filter { $0.lowercased().hasPrefix(given.lowercased()) }
        guard given.count >= 4, found.count == 1 else { throw .usage("Give the start of one device's id (swirl devices --server …).") }
        return found[0]
      }
      switch invocation.command {
      case .removeDevice(let given): _ = try await connection.call("remote.removeDevice", ["id": .string(try device(given))])
      case .deviceRights(let given, let rights): _ = try await connection.call("remote.setRights", ["id": .string(try device(given)), "rights": .string(rights)])
      case .renameDevice: throw .refused("Devices are renamed on the server itself: swirl devices rename there.")
      default: return show(Render.devices(list), json: .array(list), invocation)
      }
      return show("Done.", json: ["done": true], invocation)
    }
    let channel = try RemoteControlChannel(path: ServerPaths.load(invocation).remote, timeout: 20)
    var message: [String: JSONValue] = [:]
    if let user = invocation.user { message["user"] = .string(user) }
    let type: String
    switch invocation.command {
    case .removeDevice(let device):
      type = "remove"
      message["device"] = .string(device)
    case .deviceRights(let device, let rights):
      type = "rights"
      message["device"] = .string(device)
      message["rights"] = .string(rights)
    case .renameDevice(let device, let name):
      type = "rename"
      message["device"] = .string(device)
      message["name"] = .string(name)
    default: type = "devices"
    }
    guard channel.send(type, message), let answer = channel.receive() else { throw .unreachable("Remote control didn't answer.") }
    switch answer["type"]?.stringValue {
    case "devices":
      let people = (answer["people"]?.arrayValue ?? []).compactMap(\.objectValue)
      let text = people.map { person in
        let devices = person["devices"]?.arrayValue ?? []
        return (people.count > 1 ? "\(TerminalText.clean(person["user"]?.stringValue ?? ""))\n" : "") + Render.devices(devices)
      }.joined(separator: "\n\n")
      show(text, json: .array(people.map(JSONValue.object)), invocation)
    case "done": show("Done.", json: .object(answer), invocation)
    default: throw .refused(TerminalText.clean(answer["message"]?.stringValue ?? "Remote control refused."))
    }
  }

  /// Opens pairing on Swirl Server on this computer, with its QR code and its code, until a device paired or the code ended.
  static func openPairing(rights: String?, _ invocation: Invocation) throws(Failure) {
    let channel = try RemoteControlChannel(path: ServerPaths.load(invocation).remote, timeout: 1)
    var message: [String: JSONValue] = [:]
    if let user = invocation.user { message["user"] = .string(user) }
    if let rights { message["rights"] = .string(rights) }
    guard channel.send("pair", message) else { throw .unreachable("Remote control didn't answer.") }
    var prompt = PairingPrompt(person: invocation.user ?? "this server", colors: isatty(1) == 1 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil)
    var quiet = 0
    while true {
      let event: PairingPrompt.Event
      if let answer = channel.receive() {
        quiet = 0
        switch answer["type"]?.stringValue {
        case "opened":
          event = .opened(
            link: answer["link"]?.stringValue ?? "", code: answer["code"]?.stringValue ?? "", expires: answer["expires"]?.doubleValue ?? 0,
            key: answer["key"]?.stringValue ?? "")
        case "paired":
          event = .paired(name: answer["name"]?.stringValue ?? "", system: answer["system"]?.stringValue ?? "", rights: answer["rights"]?.stringValue ?? "")
        case "ended": event = .ended(answer["reason"]?.stringValue ?? "closed")
        case "refused": event = .refused(answer["message"]?.stringValue ?? "Remote control refused.")
        default: continue
        }
      } else {
        // Reading waits a second at a time; a connection that ended, or stays quiet for long, is gone.
        quiet += 1
        event = channel.isClosed || quiet > 600 ? .lost : .tick
      }
      // Straight to the terminal, so that the line that counts down and the others come in order.
      for output in prompt.handle(event, now: Date().timeIntervalSince1970) {
        switch output {
        case .lines(let lines): FileHandle.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        case .status(let line): FileHandle.standardOutput.write(Data(("\r" + line).utf8))
        case .exit(let code):
          FileHandle.standardOutput.write(Data("\n".utf8))
          if code != 0 { throw Failure("Pairing ended without a device.", code: code) }
          return
        }
      }
    }
  }

  /// Pairs this computer with a server, which `--server` then names.
  static func pair(link: String?, code: String?, address: String?, _ invocation: Invocation) async throws(Failure) {
    let connector = try Identity.connector()
    let server: PairedServer
    do {
      if let link {
        guard let invitation = PairingLink(link) else { throw RemoteError.invalidInvitation }
        server = try await RemotePairing.pair(invitation, as: Identity.device, using: connector)
      } else if let code, let address {
        guard let remote = RemoteAddress(address) ?? RemoteAddress(host: address, port: RemoteProtocol.defaultPort) else {
          throw RemoteError.invalidArgument("address")
        }
        server = try await RemotePairing.pair(code: code, at: .address(remote), as: Identity.device, using: connector)
      } else {
        throw RemoteError.invalidInvitation
      }
    } catch let error as RemoteError {
      throw Failure(error)
    } catch {
      throw .refused(error.localizedDescription)
    }
    var servers = PairedServers.load().filter { $0.key != server.key }
    servers.append(server)
    do { try PairedServers.save(servers) } catch { throw .refused("\(PairedServers.file.path) can't be written: \(error.localizedDescription)") }
    let name = TerminalText.clean(server.name)
    show(
      "Paired with \(name), which this computer may \(server.device.rights.rawValue). Name it with --server \"\(name)\".",
      json: ["name": .string(server.name), "key": .string(server.id), "rights": .string(server.device.rights.rawValue)], invocation)
  }

  // MARK: Passwords

  static func readPassword(fromInput: Bool) throws(Failure) -> String {
    if fromInput || isatty(0) != 1 {
      guard let line = readLine(strippingNewline: true), !line.isEmpty else { throw .input("No password on standard input.") }
      guard line.count >= 12 else { throw .input("The password needs at least 12 characters.") }
      return line
    }
    let first = hidden("Password for the interfaces: ")
    guard first.count >= 12 else { throw .input("The password needs at least 12 characters.") }
    guard hidden("The same password again: ") == first else { throw .input("The two passwords aren't the same.") }
    return first
  }

  /// A line from the terminal without showing it.
  static func hidden(_ prompt: String) -> String {
    FileHandle.standardError.write(Data(prompt.utf8))
    var original = termios()
    let canHide = tcgetattr(0, &original) == 0
    if canHide {
      var quiet = original
      quiet.c_lflag &= ~tcflag_t(ECHO)
      tcsetattr(0, TCSANOW, &quiet)
    }
    defer {
      if canHide { tcsetattr(0, TCSANOW, &original) }
      FileHandle.standardError.write(Data("\n".utf8))
    }
    return readLine(strippingNewline: true) ?? ""
  }
}
