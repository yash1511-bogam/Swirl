import Foundation
@testable import DownloadKit

/// DownloadKit's entrances for the attack tests: Metalink files, the checksums that come with downloads, servers' answers,
/// pages and pasted text, the first bytes of files, and the hosts of links.
/// Packages/TorrentKit/Fuzz links this file, and FuzzRegressionTests replays what once broke one of them, so both run the
/// same code.
enum DownloadFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [
    ("metalink", 1 << 18, { metalinkSeeds }, { try metalink($0) }),
    ("checksums", 1 << 16, { checksumSeeds }, { try checksums($0) }),
    ("http-answer", 1 << 14, { answerSeeds }, { try httpAnswer($0) }),
    ("page-links", 1 << 18, { pageSeeds }, { try pageLinks($0) }),
    ("file-start", 1 << 13, { startSeeds }, { try fileStart($0) }),
    ("link-host", 1 << 9, { hostSeeds }, { try linkHost($0) }),
  ]

  /// Every digest that's taken has its kind's length.
  static func check(_ digests: [DownloadDigest]) throws {
    for digest in digests where digest.value.count != digest.algorithm.byteCount {
      throw Violation("a \(digest.algorithm.rawValue) digest of \(digest.value.count) bytes was taken")
    }
  }

  /// A Metalink file (RFC 5854, and version 3): its files, with sizes that are sizes and digests of the right length.
  static func metalink(_ input: Data) throws {
    guard let metalink = try? Metalink(input, base: URL(string: "https://example.org/files/")) else { return }
    for file in metalink.files {
      guard (file.size ?? 0) >= 0 else { throw Violation("a Metalink file's size of \(file.size ?? 0) was taken") }
      try check(file.digests)
    }
  }

  /// A file of checksums such as SHA256SUMS, with each hint, and one checksum as people paste it.
  static func checksums(_ input: Data) throws {
    let hints: [DownloadDigest.Algorithm?] = [nil] + DownloadDigest.Algorithm.allCases.map { $0 }
    for hint in hints { try check(ChecksumFile.read(input, hint: hint).map(\.digest)) }
    try check([DownloadDigest(text: String(decoding: input.prefix(1_024), as: UTF8.self))].compactMap { $0 })
  }

  private static var metalinkSeeds: [Data] {
    [
      """
      <?xml version="1.0" encoding="UTF-8"?><metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="example.iso"><size>14471447</size>
      <hash type="sha-256">f0ad929cd259957e160ea442eb80986b5f01ff3d7dd73bdd94c3ff9e8b55d6a1</hash><url priority="1">https://mirror.example.org/example.iso</url>
      <url>ftp://ftp.example.org/example.iso</url><metaurl mediatype="torrent">https://example.org/example.iso.torrent</metaurl>
      <pieces length="262144" type="sha-1"><hash>a9993e364706816aba3e25717850c26c9cd0d89d</hash></pieces></file></metalink>
      """,
      """
      <metalink version="3.0" xmlns="http://www.metalinker.org/"><files><file name="../escape.bin"><size>10</size><verification>
      <hash type="md5">d41d8cd98f00b204e9800998ecf8427e</hash></verification><resources><url type="http">http://example.org/a</url></resources></file></files></metalink>
      """,
    ].map { Data($0.utf8) }
  }

  private static var checksumSeeds: [Data] {
    [
      "f0ad929cd259957e160ea442eb80986b5f01ff3d7dd73bdd94c3ff9e8b55d6a1  example.iso\nd41d8cd98f00b204e9800998ecf8427e *empty.txt\n",
      "SHA256 (example.iso) = f0ad929cd259957e160ea442eb80986b5f01ff3d7dd73bdd94c3ff9e8b55d6a1\n", "sha512:" + String(repeating: "ab", count: 64),
    ].map { Data($0.utf8) }
  }
}
