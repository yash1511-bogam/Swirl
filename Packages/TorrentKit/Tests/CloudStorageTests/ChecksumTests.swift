import CryptoKit
import Foundation
import Testing
@testable import CloudStorage

/// The checksums that are worked out while sending, and what servers say about theirs, also when it makes no sense.
@Suite("Checksums")
struct ChecksumTests {
  private static func random(_ count: Int, seed: UInt64) -> Data {
    var state = seed
    return Data((0..<count).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return UInt8(truncatingIfNeeded: state >> 56)
    })
  }

  /// The check values that the definitions of both give.
  @Test func worksOutCRC32() throws {
    var ieee = CRC32(.ieee), castagnoli = CRC32(.castagnoli)
    ieee.update(Data("123456789".utf8))
    castagnoli.update(Data("123456789".utf8))
    #expect(ieee.value == 0xCBF4_3926 && castagnoli.value == 0xE306_9283)
    #expect(castagnoli.bytes == Data([0xE3, 0x06, 0x92, 0x83]))
    #expect(CRC32(.castagnoli).bytes == Data([0, 0, 0, 0]))

    // In pieces, and continued from where a checkpoint left off.
    let data = Self.random(100_003, seed: 1)
    var whole = CRC32(.castagnoli), first = CRC32(.castagnoli)
    whole.update(data)
    first.update(data.prefix(65_537))
    var rest = try #require(CRC32(.castagnoli, state: first.state))
    rest.update(data.dropFirst(65_537))
    #expect(rest == whole)
    for state in ["", "1234567", "123456789", "zzzzzzzz", "-1234567"] { #expect(CRC32(.ieee, state: state) == nil) }
  }

  /// Only those that can go on survive an interruption: the others would be of half a file.
  @Test func continuesWhatCanBeContinued() {
    let data = Self.random(10_000, seed: 3)
    var first = Checksums([.md5, .sha256, .crc32c])
    first.update(data.prefix(4_000))
    var second = Checksums([.md5, .sha256, .crc32c], continuing: first.state, at: 4_000)
    #expect(second.kinds == [.crc32c])
    second.update(data.dropFirst(4_000))
    let continued = second.finalize(), whole = Checksums.of(data, [.md5, .sha256, .crc32c])
    #expect(continued[.crc32c] == whole[.crc32c] && continued[.md5] == nil)
    #expect(whole[.md5] == Data(Insecure.MD5.hash(data: data)) && whole[.sha256] == Data(SHA256.hash(data: data)))
    // A checkpoint of an earlier version, without any.
    #expect(Checksums([.sha256, .crc32c], continuing: nil, at: 4_000).kinds.isEmpty)
    #expect(Checksums([.sha256], continuing: nil, at: 0).kinds == [.sha256])
  }

  @Test func readsHexadecimal() {
    #expect(Data(hexString: "00ff7Fa0") == Data([0, 255, 127, 160]) && Data([0, 255, 127, 160]).hexString == "00ff7fa0")
    for text in ["0", "0g", "-1", " 00", "0x00", "é0"] { #expect(Data(hexString: text) == nil) }
    #expect(Data(hexString: "") == Data())
  }

  /// Amazon's rules for the ETag and the checksum of a file in parts.
  @Test func comparesFilesInParts() {
    let parts = [Data("first".utf8), Data("second".utf8), Data("third".utf8)]
    let records = parts.map {
      PartRecord(tag: "\"\(Data(Insecure.MD5.hash(data: $0)).hexString)\"", md5: Data(Insecure.MD5.hash(data: $0)).hexString, sha256: Data(SHA256.hash(data: $0)).base64EncodedString())
    }
    let joinedMD5 = parts.reduce(into: Data()) { $0 += Data(Insecure.MD5.hash(data: $1)) }
    #expect(S3Drive.partTag(records) == Data(Insecure.MD5.hash(data: joinedMD5)).hexString + "-3")
    let composite = Data(SHA256.hash(data: parts.reduce(into: Data()) { $0 += Data(SHA256.hash(data: $1)) })).base64EncodedString()
    #expect(S3Drive.isSameComposite(composite + "-3", records) && S3Drive.isSameComposite(" \(composite)", records))
    #expect(!S3Drive.isSameComposite(composite + "-2", records) && !S3Drive.isSameComposite("x" + composite, records) && !S3Drive.isSameComposite("", records))
    #expect(S3Drive.isMD5Tag("\"D41D8CD98F00B204E9800998ECF8427E\"") && !S3Drive.isMD5Tag("\"d41d8cd98f00b204e9800998ecf8427e-2\"") && !S3Drive.isMD5Tag("W/\"x\""))
  }

  @Test func readsGooglesChecksums() {
    let hashes = S3Drive.googleHash("crc32c=n03x6A==, md5=XUFAKrxLKna5cZ2REBfFkg==")
    #expect(hashes["crc32c"] == Data(base64Encoded: "n03x6A==") && hashes["md5"]?.count == 16)
    #expect(S3Drive.googleHash("").isEmpty && S3Drive.googleHash("crc32c").isEmpty && S3Drive.googleHash("crc32c=***,=,md5=").isEmpty)
  }

  @Test func readsWhatFTPServersOffer() {
    let answer = "220 Welcome\r\n211-Features:\r\n MDTM\r\n HASH SHA-256*;SHA-1;MD5;CRC32\r\n XCRC\r\n XMD5 \r\n211 End\r\n"
    let features = FTPReplies.features(answer)
    #expect(features.hash == ["SHA-256", "SHA-1", "MD5", "CRC32"] && features.commands == ["XCRC", "XMD5"])
    #expect(features.checksums == [.sha256, .sha1, .md5, .crc32])
    #expect(FTPReplies.features("211-Features:\r\n XSHA1\r\n211 End").checksums == [.sha1])
    // Nonsense, much of it, and lines that only look like features.
    let noise = String(repeating: " HASH \(String(repeating: "A", count: 100));;;\r\n", count: 10_000) + "HASH SHA-256\r\n XSHA256 path\r\n"
    #expect(FTPReplies.features(noise).checksums.isEmpty)
    #expect(FTPReplies.features("").checksums.isEmpty && FTPReplies.features("\r\n\r\n \r\n").checksums.isEmpty)

    let sha = Data(SHA256.hash(data: Data("film".utf8)))
    #expect(FTPReplies.checksum(in: "200 SHA-256\r\n213 SHA-256 0-49 \(sha.hexString) film.mp4\r\n", .sha256) == sha)
    #expect(FTPReplies.checksum(in: "250 \(sha.hexString.uppercased())\r\n", .sha256) == sha)
    #expect(FTPReplies.checksum(in: "250 1a2b3c\r\n", .crc32) == Data([0x00, 0x1A, 0x2B, 0x3C]))
    for nonsense in ["", "213", "213 SHA-256 0-49", "550 \(sha.hexString)", "213-\(sha.hexString)", "213 \(sha.hexString.dropLast())", "21x \(sha.hexString)"] {
      #expect(FTPReplies.checksum(in: nonsense, .sha256) == nil, "\(nonsense)")
    }
    #expect(FTPReplies.checksum(in: "213 SHA-1 0-49 \(sha.hexString) film", .sha1) == nil)
  }

  /// SFTP's "check-file", as servers answer it, and their greetings.
  @Test func readsWhatSFTPServersOffer() {
    func string(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }
    let sha = Data(SHA256.hash(data: Data("film".utf8)))
    #expect(SFTPClient.checkFileReply(string(Data("sha256".utf8)) + sha, .sha256) == sha)
    #expect(SFTPClient.checkFileReply(string(Data("check-file".utf8)) + string(Data("SHA256".utf8)) + sha, .sha256) == sha)
    for nonsense in [
      Data(), Data([0, 0, 0]), string(Data("md5".utf8)) + sha, string(Data("sha256".utf8)) + sha.dropLast(), string(Data("sha256".utf8)) + sha + sha,
      Data([0xFF, 0xFF, 0xFF, 0xFF]) + sha, string(Data("check-file".utf8)),
    ] {
      #expect(SFTPClient.checkFileReply(nonsense, .sha256) == nil)
    }

    let version = withUnsafeBytes(of: UInt32(3).bigEndian) { Data($0) }
    let greeting = version + string(Data("check-file".utf8)) + string(Data("md5,sha256".utf8)) + string(Data("statvfs@openssh.com".utf8)) + string(Data("2".utf8))
    #expect(SFTPClient.extensions(in: greeting) == ["check-file": "md5,sha256", "statvfs@openssh.com": "2"])
    #expect(SFTPClient.extensions(in: version + string(Data("check-file".utf8))) == [:])
    #expect(SFTPClient.extensions(in: version + Data([0x7F, 0xFF, 0xFF, 0xFF]) + Data(count: 100)) == [:])
    #expect(SFTPClient.extensions(in: Data([0, 0])) == [:])
    let many = (0..<1_000).reduce(into: version) { $0 += string(Data("name\($1)".utf8)) + string(Data()) }
    #expect(SFTPClient.extensions(in: many).count == 64)
  }

  /// Files that are still on their way have their own name, and the one they'll have.
  @Test func knowsWhichNamesAreTaken() {
    let items = [
      CloudItem(path: "a/film.mp4.part", isFolder: false), CloudItem(path: "a/notes.txt", isFolder: false), CloudItem(path: "a/old.part", isFolder: true),
    ]
    #expect(CloudPath.taken(items) == ["film.mp4.part", "film.mp4", "notes.txt", "old.part"])
    #expect(CloudPath.available("film.mp4", among: CloudPath.taken(items)) == "film 2.mp4")
  }

  /// What a later version says is read as saying nothing, so the rest of what was saved still opens.
  @Test func readsWhatOthersWrote() throws {
    let receipt = try JSONDecoder().decode(CloudReceipt.self, from: Data(#"{"path": "a.bin", "size": 3, "verification": "signedBySomeoneElse"}"#.utf8))
    #expect(receipt.verification == .notChecked && receipt.sha256 == nil)
    // Checkpoints of earlier versions only had the parts' tags.
    let old = try JSONDecoder().decode(CloudCheckpoint.self, from: Data(#"{"offset": 10485760, "id": "x", "tags": ["a", "b"], "partSize": 5242880}"#.utf8))
    #expect(old.parts == nil && old.sums == nil && old.tags == ["a", "b"])
    // A checksum this version doesn't know, such as OneDrive's, is left out, and those it knows go on.
    let mixed = try JSONDecoder().decode(
      CloudCheckpoint.self, from: Data(#"{"offset": 4096, "id": "x", "tags": ["a"], "partSize": 4096, "sums": {"quickXor": "0.0.0.0", "crc32c": "ffffffff"}}"#.utf8))
    #expect(Checksums([.crc32c, .sha256], continuing: mixed.sums, at: mixed.offset).kinds == [.crc32c])
  }
}
