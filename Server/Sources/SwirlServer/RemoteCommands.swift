import Foundation
import Glibc
import RemoteKit
import ServerCore

/// `swirl-server pair` and `swirl-server devices` (Docs/SERVER.md, "Remote control"). Pairing needs the running server, which
/// they reach through its control socket; the list of devices can also be read and changed while it's stopped.
@MainActor
enum RemoteCommands {
  private struct Options {
    var user: String?
    var rights: String?
    var isJSON = false
    var words: [String] = []
  }

  private static func parse(_ arguments: [String]) -> Options? {
    var options = Options()
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      switch argument {
      case "--user", "-u", "--rights", "-r":
        guard index + 1 < arguments.count else {
          Logging.say("\(argument) needs a value.")
          return nil
        }
        if argument.hasPrefix("--u") || argument == "-u" { options.user = arguments[index + 1] } else { options.rights = arguments[index + 1] }
        index += 1
      case "--json": options.isJSON = true
      default:
        guard !argument.hasPrefix("-") else {
          Logging.say("Unknown option \(argument).\n\n\(Commands.usage)")
          return nil
        }
        options.words.append(argument)
      }
      index += 1
    }
    if let rights = options.rights, !RemoteSettings.rights.contains(rights) {
      Logging.say("Rights are one of \(RemoteSettings.rights.joined(separator: ", ")).")
      return nil
    }
    return options
  }

  /// Whether the terminal takes colors, as most do, and wasn't asked not to (no-color.org).
  private static var hasColors: Bool {
    isatty(1) == 1 && Posix.environment["NO_COLOR"] == nil && Posix.environment["TERM"] != "dumb"
  }

  // MARK: Pairing

  static func pair(_ config: String?, _ arguments: [String]) -> Int32 {
    guard let options = parse(arguments) else { return 64 }
    guard options.words.isEmpty else {
      Logging.say("swirl-server pair takes only --user <name> and --rights <right>.")
      return 64
    }
    guard let settings = Commands.load(config, quietly: true) else { return 78 }
    guard settings.remote.isEnabled else {
      Logging.say("Remote control is off. Set enabled = true in [remote] of the settings file and start the server again (Docs/SERVER.md, \"Remote control\").")
      return 78
    }
    let user = options.user ?? (settings.users.count == 1 ? settings.users[0].name : nil)
    guard let connection = ControlClient.connect(ControlSocket.path(settings)) else {
      Logging.say("The server doesn't answer. Is it running? Run this as its user, such as: sudo -u swirl swirl-server pair, or docker exec swirl swirl-server pair.")
      return 69
    }
    defer { connection.close() }
    var request: [String: Any] = [:]
    if let user { request["user"] = user }
    if let rights = options.rights { request["rights"] = rights }
    guard connection.send("pair", request) else {
      Logging.say("The server doesn't answer.")
      return 69
    }

    // Ctrl-C closes the pairing on the server too. Sendable, so that the handler isn't the main actor's, which waits here.
    let interrupted = Box<Bool>()
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "Swirl.pair.signals"))
    source.setEventHandler { @Sendable in interrupted.set(true) }
    source.resume()
    defer { source.cancel() }

    let isTerminal = isatty(1) == 1
    var prompt = PairingPrompt(person: user ?? "the server", colors: hasColors)
    var isStatusShown = false
    while true {
      let event: PairingPrompt.Event
      if interrupted.value == true {
        connection.send("close", [:])
        event = .interrupted
      } else {
        switch connection.receive(within: 1) {
        case .timeout: event = .tick
        case .closed: event = .lost
        case .message(let message): event = Self.event(message) ?? .tick
        }
      }
      for output in prompt.handle(event, now: Date().timeIntervalSince1970) {
        switch output {
        case .lines(let lines):
          if isStatusShown, isTerminal { write("\r\u{1B}[2K") }
          isStatusShown = false
          write(lines.joined(separator: "\n") + "\n")
        case .status(let text):
          if isTerminal {
            write("\r\u{1B}[2K" + text)
          } else if !isStatusShown {
            // Without a terminal, the countdown is said once rather than every second.
            write(text + "\n")
          }
          isStatusShown = true
        case .exit(let code):
          if isStatusShown, isTerminal { write("\n") }
          return code
        }
      }
    }
  }

  private static func event(_ message: [String: Any]) -> PairingPrompt.Event? {
    switch message["type"] as? String {
    case "opened":
      guard let link = message["link"] as? String, let code = message["code"] as? String, let expires = number(message["expires"])
      else { return nil }
      return .opened(link: link, code: code, expires: expires, key: String((message["key"] as? String ?? "").prefix(39)))
    case "paired":
      return .paired(name: message["name"] as? String ?? "", system: message["system"] as? String ?? "", rights: message["rights"] as? String ?? "")
    case "ended": return .ended(message["reason"] as? String ?? "closed")
    case "refused": return .refused(message["message"] as? String ?? "The server refused.")
    default: return nil
    }
  }

  private static func write(_ text: String) { Posix.writeAll(1, Data(text.utf8)) }

  /// A number from JSON as Foundation reads it, or as it was put in.
  private static func number(_ value: Any?) -> Double? {
    if let double = value as? Double { return double }
    if let number = value as? NSNumber { return number.doubleValue }
    return (value as? Int).map(Double.init)
  }

  // MARK: Devices

  static func devices(_ config: String?, _ arguments: [String]) -> Int32 {
    guard let options = parse(arguments) else { return 64 }
    guard let settings = Commands.load(config, quietly: true) else { return 78 }
    let action = options.words.first ?? "list"
    var request: [String: Any] = ["type": action == "list" ? "devices" : action]
    if let user = options.user { request["user"] = user }
    switch action {
    case "list": break
    case "remove":
      guard options.words.count == 2 else { return usage("swirl-server devices remove <id>") }
      request["device"] = options.words[1]
    case "rights":
      guard options.words.count == 3, RemoteSettings.rights.contains(options.words[2]) else {
        return usage("swirl-server devices rights <id> <\(RemoteSettings.rights.joined(separator: "|"))>")
      }
      request["device"] = options.words[1]
      request["rights"] = options.words[2]
    case "rename":
      guard options.words.count >= 3 else { return usage("swirl-server devices rename <id> <name>") }
      request["device"] = options.words[1]
      request["name"] = options.words[2...].joined(separator: " ")
    default: return usage("swirl-server devices [list|rights|rename|remove] …")
    }
    // While the server runs, it changes them itself, so that a removed device is out at once.
    if settings.remote.isEnabled || settings.web.isEnabled, let connection = ControlClient.connect(ControlSocket.path(settings)) {
      defer { connection.close() }
      let type = request.removeValue(forKey: "type") as? String ?? "devices"
      guard connection.send(type, request), case .message(let answer) = connection.receive(within: 15) else {
        Logging.say("The server didn't answer.")
        return 69
      }
      return show(answer, json: options.isJSON)
    }
    guard Lock.take(settings.data) else {
      Logging.say("The server runs, but its control socket can't be reached: run this as the server's user, or turn on [remote] and start it again.")
      return 75
    }
    return offline(request, settings: settings, json: options.isJSON)
  }

  private static func usage(_ text: String) -> Int32 {
    Logging.say("Usage: \(text) [--user <name>]")
    return 64
  }

  /// The same as the server does, on the files, while it's stopped.
  private static func offline(_ request: [String: Any], settings: ServerSettings, json: Bool) -> Int32 {
    let users = settings.users.filter { user in (request["user"] as? String).map { $0 == user.name } ?? true }
    guard !users.isEmpty else {
      Logging.say("There's no user \(request["user"] as? String ?? "") in the settings file.")
      return 1
    }
    func store(_ user: ServerSettings.User) -> RemoteDeviceFile { RemoteDeviceFile(url: URL(filePath: user.data + "/Remote Devices.json")) }
    func load(_ user: ServerSettings.User) -> [RemoteDevice]? {
      do {
        return try store(user).load()
      } catch RemoteStoreError.newer {
        Logging.say("The devices of \(user.name) were saved by a newer Swirl Server, which is needed to change them.")
      } catch {
        Logging.say("The devices of \(user.name) couldn't be read: the file was put aside, and devices pair again.")
      }
      return nil
    }
    if request["type"] as? String == "devices" {
      let people: [[String: Any]] = users.map { user in
        ["user": user.name, "devices": (load(user) ?? []).map { ControlDevice($0, isConnected: false).json }]
      }
      return show(["type": "devices", "people": people], json: json)
    }
    let given = (request["device"] as? String ?? "").lowercased()
    guard given.count >= 4 else {
      Logging.say("Which device? Give its id, or at least its first four characters (swirl-server devices).")
      return 1
    }
    var found: [(ServerSettings.User, [RemoteDevice], RemoteDevice)] = []
    for user in users {
      guard let devices = load(user) else { continue }
      for device in devices where device.id.uuidString.lowercased().hasPrefix(given) { found.append((user, devices, device)) }
    }
    guard found.count == 1, let match = found.first else {
      Logging.say(found.isEmpty ? "There's no device \(given)." : "Several devices begin with \(given): give more of the id.")
      return 1
    }
    let (user, devices, device) = match
    var changed = devices
    switch request["type"] as? String {
    case "remove": changed.removeAll { $0.id == device.id }
    case "rights":
      guard let rights = (request["rights"] as? String).flatMap(RemoteRight.init(rawValue:)) else { return 64 }
      changed = changed.map { each in
        var each = each
        if each.id == device.id { each.rights = rights }
        return each
      }
    case "rename":
      let name = (request["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty, name.count <= 64 else {
        Logging.say("A name has from 1 to 64 characters.")
        return 1
      }
      changed = changed.map { each in
        var each = each
        if each.id == device.id { each.name = name }
        return each
      }
    default: return 64
    }
    do {
      try store(user).save(changed)
    } catch {
      Logging.say("The devices of \(user.name) can't be saved: \(error.localizedDescription)")
      return 73
    }
    let now = changed.first { $0.id == device.id }
    return show(["type": "done", "user": user.name, "device": now.map { ControlDevice($0, isConnected: false).json } ?? [:]], json: json)
  }

  /// The server's answer, for people or, with `--json`, for programs.
  private static func show(_ answer: [String: Any], json: Bool) -> Int32 {
    let type = answer["type"] as? String
    if type == "problem" {
      Logging.say(answer["message"] as? String ?? "That didn't work.")
      return 1
    }
    if json {
      var object = answer
      object["type"] = nil
      let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
      write(TerminalText.json(String(decoding: data, as: UTF8.self)) + "\n")
      return 0
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    func line(_ device: [String: Any]) -> String {
      let id = TerminalText.clean(String((device["id"] as? String ?? "").prefix(8)).lowercased())
      // Each device chose its own name.
      let name = TerminalText.clean(device["name"] as? String ?? "")
      let about = TerminalText.clean([device["system"] as? String, device["app"] as? String].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
      let paired = number(device["paired"]).map { formatter.string(from: Date(timeIntervalSince1970: $0)) } ?? "?"
      let used = number(device["lastUsed"]).map { formatter.string(from: Date(timeIntervalSince1970: $0)) } ?? "?"
      let isConnected = (device["isConnected"] as? Bool) ?? ((device["isConnected"] as? NSNumber)?.boolValue ?? false)
      let connected = isConnected ? ", connected now" : ""
      return "  \(id)  \(name)\(about.isEmpty ? "" : " (\(about))")  \(device["rights"] as? String ?? "?")  paired \(paired), last used \(used)\(connected)"
    }
    if type == "done" {
      let device = answer["device"] as? [String: Any] ?? [:]
      write(device.isEmpty ? "Done: the device is removed. Its connections ended.\n" : "Done:\n" + line(device) + "\n")
      return 0
    }
    var text = ""
    for person in answer["people"] as? [[String: Any]] ?? [] {
      let devices = person["devices"] as? [[String: Any]] ?? []
      text += "\(person["user"] as? String ?? "?"):\n"
      text += devices.isEmpty ? "  no devices: swirl-server pair --user \(person["user"] as? String ?? "") pairs one\n" : devices.map(line).joined(separator: "\n") + "\n"
    }
    write(text)
    return 0
  }
}
