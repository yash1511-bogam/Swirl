import Foundation
import Testing

@testable import ServerWeb

@Suite("Codes of authenticator apps")
struct TOTPTests {
  /// The secret of RFC 4226's and RFC 6238's examples for SHA-1: the ASCII digits "12345678901234567890".
  static let secret = Data("12345678901234567890".utf8)

  @Test("RFC 4226's HOTP values, six digits for the counters 0 to 9")
  func hotp() {
    let expected = ["755224", "287082", "359152", "969429", "338314", "254676", "287922", "162583", "399871", "520489"]
    for (counter, code) in expected.enumerated() {
      #expect(TOTP.code(secret: Self.secret, step: Int64(counter)) == code)
    }
  }

  @Test("RFC 6238's TOTP values for SHA-1, eight digits, steps of 30 seconds")
  func totp() {
    let expected: [(TimeInterval, String)] = [
      (59, "94287082"), (1_111_111_109, "07081804"), (1_111_111_111, "14050471"), (1_234_567_890, "89005924"),
      (2_000_000_000, "69279037"), (20_000_000_000, "65353130"),
    ]
    for (seconds, code) in expected {
      let step = TOTP.step(at: Date(timeIntervalSince1970: seconds))
      #expect(TOTP.code(secret: Self.secret, step: step, digits: 8) == code)
    }
  }

  @Test("Steps begin at 1970 and are whole 30 seconds")
  func steps() {
    #expect(TOTP.step(at: Date(timeIntervalSince1970: 0)) == 0)
    #expect(TOTP.step(at: Date(timeIntervalSince1970: 29.999)) == 0)
    #expect(TOTP.step(at: Date(timeIntervalSince1970: 30)) == 1)
    #expect(TOTP.step(at: Date(timeIntervalSince1970: 1_111_111_109)) == 37_037_036)
    // A clock before 1970 or one that's broken is step 0, never a trap.
    #expect(TOTP.step(at: Date(timeIntervalSince1970: -100)) == 0)
    #expect(TOTP.step(at: Date(timeIntervalSince1970: .nan)) == 0)
  }

  @Test("A code works one step either side of now, and each one only once")
  func window() {
    let now = Date(timeIntervalSince1970: 1_234_567_890)
    let step = TOTP.step(at: now)
    let before = TOTP.code(secret: Self.secret, step: step - 1)
    let current = TOTP.code(secret: Self.secret, step: step)
    let after = TOTP.code(secret: Self.secret, step: step + 1)
    #expect(TOTP.check(before, secret: Self.secret, at: now, after: nil) == step - 1)
    #expect(TOTP.check(current, secret: Self.secret, at: now, after: nil) == step)
    #expect(TOTP.check(after, secret: Self.secret, at: now, after: nil) == step + 1)
    #expect(TOTP.check(TOTP.code(secret: Self.secret, step: step + 2), secret: Self.secret, at: now, after: nil) == nil)
    #expect(TOTP.check(TOTP.code(secret: Self.secret, step: step - 2), secret: Self.secret, at: now, after: nil) == nil)
    // The code that worked last, and every one before it, doesn't work again.
    #expect(TOTP.check(current, secret: Self.secret, at: now, after: step) == nil)
    #expect(TOTP.check(before, secret: Self.secret, at: now, after: step) == nil)
    #expect(TOTP.check(after, secret: Self.secret, at: now, after: step) == step + 1)
  }

  @Test("Typed codes that can't be one are refused")
  func damaged() {
    let now = Date(timeIntervalSince1970: 1_234_567_890)
    let code = TOTP.code(secret: Self.secret, step: TOTP.step(at: now))
    for typed in ["", "12345", "1234567", String(code.dropLast()) + "x", " " + code, code + " ", "١٢٣٤٥٦", String(repeating: "9", count: 1000)] {
      #expect(TOTP.check(typed, secret: Self.secret, at: now, after: nil) == nil)
    }
    #expect(TOTP.check(code, secret: Data(), at: now, after: nil) == nil)
    #expect(TOTP.check(code, secret: Data("another secret of 20b".utf8), at: now, after: nil) == nil)
  }

  @Test("A new secret has 160 random bits")
  func secrets() {
    let first = TOTP.secret(), second = TOTP.secret()
    #expect(first.count == 20)
    #expect(first != second)
  }

  @Test("The address for the authenticator app")
  func uri() {
    #expect(
      TOTP.uri(name: "anna", secret: Self.secret)
        == "otpauth://totp/Swirl:anna?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Swirl&algorithm=SHA1&digits=6&period=30")
    // A name with spaces, a colon or other letters is written so that the label still has one colon.
    let uri = TOTP.uri(name: "Anna's laptop: Ü", secret: Self.secret)
    #expect(uri.hasPrefix("otpauth://totp/Swirl:Anna%27s%20laptop%3A%20%C3%9C?secret="))
  }
}

@Suite("Base32 for authenticator apps")
struct Base32Tests {
  @Test("RFC 4648's examples, without the padding")
  func examples() {
    let examples = ["": "", "f": "MY", "fo": "MZXQ", "foo": "MZXW6", "foob": "MZXW6YQ", "fooba": "MZXW6YTB", "foobar": "MZXW6YTBOI"]
    for (plain, encoded) in examples {
      #expect(Base32.encode(Data(plain.utf8)) == encoded)
      #expect(Base32.decode(encoded) == Data(plain.utf8))
    }
  }

  @Test("Reading takes either case, padding and the spaces people type")
  func reading() {
    #expect(Base32.decode("mzxw6ytboi") == Data("foobar".utf8))
    #expect(Base32.decode("MZXW 6YTB OI") == Data("foobar".utf8))
    #expect(Base32.decode("MY======") == Data("f".utf8))
  }

  @Test("What isn't Base32 is refused")
  func damaged() {
    for text in ["M1", "MZ!W", "MY=A", "MZ", "MZXW6YQ0", String(repeating: "A", count: 2000)] {
      #expect(Base32.decode(text) == nil)
    }
  }

  @Test("Any bytes come back as they went")
  func roundTrip() {
    for count in 0..<41 {
      let bytes = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
      #expect(Base32.decode(Base32.encode(bytes)) == bytes)
    }
  }
}
