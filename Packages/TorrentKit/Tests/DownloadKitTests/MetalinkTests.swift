import Foundation
import Testing

@testable import DownloadKit

/// Metalink files (RFC 5854 and 3.0) and checksum files come from strangers too.
@Suite("Metalink and checksum files", .timeLimit(.minutes(2)))
struct MetalinkTests {
  private let sha256 = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
  private let sha1 = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"
  private let sha512 =
    "9b71d224bd62f3785d96d46ad3ea3d73319bfbc2890caadae2dff72519673ca72323c3d99ba5c11d7c7acc6e14b8c5da0c4663475c2e5c3adef46f73bcdec043"

  @Test func version4() throws {
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <metalink xmlns="urn:ietf:params:xml:ns:metalink" xmlns:x="urn:example:extension">
        <published>2009-05-15T12:23:23Z</published>
        <file name="example.ext">
          <size>600000</size>
          <identity>Example</identity>
          <version>1.0</version>
          <description>A description of the example file for download.</description>
          <hash type="sha-256">\(sha256)</hash>
          <hash type="md5">not a hash</hash>
          <pieces length="262144" type="sha-1">
            <hash>\(sha1)</hash>
            <hash>\(sha1)</hash>
            <hash>\(sha1)</hash>
          </pieces>
          <url location="de" priority="2">ftp://ftp.example.com/example.ext</url>
          <url location="fr" priority="1">http://example.com/example.ext</url>
          <url priority="1">https://user:secret@mirror.example.org/example.ext</url>
          <url>javascript:alert(1)</url>
          <x:url>https://extension.example/ignored</x:url>
          <metaurl mediatype="torrent" priority="2">http://example.com/example.ext.torrent</metaurl>
        </file>
      </metalink>
      """
    let metalink = try Metalink(Data(xml.utf8))
    let file = try #require(metalink.files.first)
    #expect(metalink.files.count == 1)
    #expect(file.name == "example.ext")
    #expect(file.size == 600_000)
    #expect(file.identity == "Example")
    #expect(file.mirrors.map(\.url.absoluteString) == ["http://example.com/example.ext", "https://mirror.example.org/example.ext", "ftp://ftp.example.com/example.ext"])
    #expect(file.mirrors.first?.location == "fr")
    #expect(file.torrents.map(\.url.absoluteString) == ["http://example.com/example.ext.torrent"])
    #expect(file.digests.map(\.algorithm) == [.sha256])
    #expect(file.digests.first?.origin == .metalink)
    #expect(file.pieces?.hashes.count == 3)
    #expect(file.pieces?.length == 262_144)
    let request = try #require(file.request(into: .folder(URL(fileURLWithPath: "/tmp"))))
    #expect(request.mirrors.count == 3)
    #expect(!request.allowsLocalAddresses)
    #expect(!request.looksForChecksumFile)
    #expect(request.size == 600_000)
  }

  @Test func version3() throws {
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <metalink version="3.0" xmlns="http://www.metalinker.org/">
        <files>
          <file name="dir/example.ext">
            <size>100</size>
            <verification>
              <hash type="sha1">\(sha1)</hash>
              <hash type="sha512">\(sha512)</hash>
              <pieces length="1024" type="sha1"><hash piece="0">\(sha1)</hash></pieces>
            </verification>
            <resources>
              <url type="http" location="us" preference="90">http://mirror.test/example.ext</url>
              <url type="http" preference="100">https://best.test/example.ext</url>
              <url type="bittorrent" preference="100">http://best.test/example.torrent</url>
            </resources>
          </file>
        </files>
      </metalink>
      """
    let file = try #require(try Metalink(Data(xml.utf8)).files.first)
    #expect(file.name == "dir/example.ext")
    #expect(file.mirrors.map { $0.url.host() } == ["best.test", "mirror.test"])
    #expect(file.mirrors.map(\.priority) == [1, 11])
    #expect(file.torrents.count == 1)
    #expect(Set(file.digests.map(\.algorithm)) == [.sha1, .sha512])
    #expect(file.pieces?.hashes.count == 1)
  }

