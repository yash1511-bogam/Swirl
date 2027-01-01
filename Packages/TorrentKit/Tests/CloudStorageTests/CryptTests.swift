import Foundation
import Testing
@testable import CloudStorage

/// The pieces of rclone's crypt, each against the published values of its standard: FIPS 197 for AES, RFC 7914 for
/// Salsa20/8, PBKDF2 and scrypt, RFC 8439 for Poly1305, and NaCl's own tests for HSalsa20, XSalsa20 and secretbox. Names
/// are checked against rclone's tests, which use the keys of an empty password: all zeros.
@Suite("Encryption in rclone's format")
struct CryptTests {
  static func bytes(_ hex: String) -> [UInt8] { Array(Data(hexString: hex.filter { !$0.isWhitespace }) ?? Data()) }

  static func zeroKeys(_ names: CloudEncryption.Names, folders: Bool = true, _ encoding: CloudEncryption.Encoding = .base32) -> CryptCipher {
    CryptCipher(keys: [UInt8](repeating: 0, count: CryptCipher.keyLength), names: names, encryptsFolderNames: folders, encoding: encoding)
  }

  // NaCl's tests: the key of Alice and Bob, the nonce, and the message with what it becomes.
  static let shared = bytes("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742")
  static let firstKey = bytes("1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389")
  static let secondKey = bytes("dc908dda0b9344a953629b733820778880f3ceb421bb61b91cbd4c3e66256ce4")
  static let nonce = bytes("69696ee955b62b73cd62bda875fc73d6 8219e0036b7a0b37")
  static let streamStart = bytes("eea6a7251c1e72916d11c2cb214d3c252539121d8e234e652d651fa4c8cff880")
  static let message = bytes(
    """
    be075fc53c81f2d5cf141316ebeb0c7b5228c52a4c62cbd44b66849b64244ffce5ecbaaf33bd751a1ac728d45e6c61296cdc3c01233561f4
    1db66cce314adb310e3be8250c46f06dceea3a7fa1348057e2f6556ad6b1318a024a838f21af1fde048977eb48f59ffd4924ca1c60902e52
    f0a089bc76897040e082f937763848645e0705
    """)
  static let sealed = bytes(
    """
    8e993b9f48681273c29650ba32fc76ce48332ea7164d96a4476fb8c531a1186ac0dfc17c98dce87b4da7f011ec48c97271d2c20f9b928fe2
    270d6fb863d51738b48eeee314a7cc8ab932164548e526ae90224368517acfeabd6bb3732bc0e9da99832b61ca01b6de56244a9e88d5f9b3
    7973f622a43d14a6599b1f654cb45a74e355a5
    """)
  static let tag = bytes("f3ffc7703f9400e52a7dfb4b3d3305d9")

  @Test func vectorsHaveTheirLengths() {
    #expect(Self.message.count == 131)
    #expect(Self.sealed.count == 131)
    #expect(Self.nonce.count == 24)
  }

