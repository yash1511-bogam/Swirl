import Foundation

/// What `swirl-server pair` shows while a device pairs, and how it ends (Docs/SERVER.md, "Pairing a device"), as a machine that
/// the tests drive without a server: the server's messages and the clock go in, lines for the terminal and an exit code come out.
public struct PairingPrompt: Sendable, Equatable {
  public enum Event: Sendable, Equatable {
    /// The server opened pairing: its link for the QR code, the eight digits, when both stop working (Unix seconds), and the
    /// server's key as people compare it.
    case opened(link: String, code: String, expires: Double, key: String)
    /// Time passed.
    case tick
    case paired(name: String, system: String, rights: String)
    /// The server closed pairing without a device: `expired`, `closed` (three wrong codes, or a newer pairing), or `stopping`.
    case ended(String)
    /// The server refused, such as for a person who isn't in the settings file.
    case refused(String)
    /// Ctrl-C.
    case interrupted
    /// The connection to the server ended.
    case lost
  }

  public enum Output: Sendable, Equatable {
    /// Lines that stay.
    case lines([String])
    /// The line that counts down, which a terminal writes over itself.
    case status(String)
    case exit(Int32)
  }

  public enum Phase: Sendable, Equatable {
    case waiting, open, done
  }

  /// When the server hasn't said that a code ended by this much after it did, the prompt ends by itself.
  static let grace: Double = 10

  public private(set) var phase = Phase.waiting
  private let person: String
  private let colors: Bool
  private var expires: Double = 0
  private var shown: Int?

  /// - Parameters:
  ///   - person: The name from the settings file, whose engine the device will control.
  ///   - colors: Whether the terminal takes colors, which makes the QR code black on white whatever its own colors are.
  public init(person: String, colors: Bool) {
    self.person = person
    self.colors = colors
  }

  public mutating func handle(_ event: Event, now: Double) -> [Output] {
    guard phase != .done else { return [] }
    switch event {
    case .opened(let link, let code, let expires, let key):
      guard phase == .waiting else { return [] }
      phase = .open
      self.expires = expires
      var lines = ["Pairing a device with \(person)'s Swirl.", ""]
      if let qr = QRCode(Array(link.utf8)) {
        lines += qr.lines(colors: colors)
      } else {
        lines.append(TerminalText.clean(link))
      }
      lines += [
        "", "Scan the code with the device's camera, or open Swirl there, add a server and type the code:", "", "    \(Self.grouped(TerminalText.clean(code)))", "",
        "The server's key begins with \(TerminalText.clean(key)). The device shows the same.",
      ]
      return [.lines(lines)] + countdown(now)
    case .tick:
      guard phase == .open else { return [] }
      if now >= expires + Self.grace { return finish(["The code expired. Run swirl-server pair again for a new one."], 1) }
      return countdown(now)
    case .paired(let name, let system, let rights):
      // The device chose its name itself.
      let device = TerminalText.clean(name), kind = TerminalText.clean(system)
      let what = kind.isEmpty ? device : "\(device) (\(kind))"
      return finish(["Paired \(what). It may \(Self.describe(rights)) from now on.", "swirl-server devices shows it, and removes it."], 0)
    case .ended(let reason):
      switch reason {
      case "expired": return finish(["The code expired. Run swirl-server pair again for a new one."], 1)
      case "stopping": return finish(["The server is stopping, and pairing with it."], 1)
      default: return finish(["Pairing was closed: after three wrong codes, or because another pairing began."], 1)
      }
    case .refused(let message): return finish([TerminalText.clean(message)], 1)
    case .interrupted: return finish(["Pairing is closed."], 130)
    case .lost: return finish(["The connection to the server ended."], 69)
    }
  }

  private mutating func countdown(_ now: Double) -> [Output] {
    // The server's time, as it was sent: within a day, whatever came.
    let remaining = (expires - now).rounded(.up)
    let left = remaining.isFinite ? Int(min(max(remaining, 0), 86_400)) : 0
    guard left != shown else { return [] }
    shown = left
    let seconds = left % 60
    return [.status("The code works once, for \(left / 60):\(seconds < 10 ? "0" : "")\(seconds) more. Ctrl-C closes it.")]
  }

  private mutating func finish(_ lines: [String], _ code: Int32) -> [Output] {
    phase = .done
    return [.lines(lines), .exit(code)]
  }

  /// "1234 5678".
  static func grouped(_ code: String) -> String { code.count == 8 ? String(code.prefix(4)) + " " + String(code.dropFirst(4)) : code }

  static func describe(_ rights: String) -> String {
    switch rights {
    case "look": "look at everything, but change nothing"
    case "add": "look and add downloads"
    case "manage": "do everything, also change settings, accounts and devices"
    default: "look, add and control downloads"
    }
  }
}
