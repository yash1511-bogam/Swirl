import Foundation
import Testing
@testable import TorrentEngine

/// Archives made to break the unpacker's readers rather than to fill a disk: headers whose numbers lie, names and records without
/// an end, checks that don't match, streams that start in the middle and lists that claim what isn't there. Each is refused as
/// damaged or as what Swirl doesn't read, and nothing of it is left behind.
@Suite("Damaged archives", .timeLimit(.minutes(1)))
struct HostileArchiveTests {
  let root = FileManager.default.temporaryDirectory.appending(path: "SwirlHostileArchives-\(UUID().uuidString)", directoryHint: .isDirectory)
  static let text = Data("Swirl unpacks this, and nothing else.\n".utf8)

  func unpack(_ name: String, _ data: Data, as format: ArchiveFormat, limits: UnpackLimits = UnpackLimits()) throws -> UnpackResult {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let archive = root.appending(path: name)
    try data.write(to: archive)
    return try Unpacker.unpack(
      archive, as: format, into: root.appending(path: "out", directoryHint: .isDirectory), named: TorrentSession.archiveBase(name),
      work: root.appending(path: "work-\(UUID().uuidString)", directoryHint: .isDirectory), limits: limits)
  }

  /// Whether nothing came out, and nothing was left where it was unpacked first.
  func nothingLeft() -> Bool {
    let out = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "out").path)) ?? []
    let work = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.hasPrefix("work-") }
    return out.isEmpty && work.isEmpty
  }

  static func gunzip(_ data: Data) throws -> Data {
    var out = Data()
    try Gzip.decode(ByteReader(data: data)) { out.append(contentsOf: $0) }
    return out
  }

  static func unxz(_ data: Data) throws -> Data {
    var out = Data()
    try XZ.decode(ByteReader(data: data)) { out.append(contentsOf: $0) }
    return out
  }

  /// The names of the files that a tar archive hands on, read whole.
  static func untar(_ data: Data) throws -> [String] {
    let names = Names()
    let parser = TarParser(sink: names)
    try data.withUnsafeBytes { try parser.feed($0) }
    try parser.finish()
    return names.files
  }

  final class Names: EntrySink {
    var files: [String] = []
    func beginFile(_ path: String, size: Int64?) throws -> Bool {
      files.append(path)
      return true
    }
    func write(_ bytes: UnsafeRawBufferPointer) throws {}
    func endFile() throws {}
    func directory(_ path: String) throws {}
    func leaveOut(_ reason: LeftOut) {}
  }

  /// A tar header whose size field is the given bytes, with a checksum that's right.
  static func header(_ name: String, size field: [UInt8], type: Character = "0") -> Data {
    var header = [UInt8](ArchiveMaker.tarHeader(name: name, size: 0, type: type))
    header.replaceSubrange(124..<136, with: (field + [UInt8](repeating: 0, count: 12)).prefix(12))
    EngineFuzz.setTarChecksum(&header, at: 0)
    return Data(header)
  }

  @Test func gzipHeadersThatLie() throws {
    let good = ArchiveMaker.gzip(Self.text)
    #expect(try Self.gunzip(good) == Self.text)
    #expect(try Self.gunzip(good + Data(count: 7)) == Self.text, "zeros at the end, as some tools leave them")
    let fixed: [UInt8] = [0x1F, 0x8B, 0x08]
    // Extra fields beyond the end, a name that never ends, flags nobody defined, and another way of packing.
    let lies: [Data] = [
      Data(fixed + [0x04, 0, 0, 0, 0, 0, 3, 0xFF, 0xFF, 1, 2, 3]), Data(fixed + [0x08, 0, 0, 0, 0, 0, 3] + [UInt8](repeating: 0x41, count: 70_000)),
      Data(fixed + [0x20, 0, 0, 0, 0, 0, 3]) + good.dropFirst(10), Data([0x1F, 0x8B, 0x09, 0, 0, 0, 0, 0, 0, 3]) + good.dropFirst(10),
      // A size that isn't the one that came out, and a second member that isn't one.
      good.prefix(good.count - 4) + Data([0xFF, 0, 0, 0]), good + Data([0x1F, 0x8C]),
    ]
    for data in lies {
      #expect(throws: (any Error).self) { try Self.gunzip(data) }
    }
  }

  @Test func xzThatAsksTooMuchOrStartsInTheMiddle() throws {
    let stored = ArchiveMaker.lzma2Stored(Self.text)
    #expect(try Self.unxz(ArchiveMaker.xz(Self.text, lzma2: stored)) == Self.text)
    let lies: [Data] = [
      // 4 GB of dictionary, and damaged checks of each kind.
      ArchiveMaker.xz(Self.text, lzma2: stored, dictionary: 40), ArchiveMaker.xz(Self.text, lzma2: stored, check: 1, damagesCheck: true),
      ArchiveMaker.xz(Self.text, lzma2: stored, check: 10, damagesCheck: true),
      // Chunks that come before the dictionary was started, of LZMA without its properties, and controls that mean nothing.
      ArchiveMaker.xz(Self.text, lzma2: Data([0x02, 0x00, 0x04, 1, 2, 3, 4, 5, 0x00])),
      ArchiveMaker.xz(Self.text, lzma2: Data([0x80, 0x00, 0x00, 0x00, 0x04, 0, 0, 0, 0, 0, 0x00])),
      ArchiveMaker.xz(Self.text, lzma2: Data([0x03, 0x00, 0x00])),
      // Cut before its index, and with something after its footer that isn't another stream.
      ArchiveMaker.xz(Self.text, lzma2: stored).prefix(40), ArchiveMaker.xz(Self.text, lzma2: stored) + Data([0, 0, 0, 0, 0xFD]),
    ]
    for data in lies {
      #expect(throws: (any Error).self) { try Self.unxz(data) }
    }
  }

  @Test func tarHeadersThatLie() throws {
    #expect(try Self.untar(ArchiveMaker.tar([ArchiveMaker.TarEntry(name: "a.txt", data: Self.text)])) == ["a.txt"])
    func pax(_ records: String) -> ArchiveMaker.TarEntry { ArchiveMaker.TarEntry(name: "PaxHeaders/x", type: "x", data: Data(records.utf8)) }
    var sum = [UInt8](ArchiveMaker.tarHeader(name: "sum", size: 0, type: "0"))
    sum[0] ^= 0x01
    let lies: [Data] = [
      // A pax size that's negative or no number, and a GNU name longer than any.
      ArchiveMaker.tar([pax("14 size=-5000\n"), ArchiveMaker.TarEntry(name: "a.txt", data: Self.text)]),
      ArchiveMaker.tar([pax("13 size=1e10\n"), ArchiveMaker.TarEntry(name: "a.txt", data: Self.text)]),
      ArchiveMaker.tar([ArchiveMaker.TarEntry(name: "././@LongLink", type: "L", data: Data(repeating: 0x61, count: 70_000))]),
      // Sizes in base 256 beyond what a file can be, or below zero, and a checksum that isn't the header's.
      Self.header("big", size: [0x80] + [UInt8](repeating: 0xFF, count: 11)) + Data(count: 1_024),
      Self.header("negative", size: [UInt8](repeating: 0xFF, count: 12)) + Data(count: 1_024), Data(sum) + Data(count: 1_024),
      // A file that claims more than the archive holds.
      ArchiveMaker.tarHeader(name: "cut", size: 4_096, type: "0") + Self.text,
    ]
    for data in lies {
      #expect(throws: (any Error).self) { _ = try Self.untar(data) }
    }
    // A pax record whose length runs past its data is no record: the entry keeps the name of its own header.
    let runaway = ArchiveMaker.tar([pax("99 path=elsewhere\n"), ArchiveMaker.TarEntry(name: "own.txt", data: Self.text)])
    #expect(try Self.untar(runaway) == ["own.txt"])
  }

  @Test func zipListsThatLie() throws {
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = ArchiveMaker.zip([ArchiveMaker.ZipFile("one.txt", Self.text), ArchiveMaker.ZipFile("two.txt", Self.text)])
    let end = archive.count - 22
    func changed(_ offset: Int, _ bytes: [UInt8]) -> Data {
      var copy = archive
      copy.replaceSubrange((end + offset)..<(end + offset + bytes.count), with: bytes)
      return copy
    }
    var few = UnpackLimits()
    few.maximumFiles = 20
    // More entries than the limit, as a count of the list, before any of them is read.
    #expect(throws: UnpackError.tooManyFiles("Many.zip")) { try unpack("Many.zip", changed(8, [30, 0, 30, 0]), as: .zip, limits: few) }
    // A list that starts beyond the file, ZIP64's numbers without their locator, and parts of a split archive.
    #expect(throws: UnpackError.damaged("Far.zip")) { try unpack("Far.zip", changed(16, [0xFF, 0xFF, 0xFF, 0x7F]), as: .zip) }
    #expect(throws: UnpackError.damaged("Large.zip")) { try unpack("Large.zip", changed(12, [0xFF, 0xFF, 0xFF, 0xFF]), as: .zip) }
    #expect(throws: UnpackError.unsupported("Split.zip", kind: UnpackError.split)) { try unpack("Split.zip", changed(4, [1, 0]), as: .zip) }
    // An entry's data that runs into the list.
    var lying = [UInt8](ArchiveMaker.zip([ArchiveMaker.ZipFile("long.txt", Self.text)]))
    let central = lying.count - 22 - (46 + 8)
    lying.replaceSubrange((central + 20)..<(central + 24), with: [0xFF, 0x0F, 0, 0])
    #expect(throws: UnpackError.suspicious("Into.zip")) { try unpack("Into.zip", Data(lying), as: .zip) }
    #expect(nothingLeft())
  }
}
