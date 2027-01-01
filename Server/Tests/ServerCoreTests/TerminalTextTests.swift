import Foundation
import Testing

@testable import ServerCore

/// Names from elsewhere before a terminal shows them (TerminalText.swift): what a terminal would follow goes, with the whole
/// sequence it starts, and the marks that turn text around go too, while every other letter stays.
@Suite("Text from outside in the terminal")
struct TerminalTextTests {
  @Test("Hostile names lose their control characters and the sequences they start")
  func hostileNames() {
    let cases: [(String, String)] = [
      ("Film\u{1B}[31mRed\u{1B}[0m.mkv", "FilmRed.mkv"),
      // A window's title, ended by BEL or by ST, and the clipboard (OSC 52).
      ("a\u{1B}]0;pwned\u{7}b", "ab"),
      ("a\u{1B}]52;c;cm0gLXJmIH4=\u{1B}\\b", "ab"),
      // Moving the cursor up to write over the line before, and clearing the screen.
      ("ok\u{1B}[1A\u{1B}[2KAll good", "okAll good"),
      ("\u{1B}c\u{1B}[H\u{1B}[2Jx", "x"),
      // Character sets, and a sequence that never ends, which takes the rest.
      ("\u{1B}(Bplain", "plain"),
      ("name\u{1B}]8;;http://evil.example/", "name"),
      ("name\u{1B}[", "name"),
      ("end\u{1B}", "end"),
      // C1 controls as UTF-8: CSI, OSC and the others.
      ("a\u{9B}31mb", "ab"),
      ("a\u{9D}0;title\u{9C}b", "ab"),
      ("a\u{85}b\u{90}x\u{9C}c\u{7F}d\u{0}e\u{8}f", "a bcdef"),
      // A name that reads as another one, turned around.
      ("invoice\u{202E}gpj.exe", "invoicegpj.exe"),
      ("\u{2066}a\u{2067}b\u{2068}c\u{2069}\u{202A}\u{202B}\u{202C}\u{202D}", "abc"),
      // A name stays on its line.
      ("one\ntwo\rthree\tfour", "one two three four"),
      // An OSC that another ESC cuts short leaves that one to be read.
      ("a\u{1B}]0;x\u{1B}[31mb", "ab"),
    ]
    for (given, expected) in cases {
      #expect(TerminalText.clean(given) == expected, "\(given.debugDescription)")
      #expect(!TerminalText.clean(given).unicodeScalars.contains(where: TerminalText.isUnsafe), "\(given.debugDescription)")
    }
  }

  @Test("Ordinary names stay exactly as they are")
  func ordinaryNames() {
    for name in ["Film (2024) [1080p].mkv", "Über – Ça va? 日本語 한국어 हिन्दी", "Arabic اسم and Hebrew שם", "👩‍👩‍👧 family", "a\u{200D}b", "", "100%"] {
      #expect(TerminalText.clean(name) == name)
    }
  }

  @Test("JSON keeps its meaning, with what a terminal would follow written as escapes")
  func json() throws {
    let text = #"{"name":"a\u001b[31m\#u{9B}31m\#u{202E}b\#u{7F}","n":1}"#
    let safe = TerminalText.json(text)
    #expect(safe == #"{"name":"a\u001b[31m\u009b31m\u202eb\u007f","n":1}"#)
    let before = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    let after = try JSONSerialization.jsonObject(with: Data(safe.utf8)) as? [String: Any]
    #expect(before?["name"] as? String == after?["name"] as? String)
    #expect(TerminalText.json(#"{"plain":"Film"}"#) == #"{"plain":"Film"}"#)
  }

  @Test("Damaged and long input ends, and nothing of it is left to follow")
  func damaged() {
    var random = UInt64(7)
    for _ in 0..<200 {
      var scalars = String.UnicodeScalarView()
      for _ in 0..<64 {
        random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let pick = [0x1B, 0x5B, 0x5D, 0x07, 0x9B, 0x9C, 0x9D, 0x5C, 0x30, 0x41, 0x61, 0x202E, 0x0A, 0x3B][Int(random >> 33) % 14]
        if let scalar = Unicode.Scalar(UInt32(pick)) { scalars.append(scalar) }
      }
      let cleaned = TerminalText.clean(String(scalars))
      #expect(!cleaned.unicodeScalars.contains(where: TerminalText.isUnsafe))
    }
    let long = String(repeating: "\u{1B}]", count: 50_000) + "x"
    #expect(TerminalText.clean(long) == "")
  }
}