  @Test func addressesRelativeToWhereItCameFrom() throws {
    let xml = "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"a.iso\"><url>a.iso</url></file></metalink>"
    let file = try #require(try Metalink(Data(xml.utf8), base: URL(string: "https://files.test/dir/a.meta4")).files.first)
    #expect(file.mirrors.first?.url.absoluteString == "https://files.test/dir/a.iso")
  }

  @Test func piecesThatDontFitAreLeftOut() throws {
    let xml = """
      <metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="a.iso"><size>3000000</size>
      <pieces length="262144" type="sha-1"><hash>\(sha1)</hash></pieces>
      <url>https://files.test/a.iso</url></file></metalink>
      """
    let file = try #require(try Metalink(Data(xml.utf8)).files.first)
    #expect(file.pieces == nil)
    #expect(file.size == 3_000_000)
  }

  @Test(arguments: [
    // Entities are how a few bytes become gigabytes, or read other files.
    "<?xml version=\"1.0\"?><!DOCTYPE m [<!ENTITY a \"aaaaaaaaaa\"><!ENTITY b \"&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;\">]><metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"&b;\"><url>https://x.test/a</url></file></metalink>",
    "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><!eNtItY x SYSTEM \"file:///etc/passwd\"><file name=\"a\"><url>https://x.test/a</url></file></metalink>",
    "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"a\"><url>https://x.test/a</url>",
    "<html><body>Not found</body></html>",
    "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"a\"></file></metalink>",
    "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file name=\"../../etc/passwd\"><url>https://x.test/a</url></file></metalink>",
    "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\"><file><url>https://x.test/a</url></file></metalink>",
    "not xml at all",
    "",
  ])
  func damagedOrHostile(_ xml: String) {
    #expect(throws: DownloadError.self) { try Metalink(Data(xml.utf8)) }
  }

  @Test func encodingsThatHideThingsAreRefused() {
    var utf16 = Data([0xFF, 0xFE])
    utf16.append("<metalink/>".data(using: .utf16LittleEndian)!)
    #expect(throws: DownloadError.self) { try Metalink(utf16) }
  }

  @Test func tooLargeOrTooDeep() {
    #expect(throws: DownloadError.self) { try Metalink(Data(count: Metalink.limit + 1)) }
    let deep = "<metalink xmlns=\"urn:ietf:params:xml:ns:metalink\">" + String(repeating: "<a>", count: 40) + String(repeating: "</a>", count: 40) + "</metalink>"
    #expect(throws: DownloadError.self) { try Metalink(Data(deep.utf8)) }
  }

  @Test func numbersFromStrangersAreChecked() throws {
    let xml = """
      <metalink xmlns="urn:ietf:params:xml:ns:metalink">
        <file name="a"><size>-5</size><url priority="0">https://x.test/a</url></file>
        <file name="b"><size>99999999999999999999</size><url priority="9999999">https://x.test/b</url></file>
      </metalink>
      """
    let files = try Metalink(Data(xml.utf8)).files
    #expect(files.map(\.size) == [nil, nil])
    #expect(files.map { $0.mirrors.first?.priority } == [nil, nil])
  }

  // MARK: Checksum files

  @Test func gnuForm() {
    let text = "\(sha256)  empty.txt\n\(sha256) *binary.iso\r\n\\\(sha256)  new\\nline.txt\n# a comment\n"
    let entries = ChecksumFile.read(Data(text.utf8))
    #expect(entries.map(\.name) == ["empty.txt", "binary.iso", "new\nline.txt"])
    #expect(ChecksumFile.digest(for: "binary.iso", in: Data(text.utf8))?.hex == sha256)
    #expect(ChecksumFile.digest(for: "BINARY.ISO", in: Data(text.utf8))?.hex == sha256)
    #expect(ChecksumFile.digest(for: "other.iso", in: Data(text.utf8)) == nil)
  }

