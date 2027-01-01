import Foundation
import Glibc
import ServerCore

/// `swirl-server invite <user> [--rights look|add|control|manage] [--name <sign-in>]` (Docs/SERVER.md, "The web page"): an
/// invitation for one of a person's browsers, which the running server opens through remote control's socket. The link and the
/// code go to the terminal only, never to the log.
@MainActor
enum WebCommands {
  static let usage = "Usage: swirl-server invite <user> [--rights look|add|control|manage] [--name <sign-in>]"

  static func invite(_ config: String?, _ arguments: [String]) -> Int32 {
    var user: String?, rights: String?, name: String?
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      switch argument {
      case "--rights", "-r", "--name", "--user", "-u":
        guard index + 1 < arguments.count else {
          Logging.say("\(argument) needs a value.\n\(usage)")
          return 64
        }
        let value = arguments[index + 1]
        switch argument {
        case "--name": name = value
        case "--rights", "-r": rights = value
        default: user = value
        }
        index += 1
      default:
        guard !argument.hasPrefix("-"), user == nil else {
          Logging.say(argument.hasPrefix("-") ? "Unknown option \(argument).\n\(usage)" : usage)
          return 64
        }
        user = argument
      }
      index += 1
    }
    if let rights, !RemoteSettings.rights.contains(rights) {
      Logging.say("Rights are one of \(RemoteSettings.rights.joined(separator: ", ")).")
      return 64
    }
    guard let settings = Commands.load(config, quietly: true) else { return 78 }
    guard settings.web.isEnabled else {
      Logging.say("The web page is off. Set enabled = true in [web] of the settings file and start the server again (Docs/SERVER.md, \"The web page\").")
      return 78
    }
    let person = user ?? (settings.users.count == 1 ? settings.users[0].name : nil)
    guard let connection = ControlClient.connect(ControlSocket.path(settings)) else {
      Logging.say("The server doesn't answer. Is it running? Run this as its user, such as: sudo -u swirl swirl-server invite, or docker exec swirl swirl-server invite.")
      return 69
    }
    defer { connection.close() }
    var request: [String: Any] = [:]
    if let person { request["user"] = person }
    if let rights { request["rights"] = rights }
    if let name { request["name"] = name }
    guard connection.send("invite", request), case .message(let answer) = connection.receive(within: 15) else {
      Logging.say("The server didn't answer.")
      return 69
    }
    guard answer["type"] as? String == "invited", let link = answer["link"] as? String, let code = answer["code"] as? String else {
      Logging.say(answer["message"] as? String ?? "The server refused.")
      return 1
    }
    let expires = (answer["expires"] as? Double) ?? (answer["expires"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 + 300
    let lines = text(
      link: link, code: code, expires: Date(timeIntervalSince1970: expires), person: answer["user"] as? String ?? person ?? "",
      rights: answer["rights"] as? String ?? rights ?? settings.remote.rights)
    Posix.writeAll(1, Data((lines.joined(separator: "\n") + "\n").utf8))
    return 0
  }

  /// What the terminal shows: the link as a QR code and as text, the page's address with the code, and until when both work.
  static func text(link: String, code: String, expires: Date, person: String, rights: String) -> [String] {
    let colors = isatty(1) == 1 && Posix.environment["NO_COLOR"] == nil && Posix.environment["TERM"] != "dumb"
    let page = link.components(separatedBy: "/#").first ?? link
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm"
    var lines = ["An invitation for one of \(person)'s browsers, with the right \"\(rights)\".", ""]
    if let qr = QRCode(Array(link.utf8)) { lines += qr.lines(colors: colors) + [""] }
    lines += [
      "    \(link)", "", "Open the link in the browser, or open \(page) there and type the code:", "",
      "    \(code.count == 8 ? String(code.prefix(4)) + " " + String(code.dropFirst(4)) : code)", "",
      "Both work once, until \(formatter.string(from: expires)). The browser then sets up a passkey, or a password with a code",
      "from an authenticator app. swirl-server devices lists it afterwards, and removes it.",
    ]
    return lines
  }
}
