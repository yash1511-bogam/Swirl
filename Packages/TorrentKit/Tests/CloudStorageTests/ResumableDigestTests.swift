import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

/// Swirl's own MD5, SHA-1 and SHA-256, whose state a checkpoint keeps, so that a file's checksums go on after a relaunch.
@Suite("Resumable checksums")
struct ResumableDigestTests {
  private static func hex(_ kind: ResumableDigest.Kind, _ data: Data) -> String {
    var digest = ResumableDigest(kind)
    digest.update(data)
    return digest.finalize().hexString
  }

  private static func random(_ count: Int, seed: UInt64) -> Data {
    var state = seed
    return Data((0..<count).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return UInt8(truncatingIfNeeded: state >> 56)
    })
  }

  /// The examples in RFC 1321, appendix A.5.
  @Test func worksOutMD5() {
    let examples = [
      ("", "d41d8cd98f00b204e9800998ecf8427e"),
      ("a", "0cc175b9c0f1b6a831c399e269772661"),
      ("abc", "900150983cd24fb0d6963f7d28e17f72"),
      ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
      ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
      ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
      ("12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57edf4a22be3c955ac49da2e2107b67a"),
    ]
    for (text, expected) in examples { #expect(Self.hex(.md5, Data(text.utf8)) == expected) }
    #expect(Self.hex(.md5, Data(repeating: 0x61, count: 1_000_000)) == "7707d6ae4e027c70eea2a935c2296f21")
  }

  /// The examples that NIST gives for FIPS 180-4.
  @Test func worksOutSHA1AndSHA256() {
    let two = Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8), million = Data(repeating: 0x61, count: 1_000_000)
    #expect(Self.hex(.sha1, Data()) == "da39a3ee5e6b4b0d3255bfef95601890afd80709")
    #expect(Self.hex(.sha1, Data("abc".utf8)) == "a9993e364706816aba3e25717850c26c9cd0d89d")
    #expect(Self.hex(.sha1, two) == "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
    #expect(Self.hex(.sha1, million) == "34aa973cd4c4daa4f61eeb2bdbad27316534016f")
    #expect(Self.hex(.sha256, Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(Self.hex(.sha256, Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(Self.hex(.sha256, two) == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    #expect(Self.hex(.sha256, million) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    #expect(ResumableDigest.isSound)
  }

  /// Hashing in two halves, with the state saved and taken up again in between, gives what hashing at once gives, and what
  /// the system's own give. So does hashing byte by byte.
  @Test(arguments: [ResumableDigest.Kind.md5, .sha1, .sha256]) func goesOnFromItsState(_ kind: ResumableDigest.Kind) throws {
    let data = Self.random(100_003, seed: 11)
    let whole = Self.hex(kind, data)
    let system =
      switch kind {
      case .md5: Data(Insecure.MD5.hash(data: data)).hexString
      case .sha1: Data(Insecure.SHA1.hash(data: data)).hexString
      case .sha256: Data(SHA256.hash(data: data)).hexString
      }
    #expect(whole == system)
    for half in [0, 64, 4_096, 50_048, 99_968] {
      var first = ResumableDigest(kind)
      first.update(data.prefix(half))
      let state = try #require(first.state)
      var second = try #require(ResumableDigest(kind, state: state, length: Int64(half)))
      #expect(second == first)
      second.update(data.dropFirst(half))
      #expect(second.finalize().hexString == whole)
    }
    var bytes = ResumableDigest(kind)
    for byte in data.prefix(1_000) { bytes.update(Data([byte])) }
    #expect(bytes.finalize().hexString == Self.hex(kind, data.prefix(1_000)))
  }

  /// A checkpoint is a file on the device and can be damaged. A state that doesn't fit is refused, rather than giving a
  /// checksum that would make a good upload look damaged.
  @Test func refusesStatesThatDoNotFit() throws {
    var digest = ResumableDigest(.sha256)
    digest.update(Data(repeating: 7, count: 100))
    // In the middle of a block, it would have to keep some of the file.
    #expect(digest.state == nil)
    digest.update(Data(repeating: 7, count: 28))
    let state = try #require(digest.state)
    #expect(ResumableDigest(.sha256, state: state, length: 128) == digest)
    #expect(ResumableDigest(.sha256, state: state, length: 192) == nil)
    #expect(ResumableDigest(.md5, state: state, length: 128) == nil)
    let words = String(state.prefix(64))
    let damaged: [String] = [
      "", ".", words, words + ".", words + ".128.0", "zz" + String(words.dropFirst(2)) + ".128", String(words.dropFirst(8)) + ".128", words + ".-128",
      words + ".1e2",
    ]
    for text in damaged { #expect(ResumableDigest(.sha256, state: text, length: 128) == nil) }
    #expect(ResumableDigest(.sha256, state: words + ".100", length: 100) == nil)
  }

  /// The checksums of a whole file go on from a checkpoint, MD5, SHA-1 and SHA-256 too, where a part ended with a block.
  @Test func checksumsOfAWholeFileGoOn() {
    let kinds: Set<Checksum> = [.md5, .sha1, .sha256, .crc32c]
    let data = Self.random(10_000, seed: 5)
    var first = Checksums(kinds, continuing: nil, at: 0)
    first.update(data.prefix(4_096))
    var second = Checksums(kinds, continuing: first.state, at: 4_096)
    #expect(second.kinds == kinds)
    second.update(data.dropFirst(4_096))
    #expect(second.finalize() == Checksums.of(data, kinds))
    // In the middle of a block, only those that keep nothing of the file go on.
    var third = Checksums(kinds, continuing: nil, at: 0)
    third.update(data.prefix(4_000))
    #expect(Checksums(kinds, continuing: third.state, at: 4_000).kinds == [.crc32c])
    // A state of another place in the file is left out.
    #expect(Checksums(kinds, continuing: first.state, at: 4_160).kinds.isDisjoint(with: [.md5, .sha1, .sha256]))
    // Checkpoints of earlier versions have none of them.
    #expect(Checksums(kinds, continuing: ["crc32c": "ffffffff"], at: 4_096).kinds == [.crc32c])
    #expect([Checksum.md5, .sha1, .sha256, .crc32, .crc32c].allSatisfy { $0.canContinue })
  }
}