  @Test func bsdForm() {
    let text = "SHA256 (file.iso) = \(sha256)\nSHA512(other.iso)= \(sha512)\nMD5 (x) = 123\n"
    let entries = ChecksumFile.read(Data(text.utf8))
    #expect(entries.map(\.name) == ["file.iso", "other.iso"])
    #expect(entries.map(\.digest.algorithm) == [.sha256, .sha512])
    #expect(entries.allSatisfy { $0.digest.origin == .checksumFile })
  }

  @Test func singleChecksum() {
    let data = Data("\(sha256)\n".utf8)
    #expect(ChecksumFile.digest(for: "anything.iso", in: data)?.hex == sha256)
    let named = Data("\(sha256)  ubuntu-24.04.iso\n".utf8)
    #expect(ChecksumFile.digest(for: "ubuntu.iso", in: named, namedAfterFile: true)?.hex == sha256)
    #expect(ChecksumFile.digest(for: "ubuntu.iso", in: named, namedAfterFile: false) == nil)
  }

  @Test func signedWithPGP() {
    let text = """
      -----BEGIN PGP SIGNED MESSAGE-----
      Hash: SHA256

      \(sha256)  a.iso
      - \(sha256)  dash.iso
      -----BEGIN PGP SIGNATURE-----

      iQIzBAEBCAAdFiEEabcdefghijklmnopqrstuvwxyz0123456789ABCD
      =abcd
      -----END PGP SIGNATURE-----
      """
    #expect(ChecksumFile.read(Data(text.utf8)).map(\.name) == ["a.iso", "dash.iso"])
  }

  /// Gentoo's lists name each kind above its lines. A kind that isn't known mustn't be read as one of the same length.
  @Test func sectionsOfOtherKinds() {
    let text = "# BLAKE2B HASH\n\(sha512)  f.iso\n# SHA512 HASH\n\(sha512)  f.iso\n"
    let entries = ChecksumFile.read(Data(text.utf8))
    #expect(entries.count == 1)
    #expect(entries.first?.digest.algorithm == .sha512)
  }

  @Test func theNameOfTheListIsAHint() {
    // A list called SHA512SUMS with SHA-256 hashes in it still has SHA-256 hashes.
    #expect(ChecksumFile.read(Data("\(sha256)  a.iso\n".utf8), hint: .sha512).first?.digest.algorithm == .sha256)
    #expect(ChecksumFile.read(Data("\(sha512)  a.iso\n".utf8), hint: .sha512).first?.digest.algorithm == .sha512)
  }

  @Test func damagedChecksumFiles() {
    #expect(ChecksumFile.read(Data([0, 1, 2, 3, 0xFF])).isEmpty)
    #expect(ChecksumFile.read(Data(count: ChecksumFile.limit + 1)).isEmpty)
    #expect(ChecksumFile.read(Data((String(repeating: "a", count: 10_000) + "  x\n").utf8)).isEmpty)
    #expect(ChecksumFile.read(Data("abc123  short.iso\nzzzz  x\n(  ) = \n".utf8)).isEmpty)
    var generator = SeededGenerator(seed: 11)
    for _ in 0..<200 {
      let bytes = (0..<Int(generator.next() % 600)).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
      _ = ChecksumFile.read(Data(bytes))
      _ = try? Metalink(Data(bytes))
    }
  }

  @Test func whereToLook() {
    let candidates = ChecksumFile.candidates(for: URL(string: "https://h.test/dir/file.iso?token=1#x")!)
    #expect(candidates.first?.url.absoluteString == "https://h.test/dir/file.iso.sha256")
    #expect(candidates.contains { $0.url.absoluteString == "https://h.test/dir/SHA256SUMS" && $0.hint == .sha256 && !$0.namedAfterFile })
    #expect(candidates.allSatisfy { $0.url.query(percentEncoded: true) == nil })
    #expect(ChecksumFile.candidates(for: URL(string: "https://h.test/")!).isEmpty)
  }
}