  @Test func aesMatchesFIPS197() throws {
    let aes = AESBlocks(key: Self.bytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"))
    let plain = Self.bytes("00112233445566778899aabbccddeeff"), encrypted = Self.bytes("8ea2b7ca516745bfeafc49904b496089")
    #expect(try aes.encrypt(plain) == encrypted)
    #expect(try aes.decrypt(encrypted) == plain)
    // Every block by itself.
    #expect(try aes.encrypt(plain + plain) == encrypted + encrypted)
    #expect(throws: (any Error).self) { try aes.encrypt([1, 2, 3]) }
  }

  @Test func salsa8MatchesRFC7914() {
    let input = Self.bytes(
      "7e879a214f3ec9867ca940e641718f26baee555b8c61c1b50df846116dcd3b1dee24f319df9b3d8514121e4b5ac5aa3276021d2909c74829edebc68db8b8c25e")
    let output = Self.bytes(
      "a41f859c6608cc993b81cacb020cef05044b2181a2fd337dfd7b1c6396682f29b4393168e3c9e6bcfe6bc5b7a06d96bae424cc102c91745c24ad673dc7618f81")
    #expect(Scrypt.salsa8(input) == output)
  }

  @Test func hsalsa20AndXSalsa20MatchNaCl() {
    #expect(Salsa20.hsalsa20(key: SalsaKey(Self.shared), input: [UInt8](repeating: 0, count: 16)) == SalsaKey(Self.firstKey))
    #expect(Salsa20.hsalsa20(key: SalsaKey(Self.firstKey), input: Array(Self.nonce.prefix(16))) == SalsaKey(Self.secondKey))
    var stream = [UInt8](repeating: 0, count: 32)
    stream.withUnsafeMutableBytes { Salsa20.xsalsa20($0, key: SalsaKey(Self.firstKey), nonce: Self.nonce) }
    #expect(stream == Self.streamStart)
    // Starting anywhere in the stream gives what's there from the start, also across blocks.
    var whole = [UInt8](repeating: 0, count: 300), part = [UInt8](repeating: 0, count: 150)
    whole.withUnsafeMutableBytes { Salsa20.xsalsa20($0, key: SalsaKey(Self.firstKey), nonce: Self.nonce) }
    part.withUnsafeMutableBytes { Salsa20.xsalsa20($0, key: SalsaKey(Self.firstKey), nonce: Self.nonce, position: 77) }
    #expect(Array(whole[77..<227]) == part)
  }

  @Test func poly1305MatchesRFC8439AndNaCl() {
    let key = Self.bytes("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b")
    #expect(Poly1305.tag(Array("Cryptographic Forum Research Group".utf8), key: key) == Self.bytes("a8061dc1305136c6c22b8baf0c0127a9"))
    #expect(Poly1305.tag(Self.sealed, key: Self.streamStart) == Self.tag)
    // Given in pieces of any size, it's the same.
    for step in [1, 7, 16, 17, 100] {
      var mac = Poly1305(key: Self.streamStart)
      for start in stride(from: 0, to: Self.sealed.count, by: step) { mac.update(Self.sealed[start..<min(start + step, Self.sealed.count)]) }
      #expect(mac.finalize() == Self.tag)
    }
    #expect(Poly1305.tag([UInt8](), key: key).count == 16)
  }

  @Test func secretboxMatchesNaCl() {
    let key = SalsaKey(Self.firstKey)
    let box = SecretBox.seal(Data(Self.message), nonce: Self.nonce, key: key)
    #expect(Array(box) == Self.tag + Self.sealed)
    #expect(SecretBox.open(box, nonce: Self.nonce, key: key) == Data(Self.message))
    // Any changed byte, in the tag or the message, and it doesn't open.
    for index in [0, 15, 16, 80, box.count - 1] {
      var damaged = box
      damaged[index] ^= 0x01
      #expect(SecretBox.open(damaged, nonce: Self.nonce, key: key) == nil)
    }
    var other = Self.nonce
    other[23] ^= 0x01
    #expect(SecretBox.open(box, nonce: other, key: key) == nil)
    #expect(SecretBox.open(box, nonce: Self.nonce, key: SalsaKey(Self.secondKey)) == nil)
    #expect(SecretBox.open(Data(Self.tag.prefix(15)), nonce: Self.nonce, key: key) == nil)
  }

  @Test func pbkdf2MatchesRFC7914() {
    let derived = PBKDF2.sha256(password: Array("passwd".utf8), salt: Array("salt".utf8), iterations: 1, length: 64)
    #expect(
      derived
        == Self.bytes(
          "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783"))
  }

