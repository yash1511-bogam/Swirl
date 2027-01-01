import Crypto
import Foundation
import Testing

@testable import ServerWeb

/// What strangers can send instead of a passkey: damaged CBOR, authenticator data and client data are refused with a failure,
/// never by trapping, reading beyond the input or going deeper than 16 levels.
@Suite("Damaged passkeys")
struct HostilePasskeyTests {
  @Test func readsTheCBORThatWebAuthnUses() throws {
    func read(_ bytes: [UInt8]) throws(WebAuthn.Failure) -> WebAuthn.CBOR { try WebAuthn.CBORReader.read(Data(bytes)) }
    #expect(try read([0x00]) == WebAuthn.CBOR.unsigned(0))
    #expect(try read([0x17]) == WebAuthn.CBOR.unsigned(23))
    #expect(try read([0x18, 0x18]) == WebAuthn.CBOR.unsigned(24))
    #expect(try read([0x19, 0x01, 0x00]) == WebAuthn.CBOR.unsigned(256))
    #expect(try read([0x1A, 0x00, 0x01, 0x00, 0x00]) == WebAuthn.CBOR.unsigned(65_536))
    #expect(try read([0x1B] + [UInt8](repeating: 0xFF, count: 8)) == WebAuthn.CBOR.unsigned(UInt64.max))
    #expect(try read([0x20]) == WebAuthn.CBOR.negative(0))
    #expect(try read([0x38, 0x63]) == WebAuthn.CBOR.negative(99))
    #expect(try read([0x3B] + [UInt8](repeating: 0xFF, count: 8)) == WebAuthn.CBOR.negative(UInt64.max))
    #expect(try read([0x40]) == WebAuthn.CBOR.bytes(Data()))
    #expect(try read([0x43, 1, 2, 3]) == WebAuthn.CBOR.bytes(Data([1, 2, 3])))
    #expect(try read([0x62, 0xC3, 0xA9]) == WebAuthn.CBOR.text("é"))
    #expect(try read([0x80]) == WebAuthn.CBOR.array([]))
    #expect(try read([0x82, 0x01, 0xF6]) == WebAuthn.CBOR.array([.unsigned(1), .null]))
    #expect(try read([0xA2, 0x01, 0xF4, 0x61, 0x61, 0xF5]) == WebAuthn.CBOR.map([.unsigned(1): .boolean(false), .text("a"): .boolean(true)]))
    // Integers as names, and as numbers that fit in an Int or don't.
    #expect(try read([0xA1, 0x22, 0x05])[-3] == WebAuthn.CBOR.unsigned(5))
    #expect(WebAuthn.CBOR.negative(0).intValue == -1)
    #expect(WebAuthn.CBOR.negative(UInt64(Int.max)).intValue == Int.min)
    #expect(WebAuthn.CBOR.negative(UInt64(Int.max) + 1).intValue == nil)
    #expect(WebAuthn.CBOR.unsigned(UInt64(Int.max)).intValue == Int.max)
    #expect(WebAuthn.CBOR.unsigned(UInt64.max).intValue == nil)
  }

