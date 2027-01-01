/// Text from outside, such as a torrent's or a file's name, a tracker's message or what an engine said, as a terminal may show
/// it. A terminal follows control characters rather than showing them: an escape sequence can move the cursor over what's
/// there, change the window's title, or put something into the clipboard. The marks that turn text around would make a name
/// read as something else. `swirl` and `swirl-server` print what came from elsewhere only through here.
public enum TerminalText {
  /// The text without control characters (DEL and C1) and the escape sequences they start (ECMA-48), and without the marks
  /// that change the direction of text (U+202A to U+202E, U+2066 to U+2069). Tabs and line breaks become spaces, so that a
  /// name stays on its line. A sequence that never ends takes the rest of the text, as a terminal would.
  public static func clean(_ text: String) -> String {
    // Most text has nothing to take out.
    guard text.unicodeScalars.contains(where: isUnsafe) else { return text }
    let scalars = Array(text.unicodeScalars)
    var kept = String.UnicodeScalarView()
    var index = 0
    while index < scalars.count {
      let scalar = scalars[index]
      index += 1
      switch scalar.value {
      case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x85: kept.append(" " as Unicode.Scalar)
      case 0x1B: index = endOfEscape(at: index, in: scalars)
      case 0x9B: index = endOfControlSequence(at: index, in: scalars)
      case 0x90, 0x98, 0x9D, 0x9E, 0x9F: index = endOfString(at: index, in: scalars)
      default: if !isUnsafe(scalar) { kept.append(scalar) }
      }
    }
    return String(kept)
  }

  /// JSON text for the terminal: the same value, with what JSON leaves as it is but a terminal follows or shows turned around
  /// (DEL, C1 and the marks that change the direction of text) written as `\u` escapes. Outside strings JSON has none of them,
  /// so the text means exactly what it meant. C0 is escaped by JSON itself, and the line breaks between values stay.
  public static func json(_ text: String) -> String {
    func isLeft(_ scalar: Unicode.Scalar) -> Bool { scalar.value >= 0x7F && isUnsafe(scalar) }
    guard text.unicodeScalars.contains(where: isLeft) else { return text }
    var result = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      guard isLeft(scalar) else {
        result.append(scalar)
        continue
      }
      let digits = String(scalar.value, radix: 16)
      result.append(contentsOf: ("\\u" + String(repeating: "0", count: max(4 - digits.count, 0)) + digits).unicodeScalars)
    }
    return String(result)
  }

  /// C0, DEL and C1, and the marks that turn text around.
  static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0..<0x20, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: true
    default: false
    }
  }

  /// Where what an ESC starts ends: a control sequence (CSI), a string such as a window's title (OSC, DCS, SOS, PM, APC), or
  /// a sequence of a few characters, such as ESC ( B.
  static func endOfEscape(at start: Int, in scalars: [Unicode.Scalar]) -> Int {
    guard start < scalars.count else { return start }
    switch scalars[start].value {
    case 0x5B: return endOfControlSequence(at: start + 1, in: scalars)
    case 0x5D, 0x50, 0x58, 0x5E, 0x5F: return endOfString(at: start + 1, in: scalars)
    case 0x20...0x2F:
      var index = start
      while index < scalars.count, (0x20...0x2F).contains(scalars[index].value) { index += 1 }
      return index < scalars.count && (0x30...0x7E).contains(scalars[index].value) ? index + 1 : index
    case 0x30...0x7E: return start + 1
    default: return start
    }
  }

  /// After CSI: its parameters and intermediate characters, and the final one.
  static func endOfControlSequence(at start: Int, in scalars: [Unicode.Scalar]) -> Int {
    var index = start
    while index < scalars.count, (0x20...0x3F).contains(scalars[index].value) { index += 1 }
    return index < scalars.count && (0x40...0x7E).contains(scalars[index].value) ? index + 1 : index
  }

  /// After the start of a string: up to and with BEL or ST, or up to an ESC that starts something else.
  static func endOfString(at start: Int, in scalars: [Unicode.Scalar]) -> Int {
    var index = start
    while index < scalars.count {
      switch scalars[index].value {
      case 0x07, 0x9C: return index + 1
      case 0x1B: return index + 1 < scalars.count && scalars[index + 1].value == 0x5C ? index + 2 : index
      default: index += 1
      }
    }
    return index
  }
}
