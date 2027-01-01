import Crypto
import Foundation
import Testing

@testable import ServerWeb

/// Making a passkey (WebAuthn §7.1) and signing in with it (§7.2), with keys made in the test: what a browser sends works, and
/// each check fails on its own when only its part is different.
@Suite("Passkeys")
struct PasskeyTests {
  @Test func asksForTheThreeAlgorithms() {
    #expect(WebAuthn.algorithms == [-7, -8, -257])
  }

  @Test(arguments: [-7, -8, -257])
  func makesAPasskeyAndSignsInWithIt(algorithm: Int) throws {
    let authenticator = try TestAuthenticator(algorithm: algorithm)
    let passkey = try authenticator.passkey()
    #expect(passkey.id == Data(authenticator.id))
    #expect(passkey.publicKey == Data(authenticator.coseKey))
    #expect(passkey.algorithm == algorithm)
    #expect(passkey.signCount == 0)
    #expect(passkey.transports == ["internal"])
    #expect(passkey.created == PasskeyFixture.now)
    #expect(try PasskeyFixture.signIn(authenticator.assertion(), passkey: passkey) == 0)
    // Without a user handle, which an authenticator may leave out.
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: 9), passkey: passkey, userHandle: nil) == 9)
  }

  @Test func signsInWithWhatTheFileKept() throws {
    let authenticator = try TestAuthenticator(algorithm: -8)
    let passkey = try authenticator.passkey(signCount: 3)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    let kept = try decoder.decode(WebAuthn.Passkey.self, from: encoder.encode(passkey))
    #expect(kept == passkey)
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: 4), passkey: kept) == 4)
  }

  @Test func takesPasskeysThatAreBackedUp() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let synced = PasskeyFixture.be | PasskeyFixture.bs
    let passkey = try PasskeyFixture.register(authenticator.registration(flags: PasskeyFixture.made | synced))
    #expect(try PasskeyFixture.signIn(authenticator.assertion(flags: PasskeyFixture.signed | synced), passkey: passkey) == 0)
  }

  @Test func takesAnotherFormatAsNone() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let statement = CBORWrite.map([
      (CBORWrite.text("alg"), CBORWrite.int(-7)), (CBORWrite.text("sig"), CBORWrite.bytes([0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x01])),
    ])
    let passkey = try PasskeyFixture.register(authenticator.registration(format: "packed", statement: statement))
    #expect(passkey.publicKey == Data(authenticator.coseKey))
  }

  @Test func readsPastExtensions() throws {
    let authenticator = try TestAuthenticator(algorithm: -8)
    let extensions = CBORWrite.map([(CBORWrite.text("credProtect"), CBORWrite.int(2))])
    let passkey = try PasskeyFixture.register(authenticator.registration(flags: PasskeyFixture.made | PasskeyFixture.ed, extensions: extensions))
    #expect(passkey.publicKey == Data(authenticator.coseKey))
    let assertion = try authenticator.assertion(flags: PasskeyFixture.signed | PasskeyFixture.ed, extensions: CBORWrite.map([]))
    #expect(try PasskeyFixture.signIn(assertion, passkey: passkey) == 0)
  }

  @Test func readsClientDataAsJSON() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let passkey = try authenticator.passkey()
    let challenge = Base64URL.encode(PasskeyFixture.signInChallenge)
    // Members in another order, white space, escapes, members it doesn't know, and crossOrigin false.
    let parts = [
      #"{ "origin" : "https:\/\/nas.local:7444","#, "\t", #""challenge":"\#(challenge)", "type":"webauthn\u002Eget", "crossOrigin":false,"#, "\n",
      #""other_keys_can_be_added_here":"do not compare clientDataJSON against a template","#,
      #""n":[1, -2.5e3, 0, 10E+2, true, null, {"\ud83d\ude00":"\u00e9"}], "tokenBinding":{"status":"supported"} } "#,
    ]
    let assertion = try authenticator.assertion(clientData: Data(parts.joined().utf8))
    #expect(try PasskeyFixture.signIn(assertion, passkey: passkey) == 0)
  }

  @Test func keepsOnlyTransportsThatLookLikeOnes() throws {
    let sent = ["internal", "hybrid", "internal", "USB", "", "a b", String(repeating: "x", count: 33), "nfc", "ble", "usb", "smart-card", "x1", "x2", "x3"]
    #expect(WebAuthn.hints(sent) == ["internal", "hybrid", "nfc", "ble", "usb", "smart-card", "x1", "x2"])
    let authenticator = try TestAuthenticator(algorithm: -8)
    let passkey = try PasskeyFixture.register(authenticator.registration(), transports: ["usb", "Bad", "usb"])
    #expect(passkey.transports == ["usb"])
  }

  @Test func needsAChallengeOfItsOwn() throws {
    let authenticator = try TestAuthenticator(algorithm: -8)
    let made = authenticator.registration()
    let passkey = try PasskeyFixture.register(made)
    let assertion = try authenticator.assertion()
    for challenge in [Data(), Data(repeating: 1, count: 15)] {
      #expect(throws: WebAuthn.Failure.expired) { _ = try PasskeyFixture.register(made, challenge: challenge) }
      #expect(throws: WebAuthn.Failure.expired) { _ = try PasskeyFixture.signIn(assertion, passkey: passkey, challenge: challenge) }
    }
  }

  @Test func refusesAPasskeyThatWasntMadeForThisPage() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let challenge = PasskeyFixture.challenge
    var wrong = [
      authenticator.registration(clientData: PasskeyFixture.clientData("webauthn.get", challenge: challenge)),
      authenticator.registration(clientData: PasskeyFixture.clientData("webauthn.create", challenge: PasskeyFixture.signInChallenge)),
      authenticator.registration(clientData: PasskeyFixture.clientData("webauthn.create", challenge: challenge, more: #","crossOrigin":true"#)),
      authenticator.registration(
        clientData: PasskeyFixture.clientData("webauthn.create", challenge: challenge, more: #","tokenBinding":{"status":"present","id":"AAAA"}"#)),
      authenticator.registration(rpID: "other.local"),
      authenticator.registration(rpID: "nas.local:7444"),
      authenticator.registration(flags: PasskeyFixture.made & ~PasskeyFixture.up),
      authenticator.registration(flags: PasskeyFixture.made & ~PasskeyFixture.uv),
    ]
    for origin in ["https://nas.local", "http://nas.local:7444", "https://NAS.local:7444", "https://nas.local:7444/", "https://evil.example"] {
      wrong.append(authenticator.registration(clientData: PasskeyFixture.clientData("webauthn.create", challenge: challenge, origin: origin)))
    }
    for refused in wrong {
      #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.register(refused) }
    }
    _ = try PasskeyFixture.register(authenticator.registration())
  }

  @Test func refusesWhatIsntANewPasskey() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let invalid = [
      // No new passkey, or one that's backed up without being allowed to be.
      authenticator.registration(flags: PasskeyFixture.signed, credential: []),
      authenticator.registration(flags: PasskeyFixture.made | PasskeyFixture.bs),
      // "none" with a statement, and a statement that isn't a map.
      authenticator.registration(statement: CBORWrite.map([(CBORWrite.text("sig"), CBORWrite.bytes([1]))])),
      authenticator.registration(format: "packed", statement: CBORWrite.array([])),
      // Extensions without their flag, and the flag without extensions.
      authenticator.registration(extensions: CBORWrite.map([])),
      authenticator.registration(flags: PasskeyFixture.made | PasskeyFixture.ed),
      // Credential ids that are empty or longer than 1023 bytes, and a key that isn't one of the three.
      authenticator.registration(credential: authenticator.credentialData(id: [])),
      authenticator.registration(credential: authenticator.credentialData(id: [UInt8](repeating: 7, count: 1024))),
      authenticator.registration(
        credential: authenticator.credentialData(key: CBORWrite.map([(CBORWrite.int(1), CBORWrite.int(4)), (CBORWrite.int(3), CBORWrite.int(5))]))),
      // Client data that isn't a JSON object.
      authenticator.registration(clientData: Data("[]".utf8)),
    ]
    for refused in invalid {
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.register(refused) }
    }
    let longest = try PasskeyFixture.register(authenticator.registration(credential: authenticator.credentialData(id: [UInt8](repeating: 7, count: 1023))))
    #expect(longest.id == Data(repeating: 7, count: 1023))
  }

  @Test func refusesAttestationObjectsThatArentOne() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let client = PasskeyFixture.clientData("webauthn.create", challenge: PasskeyFixture.challenge)
    let data = CBORWrite.bytes(PasskeyFixture.authenticatorData(flags: PasskeyFixture.made, credential: authenticator.credentialData()))
    let fmt = CBORWrite.text("fmt"), statement = CBORWrite.text("attStmt"), authData = CBORWrite.text("authData")
    let none = CBORWrite.text("none"), empty = CBORWrite.map([])
    let whole = CBORWrite.map([(fmt, none), (statement, empty), (authData, data)])
    let deep = CBORWrite.map([(CBORWrite.text("x5c"), [UInt8](repeating: 0x81, count: 20) + [0x80])])
    let large = CBORWrite.map([(CBORWrite.text("x5c"), CBORWrite.bytes([UInt8](repeating: 0, count: 65_536)))])
    let objects: [[UInt8]] = [
      CBORWrite.map([(statement, empty), (authData, data)]),
      CBORWrite.map([(fmt, CBORWrite.int(0)), (statement, empty), (authData, data)]),
      CBORWrite.map([(fmt, none), (authData, data)]),
      CBORWrite.map([(fmt, none), (statement, empty)]),
      CBORWrite.map([(fmt, none), (statement, empty), (authData, CBORWrite.text("data"))]),
      CBORWrite.map([(fmt, none), (statement, empty), (authData, data), (fmt, none)]),
      CBORWrite.array([none, empty, data]),
      whole + [0x00],
      // Too deep, in a statement that's otherwise never looked at.
      CBORWrite.map([(fmt, CBORWrite.text("packed")), (statement, deep), (authData, data)]),
      // Larger than 64 KB, which is refused before anything in it is read.
      CBORWrite.map([(fmt, CBORWrite.text("packed")), (statement, large), (authData, data)]),
    ]
    for object in objects {
      let refused = TestAuthenticator.Registration(clientData: client, attestationObject: Data(object))
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.register(refused) }
    }
    _ = try PasskeyFixture.register(TestAuthenticator.Registration(clientData: client, attestationObject: Data(whole)))
  }

  @Test(arguments: [-7, -8, -257])
  func refusesASignatureThatIsntThePasskeys(algorithm: Int) throws {
    let authenticator = try TestAuthenticator(algorithm: algorithm)
    let passkey = try authenticator.passkey()
    let assertion = try authenticator.assertion()
    let signature = [UInt8](assertion.signature)
    let flipped = Data(signature.dropLast()) + [signature[signature.count - 1] ^ 0x01]
    let stranger = try TestAuthenticator(algorithm: algorithm).assertion()
    let other = PasskeyFixture.clientData("webauthn.get", challenge: PasskeyFixture.signInChallenge, more: #","extra":1"#)
    let wrong = [
      // Another authenticator's key.
      stranger,
      // The right key, but a signature with one bit changed, or over other client data or other authenticator data.
      assertion.with(signature: flipped), assertion.with(clientData: other),
      assertion.with(authenticatorData: Data(PasskeyFixture.authenticatorData(flags: PasskeyFixture.signed, signCount: 1))),
    ]
    for refused in wrong {
      #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(refused, passkey: passkey) }
    }
    #expect(try PasskeyFixture.signIn(assertion, passkey: passkey) == 0)
  }

  @Test func refusesSignaturesAndKeysOfTheWrongShape() throws {
    let key = P256.Signing.PrivateKey()
    let authenticator = TestAuthenticator(key: .p256(key))
    let passkey = try authenticator.passkey()
    let assertion = try authenticator.assertion()
    // ES256 comes in DER: the same signature as r and s side by side isn't one.
    let raw = try key.signature(for: assertion.authenticatorData + Data(SHA256.hash(data: assertion.clientData))).rawRepresentation
    let rawSignature = assertion.with(signature: raw)
    #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(rawSignature, passkey: passkey) }
    for signature in [Data(), Data(repeating: 0x30, count: 1025)] {
      let refused = assertion.with(signature: signature)
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.signIn(refused, passkey: passkey) }
    }
    // A passkey whose algorithm isn't its key's, or whose key was damaged.
    #expect(throws: WebAuthn.Failure.invalid) {
      var other = passkey
      other.algorithm = -8
      _ = try PasskeyFixture.signIn(assertion, passkey: other)
    }
    #expect(throws: WebAuthn.Failure.invalid) {
      var other = passkey
      other.publicKey = passkey.publicKey.dropLast()
      _ = try PasskeyFixture.signIn(assertion, passkey: other)
    }
    // Ed25519's signatures have 64 bytes and RSA's as many as the modulus.
    let edwards = try TestAuthenticator(algorithm: -8)
    let edwardsKey = try edwards.passkey()
    let short = try edwards.assertion()
    let cut = short.with(signature: short.signature.dropLast())
    #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(cut, passkey: edwardsKey) }
  }

  @Test func refusesASignInForAnotherPageOrWithoutThePerson() throws {
    let authenticator = try TestAuthenticator(algorithm: -8)
    let passkey = try authenticator.passkey()
    let challenge = PasskeyFixture.signInChallenge
    let wrong = try [
      authenticator.assertion(clientData: PasskeyFixture.clientData("webauthn.create", challenge: challenge)),
      authenticator.assertion(clientData: PasskeyFixture.clientData("webauthn.get", challenge: PasskeyFixture.challenge)),
      authenticator.assertion(clientData: PasskeyFixture.clientData("webauthn.get", challenge: challenge, origin: "https://nas.local")),
      authenticator.assertion(clientData: PasskeyFixture.clientData("webauthn.get", challenge: challenge, more: #","crossOrigin":true"#)),
      authenticator.assertion(rpID: "other.local"),
      authenticator.assertion(flags: PasskeyFixture.uv),
      authenticator.assertion(flags: PasskeyFixture.up),
    ]
    for refused in wrong {
      #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(refused, passkey: passkey) }
    }
    // A user handle that isn't the web device's.
    let assertion = try authenticator.assertion()
    for handle in [Data("web-device-0000".utf8), Data()] {
      #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(assertion, passkey: passkey, userHandle: handle) }
    }
    // A new passkey where one signs in, a passkey backed up without being allowed to be, and client data without a challenge.
    let invalid = try [
      authenticator.assertion(flags: PasskeyFixture.signed | PasskeyFixture.at, credential: authenticator.credentialData()),
      authenticator.assertion(flags: PasskeyFixture.signed | PasskeyFixture.bs),
      authenticator.assertion(clientData: Data(#"{"type":"webauthn.get","origin":"https://nas.local:7444"}"#.utf8)),
    ]
    for refused in invalid {
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.signIn(refused, passkey: passkey) }
    }
  }

  @Test func wantsACounterThatGoesUp() throws {
    let authenticator = try TestAuthenticator(algorithm: -8)
    let passkey = try authenticator.passkey()
    // Passkeys that never count stay at 0, and a first count is taken.
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: 0), passkey: passkey) == 0)
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: 1), passkey: passkey) == 1)
    var counted = passkey
    counted.signCount = 5
    let kept = counted
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: 6), passkey: kept) == 6)
    // The same, a lower one or 0 again means that the key may have been copied.
    for lower in [UInt32(5), 4, 0] {
      let assertion = try authenticator.assertion(signCount: lower)
      #expect(throws: WebAuthn.Failure.wrong) { _ = try PasskeyFixture.signIn(assertion, passkey: kept) }
    }
    counted.signCount = UInt32.max - 1
    #expect(try PasskeyFixture.signIn(authenticator.assertion(signCount: UInt32.max), passkey: counted) == UInt32.max)
  }

  @Test func comparesBytesWhole() {
    #expect(WebAuthn.isEqual([1, 2, 3], [1, 2, 3]))
    #expect(WebAuthn.isEqual([], []))
    #expect(!WebAuthn.isEqual([1, 2, 3], [1, 2, 4]))
    #expect(!WebAuthn.isEqual([1, 2, 3], [1, 2]))
    #expect(!WebAuthn.isEqual([0, 2, 3], [1, 2, 3]))
  }
}
