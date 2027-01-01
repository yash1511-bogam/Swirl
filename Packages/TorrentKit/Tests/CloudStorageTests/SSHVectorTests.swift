#if os(Android) || os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation
#if canImport(Security)
import Security
#endif
import Testing
@testable import CloudStorage

/// Every cryptographic step of Swirl's own SSH client, with the test values its standards publish. Where a standard has
/// none, as for the exchange hash and the SSH framing of the ciphers, the expected bytes are laid out here by hand from the
/// standard's own description and the published values of its parts, and the code has to make the same.
@Suite("SSH test values") struct SSHVectorTests {
  static func hex(_ text: String) -> Data {
    let digits = Array(text.filter(\.isHexDigit))
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
  }

  static func word(_ data: Data, _ offset: Int) -> UInt32 { data.dropFirst(offset).prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) } }

  /// ChaCha20's key stream for RFC 8439's 96-bit nonce and 32-bit counter, which are Bernstein's 64-bit counter and nonce.
  static func stream(key: Data, nonce: Data, counter: UInt32, count: Int) -> Data {
    var output = Data(count: count)
    output.withUnsafeMutableBytes { out in
      key.withUnsafeBytes { key in
        ChaCha20.apply(out, key: key, nonce: (word(nonce, 4), word(nonce, 8)), counter: UInt64(counter) | UInt64(word(nonce, 0)) << 32)
      }
    }
    return output
  }

  static func poly(_ message: Data, _ key: Data) -> Data { key.withUnsafeBytes { key in message.withUnsafeBytes { Data(SSHPoly1305.tag($0, key: key)) } } }

  // MARK: ChaCha20 and Poly1305 (RFC 8439)

  @Test func chaCha20() {
    let key = Data(0..<32)
    // 2.3.2: the block function.
    #expect(
      Self.stream(key: key, nonce: Self.hex("000000090000004a00000000"), counter: 1, count: 64)
        == Self.hex("10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4ed2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e"))
    // A.1, test vector 1: everything zero, which Bernstein's ChaCha20 gives too.
    #expect(
      Self.stream(key: Data(count: 32), nonce: Data(count: 12), counter: 0, count: 64)
        == Self.hex("76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586"))
    // 2.6.2: the one-time Poly1305 key, the first half of block 0.
    #expect(
      Self.stream(key: Data(0x80...0x9F), nonce: Self.hex("000000000001020304050607"), counter: 0, count: 32)
        == Self.hex("8ad5a08b905f81cc815040274ab29471a833b637e3fd0da508dbb8e2fdd1a646"))
    // Short pieces get the same stream as whole blocks.
    let whole = Self.stream(key: key, nonce: Data(count: 12), counter: 7, count: 200)
    #expect(Self.stream(key: key, nonce: Data(count: 12), counter: 7, count: 75) == whole.prefix(75))
  }

  @Test func poly1305() {
    // 2.5.2.
    #expect(
      Self.poly(Data("Cryptographic Forum Research Group".utf8), Self.hex("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"))
        == Self.hex("a8061dc1305136c6c22b8baf0c0127a9"))
    // A.3: the edges of the arithmetic, with r and s as given.
    let two = Self.hex("02") + Data(count: 15), one = Self.hex("01") + Data(count: 15), zero = Data(count: 16), ones = Data(repeating: 0xFF, count: 16)
    #expect(Self.poly(ones, two + zero) == Self.hex("03") + Data(count: 15))
    #expect(Self.poly(two, two + ones) == Self.hex("03") + Data(count: 15))
    #expect(Self.poly(ones + Self.hex("f0") + Data(repeating: 0xFF, count: 15) + Self.hex("11") + Data(count: 15), one + zero) == Self.hex("05") + Data(count: 15))
    #expect(Self.poly(ones + Self.hex("fb") + Data(repeating: 0xFE, count: 15) + Data(repeating: 0x01, count: 16), one + zero) == zero)
    #expect(Self.poly(Self.hex("fd") + Data(repeating: 0xFF, count: 15), two + zero) == Self.hex("fa") + Data(repeating: 0xFF, count: 15))
    // A.3, test vector 1: a zero key gives a zero tag.
    #expect(Self.poly(Data(count: 64), Data(count: 32)) == zero)
  }

  // MARK: The ciphers as SSH frames packets

  /// chacha20-poly1305@openssh.com (OpenSSH's PROTOCOL.chacha20poly1305), built here from the parts that RFC 8439's values
  /// confirm: the length with the second key, the rest with the first from block 1 on, and Poly1305 with block 0's key.
  @Test func chaCha20Poly1305Packets() async throws {
    let key = Data((0..<64).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }), sequence: UInt32 = 0x0102_0304
    var sealing = PacketCipher("chacha20-poly1305@openssh.com", mac: "", key: key, nonce: Data(count: 16), macKey: Data())
    let payload = Data("Swirl".utf8)
    let packet = try sealing.seal(payload, sequence: sequence)
    // 1 byte of padding length, 5 of payload, then padding to 8 bytes, of which there are at least 4.
    #expect(packet.count == 4 + 16 + 16)
    let nonce = Data(count: 4) + withUnsafeBytes(of: UInt64(sequence).bigEndian) { Data($0) }
    let length = zip(Self.hex("00000010"), Self.stream(key: key.suffix(32), nonce: nonce, counter: 0, count: 4)).map { $0 ^ $1 }
    #expect(packet.prefix(4) == Data(length))
    let body = Data(zip(packet.dropFirst(4).prefix(16), Self.stream(key: key.prefix(32), nonce: nonce, counter: 1, count: 16)).map { $0 ^ $1 })
    #expect(body.first == 10 && body.dropFirst().prefix(5) == payload)
    let tag = Self.poly(packet.prefix(20), Self.stream(key: key.prefix(32), nonce: nonce, counter: 0, count: 32))
    #expect(packet.suffix(16) == tag)
    #expect(try await Self.open(packet, "chacha20-poly1305@openssh.com", key: key, sequence: sequence) == payload)
    // Any changed bit, and another packet number, are refused before anything is decrypted.
    // A length that changes is either too long or doesn't fit the blocks; a changed byte after it breaks the tag.
    for index in [0, 1, 4, 19, 20, 35] {
      var changed = packet
      changed[index] ^= 0x40
      await #expect(throws: CloudError.tampered) { try await Self.open(changed, "chacha20-poly1305@openssh.com", key: key, sequence: sequence) }
    }
    await #expect(throws: CloudError.tampered) { try await Self.open(packet, "chacha20-poly1305@openssh.com", key: key, sequence: sequence + 1) }
  }

  static func open(_ packet: Data, _ name: String, mac: String = "", key: Data, nonce: Data = Data(count: 16), macKey: Data = Data(), sequence: UInt32)
    async throws -> Data
  {
    var cipher = PacketCipher(name, mac: mac, key: key, nonce: nonce, macKey: macKey)
    var rest = packet
    return try await cipher.open(sequence: sequence) { count in
      guard rest.count >= count else { throw CloudError.offline }
      defer { rest = Data(rest.dropFirst(count)) }
      return Data(rest.prefix(count))
    }
  }

  /// AES-GCM as RFC 5647 frames packets: the length unencrypted but authenticated, blocks of 16, and the last 64 bits of the
  /// nonce counting packets. The cipher itself with McGrew and Viega's test cases 1 and 2.
  @Test func aesGCMPackets() async throws {
    let empty = try AES.GCM.seal(Data(), using: SymmetricKey(data: Data(count: 16)), nonce: AES.GCM.Nonce(data: Data(count: 12)))
    #expect(Data(empty.tag) == Self.hex("58e2fccefa7e3061367f1d57a4e7455a"))
    let zeros = try AES.GCM.seal(Data(count: 16), using: SymmetricKey(data: Data(count: 16)), nonce: AES.GCM.Nonce(data: Data(count: 12)))
    #expect(zeros.ciphertext == Self.hex("0388dace60b6a392f328c2b971b2fe78") && Data(zeros.tag) == Self.hex("ab6e47d42cec13bdf53a67b21257bddf"))

    let key = Data(repeating: 0x5A, count: 32), nonce = Self.hex("000102030405060708ffffff") + Data(count: 4)
    var sealing = PacketCipher("aes256-gcm@openssh.com", mac: "", key: key, nonce: nonce, macKey: Data())
    let first = try sealing.seal(Data([94, 1, 2, 3]), sequence: 0), second = try sealing.seal(Data([94, 4, 5, 6]), sequence: 1)
    for (packet, counter) in [(first, Self.hex("000102030405060708ffffff")), (second, Self.hex("000102030405060709000000"))] {
      let length = Int(packet.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
      #expect(length % 16 == 0 && packet.count == 4 + length + 16)
      let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: counter), ciphertext: packet.dropFirst(4).dropLast(16), tag: packet.suffix(16))
      let body = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: packet.prefix(4))
      #expect(Int(body[0]) >= 4 && body.count == length)
    }
    var opening = PacketCipher("aes256-gcm@openssh.com", mac: "", key: key, nonce: nonce, macKey: Data())
    var stream = first + second
    for expected in [Data([94, 1, 2, 3]), Data([94, 4, 5, 6])] {
      let opened = try await opening.open(sequence: 0) { count in
        defer { stream = Data(stream.dropFirst(count)) }
        return Data(stream.prefix(count))
      }
      #expect(opened == expected)
    }
    var changed = first
    changed[3] ^= 0x10
    await #expect(throws: CloudError.tampered) { try await Self.open(changed, "aes256-gcm@openssh.com", key: key, nonce: nonce, sequence: 0) }
  }

  /// HMAC-SHA2 with RFC 4231's test case 2, and how SSH uses it: over the packet's number and the plaintext (RFC 4253 6.4),
  /// or over the number and what's sent ("-etm").
  @Test func hmacPackets() async throws {
    let jefe = SymmetricKey(data: Data("Jefe".utf8)), text = Data("what do ya want for nothing?".utf8)
    #expect(Data(HMAC<SHA256>.authenticationCode(for: text, using: jefe)) == Self.hex("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"))
    #expect(
      Data(HMAC<SHA512>.authenticationCode(for: text, using: jefe))
        == Self.hex(
          "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737"))
    let key = Data(repeating: 0x11, count: 32), counter = Data(repeating: 0x22, count: 16), macKey = Data(repeating: 0x33, count: 64)
    for mac in PacketCipher.macs {
      var sealing = PacketCipher("aes256-ctr", mac: mac, key: key, nonce: counter, macKey: macKey.prefix(PacketCipher.macSize(mac)))
      let packet = try sealing.seal(Data([2, 9, 9, 9]), sequence: 7)
      let size = PacketCipher.macSize(mac), number = Data([0, 0, 0, 7]), sent = packet.dropLast(size)
      let decrypted = try AESCounter(key: key, counter: counter).apply(mac.contains("etm") ? Data(sent.dropFirst(4)) : Data(sent))
      let plain = mac.contains("etm") ? sent.prefix(4) + decrypted : decrypted
      let covered = mac.contains("etm") ? Data(sent) : plain
      let expected =
        size == 64
        ? Data(HMAC<SHA512>.authenticationCode(for: number + covered, using: SymmetricKey(data: macKey.prefix(64))))
        : Data(HMAC<SHA256>.authenticationCode(for: number + covered, using: SymmetricKey(data: macKey.prefix(32))))
      #expect(packet.suffix(size) == expected)
      #expect(plain.count % 16 == (mac.contains("etm") ? 4 : 0) && plain.dropFirst(5).prefix(4) == Data([2, 9, 9, 9]))
      #expect(try await Self.open(packet, "aes256-ctr", mac: mac, key: key, nonce: counter, macKey: macKey.prefix(size), sequence: 7) == Data([2, 9, 9, 9]))
      await #expect(throws: CloudError.tampered) {
        try await Self.open(packet, "aes256-ctr", mac: mac, key: key, nonce: counter, macKey: macKey.prefix(size), sequence: 8)
      }
    }
  }

  // MARK: Key exchange

  /// X25519 with RFC 7748's values (5.2, and 6.1's Alice and Bob), and K as RFC 8731 3.1 writes it: a number, with a zero in
  /// front only where its first bit is set.
  @Test func x25519() throws {
    let scalar = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex("a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4"))
    let point = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Self.hex("e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c"))
    #expect(try scalar.sharedSecretFromKeyAgreement(with: point).withUnsafeBytes { Data($0) } == Self.hex("c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"))
    let alice = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
    let bob = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))
    #expect(alice.publicKey.rawRepresentation == Self.hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"))
    #expect(bob.publicKey.rawRepresentation == Self.hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"))
    let shared = Self.hex("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
    #expect(try alice.sharedSecretFromKeyAgreement(with: bob.publicKey).withUnsafeBytes { Data($0) } == shared)
    var writer = SSHWriter()
    writer.number(shared)
    #expect(writer.data == Self.hex("00000020") + shared)
    var high = SSHWriter()
    high.number(Self.hex("0000c3da55"))
    #expect(high.data == Self.hex("0000000400c3da55"))
  }

  /// The exchange hash of curve25519-sha256 (RFC 8731, RFC 4253 8) for a key exchange between RFC 7748's Alice and Bob,
  /// written out by hand, and the keys made from it (RFC 4253 7.2). No SSH document publishes such a value.
  @Test func exchangeHashAndKeys() throws {
    let offer = Data([20]) + Data(count: 16) + Data(count: 40) + Data([0, 0, 0, 0, 0])
    let hostKey = Self.hex("0000000b") + Data("ssh-ed25519".utf8) + Self.hex("00000020") + Data(repeating: 0x42, count: 32)
    let alice = Self.hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a")
    let bob = Self.hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f")
    let secret = Self.hex("00000020 4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
    let transcript = SSHKeyAgreement.transcript(
      client: "SSH-2.0-Swirl", server: "SSH-2.0-OpenSSH_9.9", clientOffer: offer, serverOffer: offer, hostKey: hostKey, clientShare: alice, serverShare: bob,
      secret: secret)
    // The parts are a list of stated type: added up in one expression, they're too much for the compiler.
    let parts: [Data] = [
      Self.hex("0000000d"), Data("SSH-2.0-Swirl".utf8), Self.hex("00000013"), Data("SSH-2.0-OpenSSH_9.9".utf8), Self.hex("0000003e"), offer,
      Self.hex("0000003e"), offer, Self.hex("00000033"), hostKey, Self.hex("00000020"), alice, Self.hex("00000020"), bob, secret,
    ]
    let byHand = Data(parts.joined())
    #expect(transcript == byHand)
    let hash = Data(SHA256.hash(data: byHand))
    #expect(SSHHash.sha256.digest(transcript) == hash)
    // The first key is HASH(K || H || "A" || session id), and each part after it HASH(K || H || all before).
    let first = Data(SHA256.hash(data: secret + hash + Data("A".utf8) + hash)), second = Data(SHA256.hash(data: secret + hash + first))
    #expect(SSHHash.sha256.key("A", count: 64, secret: secret, hash: hash, session: hash) == first + second)
    #expect(SSHHash.sha256.key("A", count: 12, secret: secret, hash: hash, session: hash) == first.prefix(12))
    let long = Data(SHA512.hash(data: secret + hash + Data("C".utf8) + hash))
    #expect(SSHHash.sha512.key("C", count: 32, secret: secret, hash: hash, session: hash) == long.prefix(32))
  }

  /// mlkem768x25519-sha256: C_INIT is the ML-KEM-768 key and the X25519 key, S_REPLY the ciphertext and the server's X25519
  /// key, and K is SHA-256 of both secrets, written as a string, not a number.
  @Test func hybridSecret() throws {
    let agreement = try SSHKeyAgreement("mlkem768x25519-sha256")
    #expect(agreement.sent.count == 1184 + 32)
    let lattice = try MLKEM768.PublicKey(rawRepresentation: agreement.sent.prefix(1184))
    let sealed = try lattice.encapsulate(), server = Curve25519.KeyAgreement.PrivateKey()
    let classic = try server.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: agreement.sent.suffix(32)))
    let both = Data(SHA256.hash(data: sealed.sharedSecret.withUnsafeBytes { Data($0) } + classic.withUnsafeBytes { Data($0) }))
    #expect(try agreement.secret(sealed.encapsulated + server.publicKey.rawRepresentation) == Self.hex("00000020") + both)
    #expect(throws: CloudError.busy) { try agreement.secret(sealed.encapsulated) }
    // A point of small order makes zeros, which are refused (RFC 8731 3).
    let curve = try SSHKeyAgreement("curve25519-sha256")
    #expect(throws: CloudError.tampered) { try curve.secret(Data(count: 32)) }
    #expect(throws: CloudError.busy) { try curve.secret(Data(count: 31)) }
  }

  /// FIPS 203 itself, beyond a round trip: the key from a seed carries ρ = G(d || k) at its end, and a ciphertext that doesn't
  /// decrypt gives J(z || c), the implicit rejection of the final standard. G is SHA3-512, J SHAKE256, both checked with their
  /// own published values first.
  @Test func mlKem768() throws {
    #expect(
      Keccak.sha3_512(Data())
        == Self.hex(
          "a69f73cca23a9ac5c8b567dc185a756e97c982164fe25859e0d1dcc1475c80a615b2123af1f5f94c11e3e9402c3ac558f500199d95b6d3e301758586281dcd26"))
    #expect(
      Keccak.sha3_512(Data("abc".utf8))
        == Self.hex(
          "b751850b1a57168a5693cd924b6b096e08f621827444f70d884f5d0240d2712e10e116e9192af3c91a7ec57647e3934057340b4cf408d5a56592f8274eec53f0"))
    #expect(Keccak.shake256(Data(), count: 32) == Self.hex("46b9dd2b0ba88d13233b3feb743eeb243fcd52ea62b81b82b50c27646ed5762f"))

    let seed = Data((0..<64).map { UInt8($0) }), d = seed.prefix(32), z = seed.suffix(32)
    let key = try MLKEM768.PrivateKey(seedRepresentation: seed, publicKey: nil)
    let encapsulation = key.publicKey.rawRepresentation
    #expect(encapsulation.count == 1184)
    #expect(encapsulation.suffix(32) == Keccak.sha3_512(d + Data([3])).prefix(32))
    // Every coefficient of t̂ is below q = 3329 (FIPS 203 7.2).
    let coefficients = stride(from: 0, to: 1152, by: 3).flatMap { start -> [Int] in
      let a = Int(encapsulation[start]), b = Int(encapsulation[start + 1]), c = Int(encapsulation[start + 2])
      return [a | (b & 0x0F) << 8, b >> 4 | c << 4]
    }
    #expect(coefficients.allSatisfy { $0 < 3329 })
    let invalid = Data(count: 1088)
    #expect(try key.decapsulate(invalid).withUnsafeBytes { Data($0) } == Keccak.shake256(z + invalid, count: 32))
    let sealed = try key.publicKey.encapsulate()
    #expect(sealed.encapsulated.count == 1088)
    #expect(try key.decapsulate(sealed.encapsulated).withUnsafeBytes { Data($0) } == sealed.sharedSecret.withUnsafeBytes { Data($0) })
  }

  // MARK: Signatures

  static func blob(_ parts: [Data]) -> Data {
    var writer = SSHWriter()
    for part in parts { writer.string(part) }
    return writer.data
  }

  /// Ed25519 with RFC 8032 7.1's tests 1 to 3, as RFC 8709 wraps keys and signatures.
  @Test func ed25519() throws {
    let tests = [
      (
        "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
        "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
      ),
      (
        "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb", "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
        "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"
      ),
      (
        "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7", "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82",
        "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"
      ),
    ]
    for (secret, publicKey, message, signature) in tests {
      #expect(try Curve25519.Signing.PrivateKey(rawRepresentation: Self.hex(secret)).publicKey.rawRepresentation == Self.hex(publicKey))
      let key = Self.blob([Data("ssh-ed25519".utf8), Self.hex(publicKey)]), signed = Self.blob([Data("ssh-ed25519".utf8), Self.hex(signature)])
      #expect(try SSHHostKey.verify(key, signature: signed, of: Self.hex(message), using: "ssh-ed25519"))
      #expect(try !SSHHostKey.verify(key, signature: signed, of: Self.hex(message) + Data([0]), using: "ssh-ed25519"))
      // Another name, or anything after the signature, isn't the same signature.
      #expect(try !SSHHostKey.verify(key, signature: signed + Data([0]), of: Self.hex(message), using: "ssh-ed25519"))
      #expect(try !SSHHostKey.verify(key, signature: signed, of: Self.hex(message), using: "ecdsa-sha2-nistp256"))
    }
  }

  /// ECDSA on P-256 with RFC 6979 A.2.5's key and its signature of "sample" with SHA-256, as RFC 5656 3.1 wraps them: the
  /// curve's name in the key, and r and s as numbers.
  @Test func ecdsa() throws {
    let x = Self.hex("C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721")
    let point = Self.hex("04 60FED4BA255A9D31C961EB74C6356D68C049B8923B61FA6CE669622E60F29FB6 7903FE1008B8BC99A41AE9E95628BC64F2F1B20C2D7E9F5177A3C294D4462299")
    #expect(try P256.Signing.PrivateKey(rawRepresentation: x).publicKey.x963Representation == point)
    let key = Self.blob([Data("ecdsa-sha2-nistp256".utf8), Data("nistp256".utf8), point])
    var numbers = SSHWriter()
    numbers.number(Self.hex("EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716"))
    numbers.number(Self.hex("F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8"))
    let signed = Self.blob([Data("ecdsa-sha2-nistp256".utf8), numbers.data])
    #expect(try SSHHostKey.verify(key, signature: signed, of: Data("sample".utf8), using: "ecdsa-sha2-nistp256"))
    #expect(try !SSHHostKey.verify(key, signature: signed, of: Data("samples".utf8), using: "ecdsa-sha2-nistp256"))
    // A key that names another curve than its kind isn't taken.
    let mixed = Self.blob([Data("ecdsa-sha2-nistp256".utf8), Data("nistp384".utf8), point])
    #expect(try !SSHHostKey.verify(mixed, signature: signed, of: Data("sample".utf8), using: "ecdsa-sha2-nistp256"))
  }

  #if !os(Android)
  /// RSA with SHA-2 (RFC 8332): the signature names its hash, which has to be the one asked for, and SHA-1 ("ssh-rsa") isn't
  /// taken at all. PKCS #1 v1.5 signs the same way every time (RFC 8017 8.2), so the same key signs the same bytes twice.
  @Test func rsaWithSHA2() throws {
    let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as [CFString: Any] as CFDictionary
    let secret = try #require(SecKeyCreateRandomKey(attributes, nil)), der = try #require(SecKeyCopyExternalRepresentation(secret, nil)) as Data
    let numbers = DER.items(DER.items(der).first?.content ?? Data())
    let key = SSHUserKey.rsa(der: SymmetricKey(data: der), exponent: numbers[2].content, modulus: numbers[1].content)
    let data = Data("Swirl".utf8)
    for algorithm in ["rsa-sha2-512", "rsa-sha2-256"] {
      let signature = try key.sign(data, algorithm)
      #expect(try key.sign(data, algorithm) == signature)
      #expect(try SSHHostKey.verify(key.publicKey, signature: signature, of: data, using: algorithm))
      let other = algorithm == "rsa-sha2-512" ? "rsa-sha2-256" : "rsa-sha2-512"
      #expect(try !SSHHostKey.verify(key.publicKey, signature: signature, of: data, using: other))
      var reader = SSHReader(signature)
      _ = try reader.text()
      let renamed = Self.blob([Data(other.utf8), try reader.string()])
      #expect(try !SSHHostKey.verify(key.publicKey, signature: renamed, of: data, using: other))
      #expect(try !SSHHostKey.verify(key.publicKey, signature: Self.blob([Data("ssh-rsa".utf8), try SSHReader(signature).stringAfterName()]), of: data, using: "ssh-rsa"))
    }
    #expect(SSHHostKey.isUsable(key.publicKey))
    #expect(!SSHHostKey.names.contains("ssh-rsa") && !SSHHostKey.names.contains("ssh-dss"))
  }
  #endif

  // MARK: bcrypt_pbkdf

  /// Blowfish, whose tables bcrypt_pbkdf starts from and which Swirl works out from pi, with Eric Young's test values.
  @Test func blowfish() {
    for (key, plain, expected) in [
      ("0000000000000000", "0000000000000000", "4ef997456198dd78"), ("ffffffffffffffff", "ffffffffffffffff", "51866fd5b85ecb8a"),
      ("3000000000000000", "1000000000000001", "7d856f9a613063f2"),
    ] {
      var cipher = Blowfish()
      cipher.expand(key: Self.hex(key))
      let words = Blowfish.words(Self.hex(plain)), result = cipher.encrypt(words[0], words[1])
      #expect(String(format: "%08x%08x", result.0, result.1) == expected)
    }
  }

  #if os(macOS)
  /// bcrypt_pbkdf as OpenSSH uses it: ssh-keygen protects a key with a passphrase and a number of rounds, and Swirl opens it,
  /// with every cipher ssh-keygen offers for it, and refuses it with another passphrase.
  @Test(arguments: [("aes256-ctr", "1"), ("aes256-ctr", "16"), ("aes128-ctr", "3"), ("aes256-gcm@openssh.com", "8"), ("aes128-gcm@openssh.com", "2")])
  func bcryptPBKDF(_ cipher: String, _ rounds: String) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "bcrypt-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/ssh-keygen")
    process.arguments = ["-q", "-t", "ed25519", "-a", rounds, "-Z", cipher, "-N", "pass phrase", "-f", folder.appending(path: "key").path]
    try process.run()
    process.waitUntilExit()
    let text = try String(contentsOf: folder.appending(path: "key"), encoding: .utf8)
    let public_ = try String(contentsOf: folder.appending(path: "key.pub"), encoding: .utf8).split(separator: " ")[1]
    let key = try SSHUserKey(text, passphrase: "pass phrase")
    #expect(key.publicKey.base64EncodedString() == String(public_))
    #expect(throws: CloudError.invalidPrivateKey) { try SSHUserKey(text, passphrase: "pass phrasE") }
  }
  #endif

  // MARK: Fingerprints and secrets

  @Test func fingerprints() throws {
    let key = Self.blob([Data("ssh-ed25519".utf8), Self.hex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")])
    let line = KnownKeys.line(key, host: "nas.local", port: 2222)
    #expect(line.hasPrefix("[nas.local]:2222 ssh-ed25519 "))
    let server = ServerKey(host: "nas.local", line: line), digest = Data(SHA256.hash(data: key))
    let base64 = digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    #expect(server.fingerprint == "SHA256:" + base64)
    let hexadecimal = digest.map { String(format: "%02x", $0) }.joined(separator: ":")
    let md5 = Data(Insecure.MD5.hash(data: key)).map { String(format: "%02x", $0) }.joined(separator: ":")
    for typed in ["SHA256:" + base64, base64, base64 + "=", "  sha256:\(base64)\n", "256 SHA256:\(base64) root@nas (ED25519)", hexadecimal, "MD5:" + md5, md5.uppercased()] {
      #expect(server.matches(typed), "\(typed)")
    }
    for typed in ["", "SHA256:", String(base64.dropLast()), "SHA256:" + base64.replacingOccurrences(of: base64.prefix(1), with: base64.hasPrefix("A") ? "B" : "A"), "MD5:00", "hello"] {
      #expect(!server.matches(typed), "\(typed)")
    }
    #expect(ServerKey.isSame(server.fingerprint, as: base64) == true)
    #expect(ServerKey.isSame(server.fingerprint, as: hexadecimal) == true)
    #expect(ServerKey.isSame(server.fingerprint, as: "SHA256:" + String(repeating: "A", count: 43)) == false)
    #expect(ServerKey.isSame(server.fingerprint, as: md5) == nil)
    #expect(ServerKey.isSame(server.fingerprint, as: "SHA2") == nil)
    // Several keys in the order they came, without lines that aren't keys.
    let other = Self.blob([Data("ssh-ed25519".utf8), Data(repeating: 7, count: 32)])
    let text = [line, "# a comment", "@revoked nas.local ssh-ed25519 " + other.base64EncodedString(), KnownKeys.line(other, host: "nas.local", port: 2222)].joined(separator: "\n")
    #expect(KnownKeys(text).keys == [key, other])
    #expect(KnownKeys("nas.local ssh-rsa " + key.base64EncodedString()).isEmpty)
  }

  @Test func secrets() {
    #expect(Secrets.isEqual(Data([1, 2, 3]), Data([1, 2, 3])))
    #expect(!Secrets.isEqual(Data([1, 2, 3]), Data([1, 2, 4])) && !Secrets.isEqual(Data([1, 2, 3]), Data([1, 2])))
    var secret = Data("password".utf8)
    secret.wipe()
    #expect(secret == Data(count: 8))
    var bytes: [UInt8] = [9, 9]
    bytes.wipe()
    #expect(bytes == [0, 0])
    #expect(Data(count: 32).withUnsafeBytes(Secrets.isZero) && !Data([0, 1]).withUnsafeBytes(Secrets.isZero))
  }
}

extension SSHReader {
  /// The second piece of a blob, after its name.
  fileprivate func stringAfterName() throws -> Data {
    var copy = self
    _ = try copy.text()
    return try copy.string()
  }
}

/// Keccak-f[1600] (FIPS 202), only for checking ML-KEM's values here: SHA3-512 and SHAKE256.
enum Keccak {
  private static let rounds: [UInt64] = [
    0x0000_0000_0000_0001, 0x0000_0000_0000_8082, 0x8000_0000_0000_808A, 0x8000_0000_8000_8000, 0x0000_0000_0000_808B, 0x0000_0000_8000_0001,
    0x8000_0000_8000_8081, 0x8000_0000_0000_8009, 0x0000_0000_0000_008A, 0x0000_0000_0000_0088, 0x0000_0000_8000_8009, 0x0000_0000_8000_000A,
    0x0000_0000_8000_808B, 0x8000_0000_0000_008B, 0x8000_0000_0000_8089, 0x8000_0000_0000_8003, 0x8000_0000_0000_8002, 0x8000_0000_0000_0080,
    0x0000_0000_0000_800A, 0x8000_0000_8000_000A, 0x8000_0000_8000_8081, 0x8000_0000_0000_8080, 0x0000_0000_8000_0001, 0x8000_0000_8000_8008,
  ]
  private static let rotations = [1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44]
  private static let lanes = [10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1]

  private static func permute(_ state: inout [UInt64]) {
    for round in rounds {
      var columns = (0..<5).map { state[$0] ^ state[$0 + 5] ^ state[$0 + 10] ^ state[$0 + 15] ^ state[$0 + 20] }
      for x in 0..<5 {
        let t = columns[(x + 4) % 5] ^ (columns[(x + 1) % 5] << 1 | columns[(x + 1) % 5] >> 63)
        for y in stride(from: 0, to: 25, by: 5) { state[y + x] ^= t }
      }
      var carried = state[1]
      for (index, lane) in lanes.enumerated() {
        let next = state[lane]
        state[lane] = carried << UInt64(rotations[index]) | carried >> UInt64(64 - rotations[index])
        carried = next
      }
      for y in stride(from: 0, to: 25, by: 5) {
        columns = (0..<5).map { state[y + $0] }
        for x in 0..<5 { state[y + x] = columns[x] ^ (~columns[(x + 1) % 5] & columns[(x + 2) % 5]) }
      }
      state[0] ^= round
    }
  }

  private static func sponge(_ message: Data, rate: Int, suffix: UInt8, count: Int) -> Data {
    var state = [UInt64](repeating: 0, count: 25)
    var padded = [UInt8](message) + [suffix]
    while padded.count % rate != 0 { padded.append(0) }
    padded[padded.count - 1] |= 0x80
    for start in stride(from: 0, to: padded.count, by: rate) {
      for lane in 0..<rate / 8 {
        state[lane] ^= (0..<8).reduce(UInt64(0)) { $0 | UInt64(padded[start + lane * 8 + $1]) << UInt64(8 * $1) }
      }
      permute(&state)
    }
    var output = Data()
    while true {
      for lane in 0..<rate / 8 {
        for byte in 0..<8 {
          guard output.count < count else { return output }
          output.append(UInt8(truncatingIfNeeded: state[lane] >> UInt64(8 * byte)))
        }
      }
      permute(&state)
    }
  }

  static func sha3_512(_ message: Data) -> Data { sponge(message, rate: 72, suffix: 0x06, count: 64) }
  static func shake256(_ message: Data, count: Int) -> Data { sponge(message, rate: 136, suffix: 0x1F, count: count) }
}