  @Test(
    arguments: [
      // Nothing, or an argument cut short.
      [], [0x18], [0x19, 0x01], [0x1A, 0x00, 0x00, 0x00], [0x1B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
      // Additional information that means nothing yet, and indefinite lengths.
      [0x1C], [0x1D], [0x1E], [0x1F], [0x3F], [0x5F, 0x40, 0xFF], [0x7F, 0x60, 0xFF], [0x9F, 0xFF], [0xBF, 0xFF],
      // Tags, floating point numbers, undefined, other simple values and a lone break.
      [0xC0, 0x00], [0xC2, 0x41, 0x01], [0xD8, 0x18, 0x40], [0xF9, 0x3C, 0x00], [0xFA, 0x3F, 0x80, 0x00, 0x00],
      [0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], [0xF7], [0xF8, 0x20], [0xE0], [0xF3], [0xFF],
      // Lengths and counts beyond the input, up to the largest there are.
      [0x41], [0x5A, 0xFF, 0xFF, 0xFF, 0xFF, 0x00], [0x5B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], [0x7B, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x61],
      [0x9B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], [0x9A, 0x00, 0x01, 0x00, 0x00, 0x00], [0xBB, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], [0xA1, 0x01],
      [0x82, 0x01],
      // Text that isn't UTF-8: a broken sequence, an overlong one, a surrogate and a byte that's never in it.
      [0x62, 0xC3, 0x28], [0x62, 0xC0, 0xAF], [0x63, 0xED, 0xA0, 0x80], [0x61, 0xFF],
      // Names that are neither integers nor text.
      [0xA1, 0x41, 0x00, 0x00], [0xA1, 0x80, 0x00], [0xA1, 0xA0, 0x00], [0xA1, 0xF5, 0x00], [0xA1, 0xF6, 0x00],
      // A name twice, also when it's written in two ways.
      [0xA2, 0x01, 0x00, 0x01, 0x01], [0xA2, 0x18, 0x01, 0x00, 0x01, 0x01], [0xA2, 0x61, 0x61, 0x00, 0x61, 0x61, 0x01], [0xA2, 0x20, 0x00, 0x20, 0x00],
      // Something after the value.
      [0x00, 0x00], [0xA0, 0xA0], [0x40, 0x00],
    ] as [[UInt8]])
  func refusesCBORItDoesntRead(bytes: [UInt8]) {
    #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.CBORReader.read(Data(bytes)) }
  }

  @Test func readsSixteenLevelsAndNoMore() throws {
    let arrays = [UInt8](repeating: 0x81, count: 15) + [0x80]
    _ = try WebAuthn.CBORReader.read(Data(arrays))
    #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.CBORReader.read(Data([0x81] + arrays)) }
    let maps = Array([[UInt8]](repeating: [0xA1, 0x01], count: 15).joined()) + [0xA0]
    _ = try WebAuthn.CBORReader.read(Data(maps))
    #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.CBORReader.read(Data([0xA1, 0x01] + maps)) }
    // Far deeper input is refused at the seventeenth level, without going any deeper.
    let deep = [UInt8](repeating: 0x81, count: 60_000) + [0x80]
    #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.CBORReader.read(Data(deep)) }
  }

  @Test func refusesAuthenticatorDataThatDoesntAddUp() throws {
    let key = try TestAuthenticator(algorithm: -8).coseKey
    func data(flags: UInt8 = PasskeyFixture.made, _ parts: [UInt8]...) -> Data { Data(PasskeyFixture.authenticatorData(flags: flags) + parts.joined()) }
    let aaguid = [UInt8](repeating: 0, count: 16), length: [UInt8] = [0x00, 0x10], id = [UInt8](repeating: 1, count: 16)
    let made = PasskeyFixture.made, extended = PasskeyFixture.made | PasskeyFixture.ed, signed = PasskeyFixture.signed
    let invalid: [Data] = [
      // Shorter than its fixed part, or longer than 64 KB.
      Data(repeating: 0x05, count: 36), Data(repeating: 0x05, count: 64 * 1024 + 1),
      // Credential ids that are longer than what's there, empty, or longer than 1023 bytes, and a length cut short.
      data(aaguid, [0xFF, 0xFF], [UInt8](repeating: 1, count: 64), key), data(aaguid, [0x00, 0x00], key),
      data(aaguid, [0x04, 0x00], [UInt8](repeating: 1, count: 1024), key), data(aaguid, [0x00]),
      // No key, a key whose length is beyond everything, and something after the key.
      data(aaguid, length, id), data(aaguid, length, id, [0x5B], [UInt8](repeating: 0xFF, count: 8)), data(aaguid, length, id, key, [0x00]),
      // Extensions that aren't a map, a map with more members than bytes, extensions without their flag, the flag without
      // extensions, and something after them.
      data(flags: extended, aaguid, length, id, key, [0x80]), data(flags: extended, aaguid, length, id, key, [0xBB], [UInt8](repeating: 0xFF, count: 8)),
      data(flags: signed, [0xA0]), data(flags: signed | PasskeyFixture.ed), data(flags: signed | PasskeyFixture.ed, [0xA0, 0x00]),
      // Backed up without being allowed to be, and a new passkey's flag without one.
      data(flags: signed | PasskeyFixture.bs), data(flags: made),
    ]
    for bytes in invalid {
      #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.AuthenticatorData(bytes) }
    }
    // The longest id there may be, with every flag, extensions and a counter.
    let extensions = CBORWrite.map([(CBORWrite.text("credProtect"), CBORWrite.int(2))])
    let attested = aaguid + [0x03, 0xFF] + [UInt8](repeating: 1, count: 1023)
    let full = Data(PasskeyFixture.authenticatorData(flags: 0xDD, signCount: 0x0102_0304) + attested + key + extensions)
    let parsed = try WebAuthn.AuthenticatorData(full)
    #expect(parsed.signCount == 0x0102_0304)
    #expect(parsed.credential?.id == Data(repeating: 1, count: 1023))
    #expect(parsed.credential?.publicKey == Data(key))
    #expect(parsed.flags.contains(.extensions))
  }

  @Test func refusesKeysThatArentWhatTheyClaim() throws {
    let raw = [UInt8](P256.Signing.PrivateKey().publicKey.rawRepresentation)
    let x = Array(raw[0..<32]), y = Array(raw[32..<64])
    let ed = [UInt8](Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
    // RSA's numbers only have to look like a key until a signature is checked.
    let n = [0xC5] + [UInt8](repeating: 0x5A, count: 254) + [0x01], e: [UInt8] = [0x01, 0x00, 0x01]
    func key(_ pairs: [(Int, [UInt8])]) -> Data { Data(CBORWrite.map(pairs.map { (CBORWrite.int($0.0), $0.1) })) }
    func ec2(kty: Int = 2, alg: Int = -7, crv: Int = 1, x: [UInt8], y: [UInt8]) -> Data {
      key([(1, CBORWrite.int(kty)), (3, CBORWrite.int(alg)), (-1, CBORWrite.int(crv)), (-2, CBORWrite.bytes(x)), (-3, CBORWrite.bytes(y))])
    }
    func okp(kty: Int = 1, alg: Int = -8, crv: Int = 6, x: [UInt8]) -> Data {
      key([(1, CBORWrite.int(kty)), (3, CBORWrite.int(alg)), (-1, CBORWrite.int(crv)), (-2, CBORWrite.bytes(x))])
    }
    func rsa(alg: Int = -257, n: [UInt8], e: [UInt8]) -> Data {
      key([(1, CBORWrite.int(3)), (3, CBORWrite.int(alg)), (-1, CBORWrite.bytes(n)), (-2, CBORWrite.bytes(e))])
    }
    // What's right, also with a modulus that has a zero in front, and with a member nobody asked for.
    let padded = [0] + n, other = [(-2, CBORWrite.bytes(ed)), (7, CBORWrite.text("x"))]
    let right: [Data] = [ec2(x: x, y: y), okp(x: ed), rsa(n: padded, e: e), key([(1, CBORWrite.int(1)), (3, CBORWrite.int(-8)), (-1, CBORWrite.int(6))] + other)]
    let algorithms = try right.map { try WebAuthn.COSEKey($0).algorithm }
    #expect(algorithms == [-7, -8, -257, -8])
    let longY = y + [0], shortX = Array(x.dropLast()), longEd = ed + [0], shortEd = Array(ed.dropLast())
    let small = [0x80] + [UInt8](repeating: 0xFF, count: 127), large = [0x01] + [UInt8](repeating: 0xFF, count: 1024), even = Array(n.dropLast()) + [0x02]
    let invalid: [Data] = [
      // Another curve, algorithm or key type, a coordinate of the wrong length or missing, the compressed form, and a point
      // that isn't on the curve.
      ec2(crv: 2, x: x, y: y), ec2(alg: -35, x: x, y: y), ec2(alg: -8, x: x, y: y), ec2(kty: 1, x: x, y: y), ec2(x: shortX, y: y), ec2(x: x, y: longY),
      ec2(x: [UInt8](repeating: 1, count: 32), y: [UInt8](repeating: 2, count: 32)),
      key([(1, CBORWrite.int(2)), (3, CBORWrite.int(-7)), (-1, CBORWrite.int(1)), (-2, CBORWrite.bytes(x))]),
      key([(1, CBORWrite.int(2)), (3, CBORWrite.int(-7)), (-1, CBORWrite.int(1)), (-2, CBORWrite.bytes(x)), (-3, [0xF5])]),
      // X25519 instead of Ed25519, another algorithm or key type, and keys of the wrong length.
      okp(crv: 4, x: ed), okp(alg: -7, x: ed), okp(kty: 2, x: ed), okp(x: longEd), okp(x: shortEd),
      // PS256 and RS1, fewer than 2048 bits or more than 8192, an even modulus, exponents that aren't odd numbers from 3 in
      // 32 bits, and numbers that are missing.
      rsa(alg: -37, n: n, e: e), rsa(alg: -65_535, n: n, e: e), rsa(n: small, e: e), rsa(n: large, e: e), rsa(n: even, e: e), rsa(n: n, e: [0x01]),
      rsa(n: n, e: [0x01, 0x00, 0x00]), rsa(n: n, e: [0x01, 0x00, 0x00, 0x00, 0x01]), rsa(n: n, e: []), rsa(n: [], e: e),
      key([(1, CBORWrite.int(3)), (3, CBORWrite.int(-257)), (-1, CBORWrite.bytes(n))]),
      // No key type or algorithm, a symmetric key, an algorithm by its name, and no key at all.
      key([(3, CBORWrite.int(-7)), (-1, CBORWrite.int(1)), (-2, CBORWrite.bytes(x)), (-3, CBORWrite.bytes(y))]),
      key([(1, CBORWrite.int(2)), (-1, CBORWrite.int(1)), (-2, CBORWrite.bytes(x)), (-3, CBORWrite.bytes(y))]),
      key([(1, CBORWrite.int(4)), (3, CBORWrite.int(5)), (-1, CBORWrite.bytes(x))]),
      key([(1, CBORWrite.int(2)), (3, CBORWrite.text("ES256")), (-1, CBORWrite.int(1)), (-2, CBORWrite.bytes(x)), (-3, CBORWrite.bytes(y))]),
      Data(CBORWrite.array([CBORWrite.int(2), CBORWrite.int(-7)])), Data(CBORWrite.map([])),
    ]
    for bytes in invalid {
      #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.COSEKey(bytes) }
    }
  }

  @Test func refusesClientDataThatIsntOne() throws {
    let challenge = Base64URL.encode(PasskeyFixture.signInChallenge)
    let members = #""type":"webauthn.get","challenge":"\#(challenge)","origin":"https://nas.local:7444""#
    func check(_ bytes: [UInt8]) throws(WebAuthn.Failure) {
      try WebAuthn.ClientData.check(Data(bytes), type: "webauthn.get", challenge: PasskeyFixture.signInChallenge, origin: PasskeyFixture.party.origin)
    }
    func with(_ more: String) -> String { "{" + members + more + "}" }
    let unclosed = "{" + members, unopened = members + "}", after = with("") + "x", twice = with("") + "{}"
    let deeper = with(#","x":"# + String(repeating: "[", count: 16) + String(repeating: "]", count: 16))
    let deepest = with(#","x":"# + String(repeating: "[", count: 8_000) + String(repeating: "]", count: 8_000))
    let larger = with(#","x":""# + String(repeating: "a", count: 16 * 1024) + "\"")
    let invalid: [String] = [
      // Not an object, not whole, or with something after it.
      "", " ", "null", "[]", #""text""#, "{}", unclosed, unopened, after, twice, with(","),
      // A member twice, also when one is written with an escape, a member missing, or of the wrong kind.
      with(#","type":"webauthn.get""#), with(#","typ\u0065":"webauthn.get""#), #"{"type":"webauthn.get","origin":"https://nas.local:7444"}"#,
      #"{"type":"webauthn.get","challenge":1,"origin":"https://nas.local:7444"}"#, #"{"type":null,"challenge":"\#(challenge)","origin":"https://nas.local:7444"}"#,
      with(#","crossOrigin":"false""#), with(#","crossOrigin":null"#), with(#","crossOrigin":0"#), with(#","tokenBinding":"present""#),
      with(#","tokenBinding":{}"#),
      // Strings with a control character, an escape that isn't one, or surrogates that aren't a pair.
      with(",\"x\":\"a\nb\""), with(#","x":"\x""#), with(#","x":"\ud800""#), with(#","x":"\ud800\u0041""#), with(#","x":"\udc00""#),
      with(#","x":"\u12""#), with(#","x":"\u12G4""#),
      // Numbers and words that JSON doesn't have.
      with(#","x":01"#), with(#","x":1."#), with(#","x":.5"#), with(#","x":-"#), with(#","x":1e"#), with(#","x":1e+"#), with(#","x":+1"#),
      with(#","x":0x10"#), with(#","x":NaN"#), with(#","x":tru"#), with(#","x":True"#), with(#","x":falsey"#),
      // Names without quotes or colons, and arrays with a comma too many or too few.
      with(#",x:1"#), with(#","x" 1"#), with(#","x":[1,]"#), with(#","x":[1 2]"#),
      // Deeper than 16 levels, much deeper, and larger than 16 KB.
      deeper, deepest, larger,
    ]
    for text in invalid {
      #expect(throws: WebAuthn.Failure.invalid) { try check(Array(text.utf8)) }
    }
    // Bytes that aren't UTF-8 in a string, a name that isn't a string, and a byte order mark.
    let opening = Array(("{" + members + #","x":""#).utf8), closing = Array(#""}"#.utf8)
    for bad in [[0xC3, 0x28], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF4, 0x90, 0x80, 0x80], [0xFF], [0xE2, 0x82]] as [[UInt8]] {
      #expect(throws: WebAuthn.Failure.invalid) { try check(opening + bad + closing) }
    }
    let unnamed = Array(("{" + members + ",").utf8) + [0xC3, 0xA9] + Array(#"":1}"#.utf8), marked = [0xEF, 0xBB, 0xBF] + Array(with("").utf8)
    #expect(throws: WebAuthn.Failure.invalid) { try check(unnamed) }
    #expect(throws: WebAuthn.Failure.invalid) { try check(marked) }
    // Whole and readable, but for another ceremony, challenge or page.
    let wrong = [
      #"{"type":"webauthn.create","challenge":"\#(challenge)","origin":"https://nas.local:7444"}"#,
      #"{"type":"webauthn.get ","challenge":"\#(challenge)","origin":"https://nas.local:7444"}"#,
      #"{"type":"webauthn.get","challenge":"\#(challenge)=","origin":"https://nas.local:7444"}"#,
      #"{"type":"webauthn.get","challenge":"\#(Base64URL.encode(PasskeyFixture.challenge))","origin":"https://nas.local:7444"}"#,
      #"{"type":"webauthn.get","challenge":"\#(challenge)","origin":"https://nas.local:7445"}"#,
      with(#","crossOrigin":true"#), with(#","tokenBinding":{"status":"present"}"#),
    ]
    for text in wrong {
      #expect(throws: WebAuthn.Failure.wrong) { try check(Array(text.utf8)) }
    }
    // What JSON allows: white space around everything, 16 levels, every escape and number.
    try check(Array(("\n{\r\n\t" + members + " }\t ").utf8))
    try check(Array(with(#","x":"# + String(repeating: "[", count: 15) + String(repeating: "]", count: 15)).utf8))
    try check(Array(with(#","x":[-0.5e+10,0,1E5,-0,true,false,null,{},[],"\u00e9\ud83d\ude00\"\\\/\b\f\n\r\t"]"#).utf8))
  }

  @Test func refusesEveryTruncation() throws {
    let authenticator = try TestAuthenticator(algorithm: -7)
    let made = authenticator.registration()
    let passkey = try PasskeyFixture.register(made)
    let assertion = try authenticator.assertion()
    let object = [UInt8](made.attestationObject)
    for length in 0..<object.count {
      let cut = TestAuthenticator.Registration(clientData: made.clientData, attestationObject: Data(object.prefix(length)))
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.register(cut) }
    }
    let data = PasskeyFixture.authenticatorData(flags: PasskeyFixture.made, credential: authenticator.credentialData())
    for length in 0..<data.count {
      let cut = Data(data.prefix(length))
      #expect(throws: WebAuthn.Failure.invalid) { _ = try WebAuthn.AuthenticatorData(cut) }
    }
    let client = [UInt8](assertion.clientData), signed = [UInt8](assertion.authenticatorData)
    for length in 0..<client.count {
      let cut = assertion.with(clientData: Data(client.prefix(length)))
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.signIn(cut, passkey: passkey) }
    }
    for length in 0..<signed.count {
      let cut = assertion.with(authenticatorData: Data(signed.prefix(length)))
      #expect(throws: WebAuthn.Failure.invalid) { _ = try PasskeyFixture.signIn(cut, passkey: passkey) }
    }
  }

  @Test func neverTrapsOnRandomBytes() {
    var random = SeededRandom(state: 0x5357_4952_4C57)
    var read = 0
    for _ in 0..<5_000 {
      let count = Int.random(in: 0...48, using: &random)
      let bytes = Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) })
      if (try? WebAuthn.CBORReader.read(bytes)) != nil { read += 1 }
      _ = try? WebAuthn.AuthenticatorData(bytes)
      _ = try? WebAuthn.COSEKey(bytes)
      var reader = WebAuthn.JSONReader(bytes)
      _ = try? reader.document()
    }
    #expect(read < 5_000)
  }

  @Test(arguments: [-7, -8])
  func refusesDamagedCeremonies(algorithm: Int) throws {
    let authenticator = try TestAuthenticator(algorithm: algorithm)
    let extensions = CBORWrite.map([(CBORWrite.text("credProtect"), CBORWrite.int(1))])
    let made = authenticator.registration(flags: PasskeyFixture.made | PasskeyFixture.ed, extensions: extensions)
    let passkey = try PasskeyFixture.register(made)
    let assertion = try authenticator.assertion()
    var random = SeededRandom(state: UInt64(bitPattern: Int64(algorithm)))
    for _ in 0..<500 {
      // A changed attestation object may still be a passkey, but only one that can be read again at every sign-in.
      let object = TestAuthenticator.Registration(clientData: made.clientData, attestationObject: damaged(made.attestationObject, using: &random))
      if let kept = try? PasskeyFixture.register(object) {
        #expect(kept.id.count <= 1023)
        _ = try WebAuthn.COSEKey(kept.publicKey)
      }
      let client = TestAuthenticator.Registration(clientData: damaged(made.clientData, using: &random), attestationObject: made.attestationObject)
      _ = try? PasskeyFixture.register(client)
      // Whatever is changed in a sign-in is refused, since the signature covers all of it.
      let otherClient = assertion.with(clientData: damaged(assertion.clientData, using: &random))
      let otherData = assertion.with(authenticatorData: damaged(assertion.authenticatorData, using: &random))
      let otherSignature = assertion.with(signature: damaged(assertion.signature, using: &random))
      for refused in [otherClient, otherData, otherSignature] {
        #expect(throws: WebAuthn.Failure.self) { _ = try PasskeyFixture.signIn(refused, passkey: passkey) }
      }
    }
    #expect(try PasskeyFixture.signIn(assertion, passkey: passkey) == 0)
  }
}

/// `data` with one byte changed, at a place that `random` picks.
private func damaged(_ data: Data, using random: inout SeededRandom) -> Data {
  var bytes = [UInt8](data)
  guard !bytes.isEmpty else { return data }
  let index = Int.random(in: 0..<bytes.count, using: &random)
  bytes[index] ^= UInt8.random(in: 1...UInt8.max, using: &random)
  return Data(bytes)
}
