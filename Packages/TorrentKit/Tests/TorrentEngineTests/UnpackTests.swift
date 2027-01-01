import Foundation
import Testing
@testable import TorrentEngine

/// Archives from strangers are unpacked whole or not at all, never outside their folder, never as links, and never larger
/// than the limits allow.
@Suite("Unpacking archives")
struct UnpackTests {
  let root = FileManager.default.temporaryDirectory.appending(path: "SwirlUnpack-\(UUID().uuidString)", directoryHint: .isDirectory)

  func file(_ name: String, _ data: Data) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appending(path: name)
    try data.write(to: url)
    return url
  }

  func unpack(_ name: String, _ data: Data, as format: ArchiveFormat, limits: UnpackLimits = UnpackLimits()) throws -> UnpackResult {
    let archive = try file(name, data)
    return try Unpacker.unpack(
      archive, as: format, into: root.appending(path: "out", directoryHint: .isDirectory), named: Self.base(name),
      work: root.appending(path: ".work-\(UUID().uuidString)", directoryHint: .isDirectory), limits: limits)
  }

  static func base(_ name: String) -> String { TorrentSession.archiveBase(name) }

  func read(_ result: UnpackResult, _ path: String) -> Data? { try? Data(contentsOf: URL(filePath: result.folder).appending(path: path)) }

  func nothingLeft() -> Bool {
    let out = root.appending(path: "out")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
    let work = (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.filter { $0.hasPrefix(".work-") } ?? []
    return names.isEmpty && work.isEmpty
  }

  static let text = Data("Swirl unpacks this, and nothing else.\n".utf8)

  // MARK: Checksums and decoders

  @Test func checksumsHaveTheirKnownValues() {
    #expect(CRC32.of(Data("123456789".utf8)) == 0xCBF4_3926)
    #expect(CRC32.of(Data("hello".utf8)) == 0x3610_A686)
    #expect(CRC64.of(Data("123456789".utf8)) == 0x995D_C9BB_DF19_39FA)
    #expect(CRC32.of(Data()) == 0)
  }

  static func inflate(_ data: Data) throws -> Data {
    var out = Data()
    try Inflater(reader: ByteReader(data: data)) { out.append(contentsOf: $0) }.run()
    return out
  }

  @Test func inflatesWhatZlibMakes() throws {
    // zlib's own deflate of "hello", with fixed codes.
    #expect(try Self.inflate(Data([0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])) == Data("hello".utf8))
    let long = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) })
    #expect(try Self.inflate(ArchiveMaker.stored(long)) == long)
    let symbols: [ArchiveMaker.Symbol] = [.literal(65), .literal(66), .match(length: 10, distance: 2), .literal(67), .match(length: 258, distance: 13)]
    let expected = Data(("AB" + String(repeating: "AB", count: 5) + "C").utf8) + Data((0..<258).map { index in Array("ABABABABABABC".utf8)[index % 13] })
    #expect(try Self.inflate(ArchiveMaker.fixed(symbols)) == expected)
  }

  @Test func damagedStreamsAreRefused() {
    // A match that reaches back before the start.
    #expect(throws: (any Error).self) { try Self.inflate(ArchiveMaker.fixed([.literal(1), .match(length: 3, distance: 5)])) }
    // Stored lengths that don't match their complement, a reserved block type, and a stream cut short.
    #expect(throws: (any Error).self) { try Self.inflate(Data([0x01, 0x05, 0x00, 0x00, 0x00, 1, 2, 3, 4, 5])) }
    #expect(throws: (any Error).self) { try Self.inflate(Data([0x07])) }
    #expect(throws: (any Error).self) { try Self.inflate(Data([0xCB, 0x48, 0xCD])) }
    #expect(throws: (any Error).self) { try Self.inflate(Data()) }
  }

  @Test func xzWithLZMA() throws {
    var generator = SystemRandomNumberGenerator()
    let random = (0..<3_000).map { _ in UInt8.random(in: 0...255, using: &generator) }
    let original = Data(String(repeating: "Swirl, swirl, swirl around! ", count: 300).utf8) + Data(random) + Data(String(repeating: "abc", count: 2_000).utf8)
    for check: UInt8 in [0, 1, 4, 10] {
      let archive = ArchiveMaker.xz(original, lzma2: ArchiveMaker.lzma2(original), check: check)
      var out = Data()
      try XZ.decode(ByteReader(data: archive)) { out.append(contentsOf: $0) }
      #expect(out == original, "Check \(check)")
    }
    // Two streams one after another, with padding between them, are one file.
    let first = ArchiveMaker.xz(Self.text, lzma2: ArchiveMaker.lzma2Stored(Self.text))
    var out = Data()
    try XZ.decode(ByteReader(data: first + Data(count: 4) + first)) { out.append(contentsOf: $0) }
    #expect(out == Self.text + Self.text)
  }

  @Test func damagedXZIsRefused() {
    let good = ArchiveMaker.xz(Self.text, lzma2: ArchiveMaker.lzma2Stored(Self.text))
    func fails(_ data: Data) -> Bool { (try? XZ.decode(ByteReader(data: data)) { _ in }) == nil }
    #expect(!fails(good))
    #expect(fails(ArchiveMaker.xz(Self.text, lzma2: ArchiveMaker.lzma2Stored(Self.text), damagesCheck: true)))
    for index in [7, 13, 20, good.count - 3] {
      var broken = good
      broken[index] ^= 0x40
      #expect(fails(broken), "A changed byte at \(index)")
    }
    #expect(fails(good.prefix(good.count - 5)))
    // A dictionary of 3 GB is memory a stranger asks for.
    #expect(fails(ArchiveMaker.xz(Self.text, lzma2: ArchiveMaker.lzma2Stored(Self.text), dictionary: 39)))
  }

  // MARK: Whole archives

  @Test func zipsComeOutWhole() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let big = Data((0..<100_000).map { UInt8($0 % 251) })
    let archive = ArchiveMaker.zip([
      ArchiveMaker.ZipFile("readme.txt", Self.text), ArchiveMaker.ZipFile("docs/", Data()),
      ArchiveMaker.ZipFile("docs/data.bin", big, deflated: ArchiveMaker.stored(big)),
      ArchiveMaker.ZipFile("docs/hello.txt", Data("hello".utf8), deflated: Data([0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00])),
    ])
    let result = try unpack("Pack.zip", archive, as: .zip)
    #expect(URL(filePath: result.folder).lastPathComponent == "Pack")
    #expect(result.files == 3)
    #expect(read(result, "readme.txt") == Self.text)
    #expect(read(result, "docs/data.bin") == big)
    #expect(read(result, "docs/hello.txt") == Data("hello".utf8))
    // Nothing is made to run.
    let mode = (try FileManager.default.attributesOfItem(atPath: URL(filePath: result.folder).appending(path: "readme.txt").path))[.posixPermissions] as? NSNumber
    #expect((mode?.intValue ?? 0) & 0o111 == 0)
    // Unpacked again, it gets a new folder and replaces nothing.
    let again = try unpack("Pack.zip", archive, as: .zip)
    #expect(URL(filePath: again.folder).lastPathComponent == "Pack 2")
  }

  @Test func pathsThatLeadOutsideAndLinksAreLeftOut() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    var link = ArchiveMaker.ZipFile("innocent", Data("/etc/passwd".utf8))
    link.mode = 0o120777
    let archive = ArchiveMaker.zip([
      ArchiveMaker.ZipFile("../../escaped.txt", Self.text), ArchiveMaker.ZipFile("/absolute.txt", Self.text),
      ArchiveMaker.ZipFile("C:\\Windows\\win.ini", Self.text), ArchiveMaker.ZipFile("ok/..\\..\\sneaky.txt", Self.text), link,
      ArchiveMaker.ZipFile("ok/fine.txt", Self.text), ArchiveMaker.ZipFile("ok/fine.txt", Data("twin".utf8)),
    ])
    let result = try unpack("Tricks.zip", archive, as: .zip)
    #expect(result.leftOut[LeftOut.outside.rawValue] == 4)
    #expect(result.leftOut[LeftOut.link.rawValue] == 1)
    #expect(read(result, "ok/fine.txt") == Self.text)
    // The second file of the same name comes out beside the first.
    #expect(read(result, "ok/fine 2.txt") == Data("twin".utf8))
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "escaped.txt").path))
    #expect(!FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appending(path: "escaped.txt").path))
    #expect(!FileManager.default.fileExists(atPath: URL(filePath: result.folder).appending(path: "innocent").path))
  }

  @Test func zipBombsAreStopped() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    // 2 MB of zeros from a few kilobytes.
    let symbols = [ArchiveMaker.Symbol.literal(0)] + Array(repeating: ArchiveMaker.Symbol.match(length: 258, distance: 1), count: 8_000)
    let zeros = Data(count: 1 + 258 * 8_000)
    let bomb = ArchiveMaker.zip([ArchiveMaker.ZipFile("zeros.bin", zeros, deflated: ArchiveMaker.fixed(symbols))])
    var limits = UnpackLimits()
    limits.maximumRatio = 20
    limits.allowance = 64 * 1024
    #expect(throws: UnpackError.suspicious("Bomb.zip")) { try unpack("Bomb.zip", bomb, as: .zip, limits: limits) }
    #expect(nothingLeft())
    // And with room for less than it holds.
    var small = UnpackLimits()
    small.maximumBytes = 100_000
    #expect(throws: UnpackError.tooLarge("Bomb.zip")) { try unpack("Bomb.zip", bomb, as: .zip, limits: small) }
    #expect(nothingLeft())
  }

  @Test func overlappingEntriesAreRefused() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = ArchiveMaker.zip([ArchiveMaker.ZipFile("one.txt", Self.text)], sharing: 50)
    #expect(throws: UnpackError.suspicious("Overlap.zip")) { try unpack("Overlap.zip", archive, as: .zip) }
    #expect(nothingLeft())
  }

  @Test func entriesThatLieAreDamage() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    var wrongSum = ArchiveMaker.ZipFile("a.txt", Self.text)
    wrongSum.crc = 1234
    #expect(throws: UnpackError.damaged("Sum.zip")) { try unpack("Sum.zip", ArchiveMaker.zip([ArchiveMaker.ZipFile("first.txt", Self.text), wrongSum]), as: .zip) }
    // What came out before the damage was found goes, too.
    #expect(nothingLeft())
    var tooShort = ArchiveMaker.ZipFile("b.bin", Data(count: 10_000), deflated: ArchiveMaker.stored(Data(count: 10_000)))
    tooShort.size = 100
    #expect(throws: UnpackError.damaged("Size.zip")) { try unpack("Size.zip", ArchiveMaker.zip([tooShort]), as: .zip) }
    #expect(throws: UnpackError.damaged("Not.zip")) { try unpack("Not.zip", Data("PK not really".utf8), as: .zip) }
  }

  @Test func passwordsAndTooManyFiles() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    var secret = ArchiveMaker.ZipFile("secret.txt", Self.text)
    secret.flags |= 1
    #expect(throws: UnpackError.unsupported("Secret.zip", kind: UnpackError.password)) { try unpack("Secret.zip", ArchiveMaker.zip([secret]), as: .zip) }
    let many = ArchiveMaker.zip((0..<30).map { ArchiveMaker.ZipFile("file \($0).txt", Self.text) })
    var limits = UnpackLimits()
    limits.maximumFiles = 20
    #expect(throws: UnpackError.tooManyFiles("Many.zip")) { try unpack("Many.zip", many, as: .zip, limits: limits) }
    #expect(nothingLeft())
  }

  @Test func tarsWithEveryKindOfName() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let longName = String(repeating: "folder/", count: 20) + "deep.txt"
    let archive = ArchiveMaker.tar([
      ArchiveMaker.TarEntry(name: "album/", type: "5"), ArchiveMaker.TarEntry(name: "album/01.txt", data: Self.text),
      ArchiveMaker.TarEntry(name: "album/link", type: "2", link: "/etc/passwd"), ArchiveMaker.TarEntry(name: "album/hard", type: "1", link: "album/01.txt"),
      ArchiveMaker.TarEntry(name: "../outside.txt", data: Self.text), ArchiveMaker.TarEntry(name: "fifo", type: "6"),
      ArchiveMaker.paxPath(longName), ArchiveMaker.TarEntry(name: "short", data: Data("deep".utf8)),
      ArchiveMaker.TarEntry(name: "././@LongLink", type: "L", data: Data("gnu/long name.txt\0".utf8)), ArchiveMaker.TarEntry(name: "x", data: Data("gnu".utf8)),
      ArchiveMaker.TarEntry(name: "empty.txt"),
    ])
    let result = try unpack("Album.tar", archive, as: .tar)
    #expect(read(result, "album/01.txt") == Self.text)
    #expect(read(result, longName) == Data("deep".utf8))
    #expect(read(result, "gnu/long name.txt") == Data("gnu".utf8))
    #expect(read(result, "empty.txt") == Data())
    #expect(result.leftOut[LeftOut.link.rawValue] == 2)
    #expect(result.leftOut[LeftOut.outside.rawValue] == 1)
    #expect(result.leftOut[LeftOut.special.rawValue] == 1)
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "outside.txt").path))
  }

  @Test func compressedTars() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let tar = ArchiveMaker.tar([ArchiveMaker.TarEntry(name: "a.txt", data: Self.text), ArchiveMaker.TarEntry(name: "b/c.txt", data: Data("c".utf8))])
    let gzipped = try unpack("Archive.tar.gz", ArchiveMaker.gzip(tar), as: .tarGzip)
    #expect(URL(filePath: gzipped.folder).lastPathComponent == "Archive")
    #expect(read(gzipped, "a.txt") == Self.text)
    #expect(read(gzipped, "b/c.txt") == Data("c".utf8))
    let xz = try unpack("Archive.txz", ArchiveMaker.xz(tar, lzma2: ArchiveMaker.lzma2(tar)), as: .tarXZ)
    #expect(read(xz, "b/c.txt") == Data("c".utf8))
    // One file, named after the archive.
    let single = try unpack("Notes.txt.gz", ArchiveMaker.gzip(Self.text), as: .gzip)
    #expect(read(single, "Notes.txt") == Self.text)
  }

  @Test func damagedCompressedTarsLeaveNothing() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let tar = ArchiveMaker.tar([ArchiveMaker.TarEntry(name: "a.txt", data: Self.text)])
    #expect(throws: UnpackError.damaged("Wrong.tar.gz")) { try unpack("Wrong.tar.gz", ArchiveMaker.gzip(tar, crc: 99), as: .tarGzip) }
    #expect(nothingLeft())
    #expect(throws: UnpackError.damaged("Cut.tar")) { try unpack("Cut.tar", tar.prefix(700), as: .tar) }
    #expect(nothingLeft())
    // A tar that claims more than there's room for is stopped before anything is written.
    let huge = ArchiveMaker.tarHeader(name: "huge", size: 8_589_934_591, type: "0")
    var limits = UnpackLimits()
    limits.maximumBytes = 1_000_000
    #expect(throws: UnpackError.tooLarge("Claims.tar")) { try unpack("Claims.tar", huge + Data(count: 1024), as: .tar, limits: limits) }
    #expect(nothingLeft())
  }

  @Test func kindsByName() {
    #expect(Unpacker.kind(of: "Film.ZIP") == .archive(.zip))
    #expect(Unpacker.kind(of: "a.tar.gz") == .archive(.tarGzip))
    #expect(Unpacker.kind(of: "a.tgz") == .archive(.tarGzip))
    #expect(Unpacker.kind(of: "a.tar.xz") == .archive(.tarXZ))
    #expect(Unpacker.kind(of: "a.xz") == .archive(.xz))
    #expect(Unpacker.kind(of: "Film.part01.rar") == .unsupported(UnpackError.rar))
    #expect(Unpacker.kind(of: "Film.part02.rar") == .notAnArchive)
    #expect(Unpacker.kind(of: "Film.r00") == .notAnArchive)
    #expect(Unpacker.kind(of: "Film.7z") == .unsupported(UnpackError.sevenZip))
    #expect(Unpacker.kind(of: "Film.tar.bz2") == .unsupported(UnpackError.otherKind))
    #expect(Unpacker.kind(of: "Film.mkv") == .notAnArchive)
    #expect(TorrentSession.archiveBase("Film.tar.gz") == "Film")
    #expect(TorrentSession.archiveBase(".zip") == ".zip")
  }
}