  @Test func scryptMatchesRFC7914() throws {
    #expect(
      try Scrypt.derive(password: [], salt: [], cost: 16, blockSize: 1, parallelism: 1, length: 64)
        == Self.bytes(
          "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906"))
    #expect(
      try Scrypt.derive(password: Array("password".utf8), salt: Array("NaCl".utf8), cost: 1024, blockSize: 8, parallelism: 16, length: 64)
        == Self.bytes(
          "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b3731622eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640"))
    #expect(throws: Scrypt.Failure.self) { try Scrypt.derive(password: [], salt: [], cost: 15, blockSize: 1, parallelism: 1, length: 64) }
    #expect(throws: Scrypt.Failure.self) { try Scrypt.derive(password: [], salt: [], cost: 1 << 21, blockSize: 8, parallelism: 1, length: 64) }
  }

  /// RFC 7914's third vector has rclone's parameters, and its second password is the salt.
  @Test func keysAreScryptWithRclonesParameters() throws {
    let keys = try CryptCipher.keys(password: "pleaseletmein", salt: "SodiumChloride")
    #expect(keys.count == 80)
    #expect(
      Array(keys.prefix(64))
        == Self.bytes(
          "7023bdcb3afd7348461c06cd81fd38ebfda8fbba904f8e3ea9b543f6545da1f2d5432955613f0fcf62d49705242a9af9e61e85dc0d651e40dfcf017b45575887"))
    #expect(try CryptCipher.keys(password: "", salt: "") == [UInt8](repeating: 0, count: 80))
    // Without a second password, rclone's own salt.
    #expect(try CryptCipher.keys(password: "pleaseletmein", salt: "") != keys)
  }

  // MARK: Names

  @Test func namesEncryptLikeRclone() throws {
    let standard = Self.zeroKeys(.standard)
    #expect(try standard.encryptedPath("1", isFolder: false) == "p0e52nreeaj0a5ea7s64m4j72s")
    #expect(try standard.encryptedPath("1/12", isFolder: false) == "p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1ng")
    #expect(
      try standard.encryptedPath("1/12/123", isFolder: false)
        == "p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1ng/qgm4avr35m5loi1th53ato71v0")
    #expect(try standard.encryptedPath("1/12", isFolder: true) == "p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1ng")
    #expect(try standard.encryptedName("1", isFolder: true) == "p0e52nreeaj0a5ea7s64m4j72s")

    let base64 = Self.zeroKeys(.standard, .base64)
    #expect(try base64.encryptedPath("1", isFolder: false) == "yBxRX25ypgUVyj8MSxJnFw")
    #expect(try base64.encryptedPath("12", isFolder: false) == "qQUDHOGN_jVdLIMQzYrhvA")
    #expect(try base64.encryptedPath("123", isFolder: false) == "1CxFf2Mti1xIPYlGruDh-A")

    let plainFolders = Self.zeroKeys(.standard, folders: false)
    #expect(try plainFolders.encryptedPath("1", isFolder: false) == "p0e52nreeaj0a5ea7s64m4j72s")
    #expect(try plainFolders.encryptedPath("1/12", isFolder: false) == "1/l42g6771hnv3an9cgc8cr2n1ng")
    #expect(try plainFolders.encryptedPath("1/12/123", isFolder: false) == "1/12/qgm4avr35m5loi1th53ato71v0")
    #expect(try plainFolders.encryptedPath("1/12", isFolder: true) == "1/12")

    let off = Self.zeroKeys(.off)
    #expect(try off.encryptedPath("1/12/123", isFolder: false) == "1/12/123.bin")
    #expect(try off.encryptedPath("1/12", isFolder: true) == "1/12")

    let obfuscated = Self.zeroKeys(.obfuscate)
    #expect(try obfuscated.encryptedPath("1/12/123/!hello", isFolder: false) == "49.6/99.23/150.890/53.!!lipps")
    #expect(
      try obfuscated.encryptedPath("1/12/123/!hello-v2001-02-03-040506-123", isFolder: false)
        == "49.6/99.23/150.890/53-v2001-02-03-040506-123.!!lipps")
    #expect(
      try obfuscated.encryptedPath("1/12/123/hello-v2001-02-03-040506-123.txt", isFolder: false)
        == "49.6/99.23/150.890/162.uryyB-v2001-02-03-040506-123.GKG")
    #expect(try obfuscated.encryptedPath("\u{A1}", isFolder: false) == "161.\u{E4}")
    #expect(try obfuscated.encryptedPath("\u{3A0}", isFolder: false) == "160.\u{3C2}")
    let obfuscatedFiles = Self.zeroKeys(.obfuscate, folders: false)
    #expect(try obfuscatedFiles.encryptedPath("1/12/123/!hello", isFolder: false) == "1/12/123/53.!!lipps")
  }

  @Test func namesDecryptLikeRclone() {
    let standard = Self.zeroKeys(.standard)
    #expect(standard.decryptedPath("p0e52nreeaj0a5ea7s64m4j72s", isFolder: false) == "1")
    #expect(standard.decryptedPath("p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1ng", isFolder: false) == "1/12")
    // rclone reads encrypted names in either case.
    #expect(standard.decryptedPath("p0e52nreeAJ0A5EA7S64M4J72S/L42G6771HNv3an9cgc8cr2n1ng", isFolder: false) == "1/12")
    #expect(
      standard.decryptedPath("p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1ng/qgm4avr35m5loi1th53ato71v0", isFolder: false) == "1/12/123")
    #expect(standard.decryptedPath("p0e52nreeaj0a5ea7s64m4j72s/l42g6771hnv3an9cgc8cr2n1/qgm4avr35m5loi1th53ato71v0", isFolder: false) == nil)
    #expect(standard.decryptedPath("p0e52nreeaj0a5ea7s64m4j72s-v2001-02-03-040506-123", isFolder: false) == "1-v2001-02-03-040506-123")
    #expect(Self.zeroKeys(.standard, folders: false).decryptedPath("1/12/qgm4avr35m5loi1th53ato71v0", isFolder: false) == "1/12/123")
    #expect(Self.zeroKeys(.standard, .base64).decryptedPath("1CxFf2Mti1xIPYlGruDh-A", isFolder: false) == "123")

    let off = Self.zeroKeys(.off)
    #expect(off.decryptedPath("1/12/123.bin", isFolder: false) == "1/12/123")
    #expect(off.decryptedPath("1/12/123.bix", isFolder: false) == nil)
    #expect(off.decryptedPath(".bin", isFolder: false) == nil)
    #expect(off.decryptedPath("1/12/123-v2001-02-03-040506-123.bin", isFolder: false) == "1/12/123-v2001-02-03-040506-123")
    #expect(
      off.decryptedPath("1/12/123-v1970-01-01-010101-123-v2001-02-03-040506-123.bin", isFolder: false)
        == "1/12/123-v1970-01-01-010101-123-v2001-02-03-040506-123")
    #expect(
      off.decryptedPath("1/12/123-v1970-01-01-010101-123-v2001-02-03-040506-123.txt.bin", isFolder: false)
        == "1/12/123-v1970-01-01-010101-123-v2001-02-03-040506-123.txt")

    let obfuscated = Self.zeroKeys(.obfuscate)
    #expect(obfuscated.decryptedPath("!.hello", isFolder: false) == "hello")
    #expect(obfuscated.decryptedPath("hello", isFolder: false) == nil)
    #expect(obfuscated.decryptedPath("161.\u{E4}", isFolder: false) == "\u{A1}")
    #expect(obfuscated.decryptedPath("160.\u{3C2}", isFolder: false) == "\u{3A0}")
    let obfuscatedFiles = Self.zeroKeys(.obfuscate, folders: false)
    #expect(obfuscatedFiles.decryptedPath("1/12/123/53.!!lipps", isFolder: false) == "1/12/123/!hello")
    #expect(obfuscatedFiles.decryptedPath("1/12/123/53-v2001-02-03-040506-123.!!lipps", isFolder: false) == "1/12/123/!hello-v2001-02-03-040506-123")
  }

  /// The name key adds to how far obfuscated names are turned: with every byte 1, that's 32 further.
  @Test func obfuscationDependsOnTheNameKey() throws {
    let keys = [UInt8](repeating: 0, count: 32) + [UInt8](repeating: 1, count: 32) + [UInt8](repeating: 0, count: 16)
    let cipher = CryptCipher(keys: keys, names: .obfuscate, encryptsFolderNames: true, encoding: .base32)
    // "1" is 49, so 49 is written; 49 + 32 = 81 turns digits by 81 % 9 + 1 = 1.
    #expect(try cipher.encryptedName("1", isFolder: false) == "49.2")
    // "a" is 97: 97 + 32 = 129 turns letters by 129 % 25 + 1 = 5.
    #expect(try cipher.encryptedName("a", isFolder: false) == "97.f")
    #expect(cipher.decryptedName("97.f", isFolder: false) == "a")
    #expect(Self.zeroKeys(.obfuscate).decryptedName("97.f", isFolder: false) != "a")
  }

  @Test(arguments: ["a", "Films", "Ünïcødé 🎬 名前.mkv", "!quoted!", "a.b.c", "x-v2023-02-29-120000-000.txt", String(repeating: "z", count: 143)])
  func everyKindOfNameComesBack(_ name: String) throws {
    for names in CloudEncryption.Names.allCases {
      for encoding in CloudEncryption.Encoding.allCases {
        let cipher = Self.zeroKeys(names, encoding)
        let encrypted = try cipher.encryptedName(name, isFolder: false)
        #expect(cipher.decryptedName(encrypted, isFolder: false) == name, "\(names) \(encoding)")
        #expect(encrypted.utf8.count <= 255)
        if names == .standard, name.count > 3 { #expect(!encrypted.contains(name)) }
      }
    }
  }

  @Test func encryptedNamesHaveRoomForAbout140Characters() throws {
    let base32 = Self.zeroKeys(.standard), base64 = Self.zeroKeys(.standard, .base64)
    #expect(try base32.encryptedName(String(repeating: "a", count: 143), isFolder: false).utf8.count == 231)
    #expect(try base32.encryptedName(String(repeating: "a", count: 144), isFolder: false).utf8.count == 256)
    #expect(try base64.encryptedName(String(repeating: "a", count: 175), isFolder: false).utf8.count == 235)
    #expect(try base64.encryptedName(String(repeating: "a", count: 176), isFolder: false).utf8.count == 256)
  }

  /// What decrypts has to be a name that works everywhere, whatever the service sends.
  @Test func hostileNamesAreRefused() throws {
    let cipher = Self.zeroKeys(.standard)
    for bad in ["a/b", "..", ".", "a\u{0}b", "line\nbreak"] {
      #expect(cipher.decryptedName(try cipher.encryptedName(bad, isFolder: false), isFolder: false) == nil, "\(bad)")
    }
    for text in ["", "=", "p0e52nreeaj0a5ea7s64m4j72s=", "p0e52nreeaj0a5ea7s64m4j72", "zzzzzzzz", "p0e52nre", String(repeating: "0", count: 4_000)] {
      #expect(cipher.decryptedName(text, isFolder: false) == nil, "\(text)")
    }
    let obfuscated = Self.zeroKeys(.obfuscate)
    for text in ["1234.abc", "-1.abc", "+5.abc", "256.abc", "x.abc", "5.abc!"] { #expect(obfuscated.decryptedName(text, isFolder: false) == nil, "\(text)") }
    #expect(NameEncoding.fromBase32("p0e52nreeaj0a5ea7s64m4j72s") == Self.bytes("c81c515f6e72a60515ca3f0c4b126717"))
    #expect(NameEncoding.fromBase64("yBxRX25ypgUVyj8MSxJnFw") == Self.bytes("c81c515f6e72a60515ca3f0c4b126717"))
    #expect(NameEncoding.fromBase64("yBxRX25ypgUVyj8MSxJnF") == nil)
  }

  @Test func versionSuffixesNeedARealDate() {
    #expect(CryptCipher.splitVersion("a-v2001-02-03-040506-123.txt")?.name == "a.txt")
    #expect(CryptCipher.splitVersion("a-v2024-02-29-235959-999")?.version == "-v2024-02-29-235959-999")
    #expect(CryptCipher.splitVersion("a-v2023-02-29-120000-000") == nil)
    #expect(CryptCipher.splitVersion("a-v2001-13-03-040506-123") == nil)
    #expect(CryptCipher.splitVersion("a-v2001-02-03-240506-123") == nil)
    #expect(CryptCipher.splitVersion("a-v2001-02-03-040506.123") == nil)
    #expect(CryptCipher.splitExtension(".hidden").base == ".hidden")
    #expect(CryptCipher.splitExtension(".hidden").ext.isEmpty)
    #expect(CryptCipher.splitExtension("a.tar.gz").base == "a.tar")
    #expect(CryptCipher.splitExtension("a.tar.gz").ext == ".gz")
  }

  // MARK: Contents

  /// rclone's documentation shows files of 7, 6 and 8 bytes as 55, 54 and 56 at the service.
  @Test(arguments: rcloneSizes)
  func sizesMatchRclone(_ plain: Int64, _ encrypted: Int64) {
    #expect(CryptCipher.encryptedSize(plain) == encrypted)
    #expect(CryptCipher.decryptedSize(encrypted) == plain)
  }

  /// Sizes of a file before and after. Their type is stated, because the compiler can't work it out in time from the numbers.
  static let rcloneSizes: [(Int64, Int64)] = [
    (0, 32), (1, 49), (6, 54), (7, 55), (8, 56), (65_535, 65_583), (65_536, 65_584), (65_537, 65_601),
    (3 * 65_536, 32 + 3 * 65_552), (3 * 65_536 + 100, 32 + 3 * 65_552 + 116), (3_000_000_000, 3_000_732_464),
  ]

  @Test func sizesThatNoFileHasAreRefused() {
    for size: Int64 in [-1, 0, 31, 33, 48, 32 + 65_552 + 16, 32 + 65_552 + 1] { #expect(CryptCipher.decryptedSize(size) == nil, "\(size)") }
  }

  @Test func noncesCountUpWithCarries() {
    let zeros = [UInt8](repeating: 0, count: 24)
    #expect(CryptCipher.nonce(zeros, plus: 0x0102) == [0x02, 0x01] + [UInt8](repeating: 0, count: 22))
    #expect(CryptCipher.nonce([0xFF, 0xFF] + [UInt8](repeating: 0, count: 22), plus: 1) == [0, 0, 1] + [UInt8](repeating: 0, count: 21))
    let low = [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 16)
    #expect(CryptCipher.nonce(low, plus: 1) == [UInt8](repeating: 0, count: 8) + [1] + [UInt8](repeating: 0, count: 15))
    #expect(CryptCipher.nonce([UInt8](repeating: 0xFF, count: 24), plus: 1) == zeros)
  }

  /// A header with the magic and the nonce, then chunks of 64 KiB that are each a secretbox under the nonce plus their number.
  @Test(arguments: [0, 1, 65_535, 65_536, 65_537, 2 * 65_536 + 5, 5 * 65_536])
  func filesAreLaidOutAsTheDocumentationSays(_ size: Int) throws {
    let cipher = Self.zeroKeys(.standard), nonce = (0..<24).map { UInt8($0) }
    let plain = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    let file = cipher.encrypt(plain, nonce: nonce)
    #expect(Int64(file.count) == CryptCipher.encryptedSize(Int64(size)))
    #expect(Array(file.prefix(8)) == Array("RCLONE".utf8) + [0, 0])
    #expect(Array(file[8..<32]) == nonce)
    let key = SalsaKey([UInt8](repeating: 0, count: 32))
    var chunk = 0
    while chunk * 65_536 < size {
      let start = 32 + chunk * 65_552, end = min(start + 65_552, file.count)
      let body = plain[chunk * 65_536..<min((chunk + 1) * 65_536, size)]
      #expect(file[start..<end] == SecretBox.seal(Data(body), nonce: CryptCipher.nonce(nonce, plus: UInt64(chunk)), key: key))
      chunk += 1
    }
    #expect(cipher.decrypt(file) == plain)
  }

  /// rclone's own test files (backend/crypt/cipher_test.go): the keys of an empty password, the nonce 1 to 24, and nothing,
  /// one byte or sixteen in them.
  @Test func filesThatRcloneMadeComeBack() {
    let cipher = Self.zeroKeys(.standard), nonce = (1...24).map { UInt8($0) }
    let header = Self.bytes("52434c4f4e450000 0102030405060708090a0b0c0d0e0f101112131415161718")
    let files: [([UInt8], [UInt8])] = [
      ([], header),
      ([1], header + Self.bytes("095b446cd6237bbcb08d09fb524ce565 aa")),
      ((1...16).map { UInt8($0) }, header + Self.bytes("b9c4552a2710062918960a3e608c29b9 aa8a5e1e165b6d075de4e9bb367fd6d4")),
    ]
    for (plain, file) in files {
      #expect(Array(cipher.encrypt(Data(plain), nonce: nonce)) == file)
      #expect(cipher.decrypt(Data(file)) == Data(plain))
    }
  }

  @Test func damagedFilesDontDecrypt() throws {
    let cipher = Self.zeroKeys(.standard), nonce = (0..<24).map { UInt8($0) }
    let plain = Data((0..<(3 * 65_536 + 1_000)).map { UInt8(truncatingIfNeeded: $0) })
    let file = cipher.encrypt(plain, nonce: nonce)
    var flipped = file
    flipped[32 + 65_552 + 500] ^= 0x80
    #expect(cipher.decrypt(flipped) == nil)
    // Chunks in another order.
    var swapped = file
    swapped.replaceSubrange(32..<(32 + 65_552), with: file[(32 + 65_552)..<(32 + 2 * 65_552)])
    swapped.replaceSubrange((32 + 65_552)..<(32 + 2 * 65_552), with: file[32..<(32 + 65_552)])
    #expect(cipher.decrypt(swapped) == nil)
    // Cut in the middle of a chunk, or so that only a tag is left.
    #expect(cipher.decrypt(file.prefix(32 + 65_552 + 100)) == nil)
    #expect(cipher.decrypt(file.prefix(32 + 65_552 + 16)) == nil)
    var magic = file
    magic[0] = 0x51
    #expect(cipher.decrypt(magic) == nil)
    #expect(cipher.decrypt(file.prefix(31)) == nil)
    let other = CryptCipher(keys: [1] + [UInt8](repeating: 0, count: 79), names: .standard, encryptsFolderNames: true, encoding: .base32)
    #expect(other.decrypt(file) == nil)
    #expect(cipher.decrypt(file) == plain)
  }

  @Test func settingsFromBeforeOrFromLaterOpen() throws {
    let saved = Data(#"{"password":"p"}"#.utf8)
    let encryption = try JSONDecoder().decode(CloudEncryption.self, from: saved)
    #expect(encryption == CloudEncryption(password: "p"))
    var account = CloudAccount(provider: .s3, name: "Old")
    let old = try JSONEncoder().encode(account)
    #expect(try JSONDecoder().decode(CloudAccount.self, from: old).encryption == nil)
    account.encryption = CloudEncryption(password: "secret", salt: "pepper", names: .obfuscate, encryptsFolderNames: false, folder: "/Vault/")
    #expect(try JSONDecoder().decode(CloudAccount.self, from: JSONEncoder().encode(account)).encryption == account.encryption)
    #expect(account.encryption?.folderPath == "Vault")
    #expect(CloudEncryption(password: "p", folder: "a/../b").folderPath == nil)
    #expect(account.encryption?.withoutPasswords.password == "")
  }
}
