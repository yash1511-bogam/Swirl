import Foundation
import Testing

@testable import ServerWeb

/// Base64url without padding, as WebAuthn's JSON forms, invitations and cookies have it: one spelling for every value.
@Suite("Base64url")
struct Base64URLTests {
  @Test func writesTheExamplesOfRFC4648WithoutPadding() {
    let examples = ["": "", "f": "Zg", "fo": "Zm8", "foo": "Zm9v", "foob": "Zm9vYg", "fooba": "Zm9vYmE", "foobar": "Zm9vYmFy"]
    for (plain, encoded) in examples {
      #expect(Base64URL.encode(Data(plain.utf8)) == encoded)
      #expect(Base64URL.decode(encoded) == Data(plain.utf8))
    }
  }

  @Test func usesTheLettersOfAddresses() {
    #expect(Base64URL.encode(Data([0xFB, 0xFF, 0xBF])) == "-_-_")
    #expect(Base64URL.decode("-_-_") == Data([0xFB, 0xFF, 0xBF]))
    #expect(Base64URL.encode(Data([0xFF])) == "_w")
    #expect(Base64URL.encode(Data([0xFF, 0xFF])) == "__8")
    #expect(Base64URL.decode("__8") == Data([0xFF, 0xFF]))
    #expect(Base64URL.decode("AAAA") == Data([0, 0, 0]))
  }

  @Test func goesBackAndForthAtEveryLength() {
    var random = SeededRandom(state: 4_648)
    for count in 0..<100 {
      let data = Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) })
      let text = Base64URL.encode(data)
      #expect(text.utf8.count == (count * 4 + 2) / 3)
      #expect(Base64URL.decode(text) == data)
    }
  }

  @Test(
    arguments: [
      // Padding, white space, standard base64's letters and others.
      "Zg==", "Zg=", "Zm8=", "Zg ", " Zg", "Z g", "Zg\n", "Zm9v+A", "Zm9v/w", "Zé", "Ｚｇ", "Zg\u{0}", "Zm9v.A",
      // A letter that can't end the text, and bits left over that aren't zero.
      "Z", "Zm9vY", "Zh", "Zm9", "_x",
    ])
  func refusesEveryOtherSpelling(text: String) {
    #expect(Base64URL.decode(text) == nil)
  }

  @Test func readsNothingAsNothing() {
    #expect(Base64URL.decode("") == Data())
  }
}
