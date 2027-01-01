import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Unpacking

  /// An archive as a category's "afterwards: unpack" opens it, the first byte says which kind: ZIP, tar, tar.gz, gzip, tar.xz
  /// or xz as a whole file through the unpacker, with small limits; or DEFLATE, xz and tar alone in memory, where the checksums
  /// that would stop a changed byte at the door are made right first, so that what lies behind them is reached too.
  ///
  /// What comes out stays inside its own folder, as plain files and folders that can't be run, within the limits, and only once
  /// all of it was checked: a refused archive leaves nothing. A decoder hands out exactly what it says it made, and a file of a
  /// tar archive gets exactly the bytes its header gives it.
  static func unpack(_ input: Data) throws {
    guard let first = input.first else { return }
    let rest = Data(input.dropFirst())
    switch first % 9 {
    case 0: try unpackFile(rest, as: .zip, name: "Archive.zip")
    case 1: try unpackFile(rest, as: .tar, name: "Archive.tar")
    case 2: try unpackFile(rest, as: .tarGzip, name: "Archive.tar.gz")
    case 3: try unpackFile(rest, as: .gzip, name: "Notes.txt.gz")
    case 4: try unpackFile(rest, as: .tarXZ, name: "Archive.tar.xz")
    case 5: try unpackFile(rest, as: .xz, name: "Notes.txt.xz")
    case 6: try inflateAlone(rest)
    case 7: try xzAlone(rest)
    default: try tarAlone(rest)
    }
  }

  /// Small, so that no input fills the disk or keeps one run busy for long.
  static let unpackLimits: UnpackLimits = {
    var limits = UnpackLimits()
    limits.maximumBytes = 1 << 20
    limits.maximumFiles = 64
    limits.maximumRatio = 20
    limits.allowance = 128 << 10
    limits.timeLimit = .seconds(10)
    limits.reserve = 0
    limits.maximumDepth = 8
    return limits
  }()

  /// What a decoder alone may hand out before it's stopped, as the unpacker's limits would stop it.
  static let decodedLimit = 1 << 20

  /// A whole archive, unpacked from a file into a folder of this process's own.
  private static func unpackFile(_ data: Data, as format: ArchiveFormat, name: String) throws {
    let manager = FileManager.default
    let folder = scratchFile("unpack")
    try? manager.removeItem(at: folder)
    defer { try? manager.removeItem(at: folder) }
    let archive = folder.appending(path: name)
    let parent = folder.appending(path: "out", directoryHint: .isDirectory), work = folder.appending(path: "work", directoryHint: .isDirectory)
    guard (try? manager.createDirectory(at: folder, withIntermediateDirectories: true)) != nil, (try? data.write(to: archive)) != nil else { return }
    let limits = unpackLimits
    let result: UnpackResult
    do {
      result = try Unpacker.unpack(archive, as: format, into: parent, named: TorrentSession.archiveBase(name), work: work, limits: limits)
    } catch is UnpackError {
      // Refused, or the disk said no: nothing of it is left, where it was unpacked first or where it would have gone.
      let left = (try? manager.contentsOfDirectory(atPath: parent.path)) ?? []
      guard !manager.fileExists(atPath: work.path), left.isEmpty else { throw Violation("a refused archive left \(left.count) things behind") }
      return
    } catch {
      throw Violation("unpacking failed with \(error), which has no words for people")
    }
    // The new folder, and nothing else: not beside the archive, and not where it was unpacked first.
    let made = URL(filePath: result.folder, directoryHint: .isDirectory)
    let around = Set((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
    guard around == [name, "out"], !manager.fileExists(atPath: work.path) else { throw Violation("unpacking left \(around.sorted()) beside the archive") }
    guard result.folder.hasPrefix(parent.path + "/"), (try? manager.contentsOfDirectory(atPath: parent.path)) == [made.lastPathComponent] else {
      throw Violation("what was unpacked went to \(result.folder)")
    }
    var files = 0, bytes: Int64 = 0
    try countUnpacked(made, level: 1, limits: limits, files: &files, bytes: &bytes)
    guard files == result.files, bytes == result.bytes else {
      throw Violation("\(result.files) files of \(result.bytes) bytes were said, and \(files) of \(bytes) are there")
    }
    guard files <= limits.maximumFiles, bytes <= limits.maximumBytes else { throw Violation("\(files) files of \(bytes) bytes came out of one archive") }
    // Never more than the rule against archives that are made to fill a disk lets through.
    guard bytes <= max(Int64(data.count) * limits.maximumRatio, limits.allowance) else { throw Violation("\(data.count) bytes unpacked to \(bytes)") }
    guard result.leftOut.keys.allSatisfy({ LeftOut(rawValue: $0) != nil }) else { throw Violation("things were left out for \(result.leftOut.keys.sorted())") }
  }

  /// Counts what's in a folder that was unpacked: only folders and plain files that can't be run, no deeper than allowed.
  private static func countUnpacked(_ folder: URL, level: Int, limits: UnpackLimits, files: inout Int, bytes: inout Int64) throws {
    let manager = FileManager.default
    for name in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] {
      guard level <= limits.maximumDepth else { throw Violation("something was unpacked \(level) folders deep") }
      let item = folder.appending(path: name)
      // The attributes of a link itself, not of what it leads to.
      let attributes = (try? manager.attributesOfItem(atPath: item.path)) ?? [:]
      let type = attributes[.type] as? FileAttributeType
      if type == .typeDirectory {
        try countUnpacked(folder.appending(path: name, directoryHint: .isDirectory), level: level + 1, limits: limits, files: &files, bytes: &bytes)
      } else if type == .typeRegular {
        files += 1
        bytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o7111 == 0 else { throw Violation("\(name) was unpacked so that it can run") }
      } else {
        throw Violation("\(name) was unpacked as \(type.map { $0.rawValue } ?? "something unknown")")
      }
    }
  }

  /// DEFLATE alone, as ZIP and gzip have it. What comes out is what the decoder says it made, and where Apple's own decoder
  /// reads the same stream, both make the same bytes of it.
  private static func inflateAlone(_ data: Data) throws {
    let reader = ByteReader(data: data)
    var out = Data()
    let inflater = Inflater(reader: reader) { part in
      guard out.count + part.count <= decodedLimit else { throw ArchiveProblem.suspicious }
      out.append(contentsOf: part)
    }
    do { try inflater.run() } catch { return }
    guard Int64(out.count) == inflater.produced else { throw Violation("the decoder handed out \(out.count) bytes and says it made \(inflater.produced)") }
    guard reader.consumed >= 0, reader.consumed <= Int64(data.count) else { throw Violation("the decoder took \(reader.consumed) of \(data.count) bytes") }
    #if canImport(Darwin)
    // Apple's is raw DEFLATE (RFC 1951) too. Either may refuse what the other takes, such as bytes after the stream.
    if let theirs = try? (data as NSData).decompressed(using: .zlib) as Data, theirs != out {
      throw Violation("\(out.count) bytes came out where Apple's decoder makes \(theirs.count) of the same stream")
    }
    #endif
  }

  /// xz with LZMA2, whose stream and block headers have checksums that a changed byte would break at once. The input's first
  /// byte chooses the kind of check, the second the size of the dictionary, and the rest is the block's data and everything
  /// after it, as an xz file has it.
  private static func xzAlone(_ data: Data) throws {
    var bytes = Bytes(data)
    let check = [UInt8(0), 1, 4, 10][Int(bytes.byte() % 4)]
    // At most 768 KB of dictionary: the unpacker's own target tries the larger ones.
    let dictionary = bytes.byte() % 16
    func le32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    var stream = Data(XZ.magic) + Data([0x00, check])
    stream.append(le32(CRC32.of(Data([0x00, check]))))
    var block = Data([2, 0x00, 0x21, 0x01, dictionary, 0, 0, 0])
    block.append(le32(CRC32.of(block)))
    stream.append(block)
    stream.append(bytes.rest())
    let reader = ByteReader(data: stream)
    var out = 0
    do {
      try XZ.decode(reader) { part in
        out += part.count
        guard out <= decodedLimit else { throw ArchiveProblem.suspicious }
      }
    } catch {
      return
    }
    // A stream that's taken was read to its end, footer and padding included.
    guard reader.isAtEnd, reader.consumed == Int64(stream.count) else { throw Violation("an xz stream was taken after \(reader.consumed) of \(stream.count) bytes") }
  }

  /// tar alone, fed in pieces whose size the first byte says, with every header's checksum made right, so that names, sizes,
  /// pax and GNU records are what's left to damage. Every name the parser hands on is one the writer makes safe or leaves out,
  /// and a file gets exactly the bytes its header gives it, one file at a time.
  private static func tarAlone(_ data: Data) throws {
    guard let first = data.first else { return }
    let step = 1 + Int(first) * 7
    var bytes = [UInt8](data.dropFirst())
    // Blocks of data between the headers get a checksum too, which only changes what's in them.
    for start in stride(from: 0, to: bytes.count - 511, by: 512) where !bytes[start..<start + 512].allSatisfy({ $0 == 0 }) {
      setTarChecksum(&bytes, at: start)
    }
    let watcher = TarWatcher()
    let parser = TarParser(sink: watcher)
    do {
      try bytes.withUnsafeBytes { buffer in
        var start = 0
        while start < buffer.count {
          let end = min(start + step, buffer.count)
          try parser.feed(UnsafeRawBufferPointer(rebasing: buffer[start..<end]))
          start = end
        }
      }
      try parser.finish()
    } catch {
      if let problem = watcher.problem { throw Violation(problem) }
      return
    }
    if let problem = watcher.problem { throw Violation(problem) }
    // Whole, every file that began has ended.
    if let open = watcher.open { throw Violation("\(open.path) never ended") }
    guard watcher.files + watcher.folders + watcher.leftOut == parser.entries else {
      throw Violation("\(parser.entries) entries were read, and \(watcher.files + watcher.folders + watcher.leftOut) handed on")
    }
  }

  /// Takes what TarParser hands on, and notes the first thing that breaks how it's meant to come.
  private final class TarWatcher: EntrySink {
    private(set) var open: (path: String, size: Int64?, written: Int64)?
    private(set) var problem: String?
    private(set) var files = 0, folders = 0, leftOut = 0
    private var written: Int64 = 0

    func beginFile(_ path: String, size: Int64?) throws -> Bool {
      if let open { problem = problem ?? "\(path) began before \(open.path) ended" }
      check(path)
      files += 1
      guard files <= 256 else { throw ArchiveProblem.tooManyFiles }
      open = (path, size, 0)
      return true
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
      guard var file = open else {
        problem = problem ?? "\(bytes.count) bytes came outside of a file"
        return
      }
      file.written += Int64(bytes.count)
      if let size = file.size, file.written > size { problem = problem ?? "\(file.path) of \(size) bytes got more" }
      open = file
      written += Int64(bytes.count)
      guard written <= Int64(EngineFuzz.decodedLimit) else { throw ArchiveProblem.suspicious }
    }

    func endFile() throws {
      guard let file = open else {
        problem = problem ?? "a file ended that never began"
        return
      }
      if let size = file.size, file.written != size { problem = problem ?? "\(file.path) of \(size) bytes got \(file.written)" }
      open = nil
    }

    func directory(_ path: String) throws {
      check(path)
      folders += 1
    }

    func leaveOut(_ reason: LeftOut) { leftOut += 1 }

    /// What the writer makes of a name: a path inside the folder, or nothing.
    private func check(_ path: String) {
      guard let parts = UnpackWriter.parts(of: path, maximumDepth: 32) else { return }
      for part in parts where part.isEmpty || part == "." || part == ".." || part.contains("/") || part.contains("\0") {
        problem = problem ?? "\(path) would be unpacked as \(parts)"
      }
    }
  }

  // MARK: Archives for seeds

  static var unpackSeeds: [Data] {
    let text = Data("Swirl unpacks this, and nothing else.\n".utf8)
    let long = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0 * 7 / 3) })
    let deep = "folder/" + String(repeating: "deep/", count: 12) + "name.txt"
    let tar = tarArchive(
      [
        ("album/", "5", Data()), ("album/01.txt", "0", text), ("album/link", "2", Data()), ("../outside.txt", "0", text), ("fifo", "6", Data()),
        ("empty.txt", "0", Data()), ("same.txt", "0", text), ("same.txt", "0", long),
      ], pax: deep)
    let zip = zipSeed([
      ("readme.txt", text, false, 0o100644), ("docs/", Data(), false, 0o040755), ("docs/data.bin", long, true, 0o100644),
      ("link", Data("/etc/passwd".utf8), false, 0o120777), ("../../escaped.txt", text, false, 0o100644), ("C:\\Windows\\win.ini", text, true, 0o100644),
    ])
    let xz = xzStream(text, lzma2: lzma2Stored(text), check: 4, dictionary: 0)
    return [
      Data([0]) + zip, Data([1]) + tar, Data([2]) + gzipStream(tar), Data([3]) + gzipStream(text) + gzipStream(long),
      Data([4]) + xzStream(tar, lzma2: lzma2Stored(tar), check: 4, dictionary: 0), Data([5]) + xzStream(long, lzma2: lzma2Stored(long), check: 1, dictionary: 1),
      Data([5]) + xzStream(text, lzma2: lzma2Stored(text), check: 10, dictionary: 0), Data([5]) + xzStream(text, lzma2: lzma2Stored(text), check: 0, dictionary: 0),
      // zlib's own DEFLATE of "hello", with the fixed codes.
      Data([6]) + storedDeflate(long), Data([6, 0xCB, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]),
      Data([7, 2, 0]) + Data(xz.dropFirst(24)), Data([8, 9]) + tar, Data([8, 0]) + tar.prefix(1_536),
    ]
  }

  /// DEFLATE's stored blocks, which every decoder reads.
  static func storedDeflate(_ data: Data) -> Data {
    var out = Data()
    var rest = data[...]
    repeat {
      let part = rest.prefix(65_535)
      rest = rest.dropFirst(part.count)
      let length = UInt16(part.count)
      out.append(contentsOf: [rest.isEmpty ? 1 : 0, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)])
      out.append(part)
    } while !rest.isEmpty
    return out
  }

  /// A ZIP archive whose files are stored or packed with stored blocks, each with its Unix mode, such as 0o120777 for a link.
  static func zipSeed(_ files: [(name: String, data: Data, packed: Bool, mode: UInt32)]) -> Data {
    func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    var out: [UInt8] = [], directory: [UInt8] = []
    for file in files {
      let name = [UInt8](file.name.utf8), payload = [UInt8](file.packed ? storedDeflate(file.data) : file.data)
      // Lists of stated type: added up in one expression, they're too much for the compiler.
      let method = file.packed ? 8 : 0, crc = Int(CRC32.of(file.data)), mode = Int(file.mode) << 16
      let fields: [UInt8] = [
        le(20, 2), le(0x0800, 2), le(method, 2), le(0, 4), le(crc, 4), le(payload.count, 4), le(file.data.count, 4), le(name.count, 2), le(0, 2),
      ].flatMap { $0 }
      let central: [[UInt8]] = [[0x50, 0x4B, 0x01, 0x02], le(3 << 8 | 20, 2), fields, le(0, 6), le(mode, 4), le(out.count, 4), name]
      directory += central.flatMap { $0 }
      let local: [[UInt8]] = [[0x50, 0x4B, 0x03, 0x04], fields, name, payload]
      out += local.flatMap { $0 }
    }
    let end: [[UInt8]] = [[0x50, 0x4B, 0x05, 0x06], le(0, 4), le(files.count, 2), le(files.count, 2), le(directory.count, 4), le(out.count, 4), le(0, 2)]
    return Data(out + directory + end.flatMap { $0 })
  }

  /// A tar archive of ustar headers, with a pax header first that gives the first entry another name when `pax` is there.
  static func tarArchive(_ entries: [(name: String, type: Character, data: Data)], pax: String? = nil) -> Data {
    var out = Data()
    func add(_ name: String, _ type: Character, _ data: Data) {
      out.append(tarHeader(name, type: type, size: data.count))
      out.append(data)
      out.append(Data(count: (512 - data.count % 512) % 512))
    }
    if let pax {
      // A record's length counts its own digits.
      let body = " path=\(pax)\n"
      var length = body.utf8.count + 1
      while "\(length)\(body)".utf8.count != length { length = "\(length)\(body)".utf8.count }
      add("PaxHeaders/x", "x", Data("\(length)\(body)".utf8))
    }
    for entry in entries { add(entry.name, entry.type, entry.data) }
    out.append(Data(count: 1_024))
    return out
  }

  static func tarHeader(_ name: String, type: Character, size: Int) -> Data {
    var header = [UInt8](repeating: 0, count: 512)
    func put(_ text: String, at offset: Int, length: Int) {
      for (index, byte) in text.utf8.prefix(length).enumerated() { header[offset + index] = byte }
    }
    let digits = String(size, radix: 8)
    put("0000644", at: 100, length: 8)
    put(name, at: 0, length: 100)
    put(String(repeating: "0", count: max(11 - digits.count, 0)) + digits, at: 124, length: 12)
    put("00000000000", at: 136, length: 12)
    header[156] = type.asciiValue ?? 0x30
    put("ustar", at: 257, length: 6)
    put("00", at: 263, length: 2)
    setTarChecksum(&header, at: 0)
    return Data(header)
  }

  /// The checksum of the header that starts at `start`: the sum of its bytes with the checksum's own counted as spaces, in six
  /// octal digits, a zero and a space.
  static func setTarChecksum(_ bytes: inout [UInt8], at start: Int) {
    for index in (start + 148)..<(start + 156) { bytes[index] = 0x20 }
    let sum = bytes[start..<(start + 512)].reduce(0) { $0 + Int($1) }
    let digits = String(sum, radix: 8)
    let text = String(repeating: "0", count: max(6 - digits.count, 0)) + digits
    for (offset, byte) in text.utf8.prefix(6).enumerated() { bytes[start + 148 + offset] = byte }
    bytes[start + 154] = 0
    bytes[start + 155] = 0x20
  }

  /// LZMA2 chunks that are stored as they are, the first of which starts the dictionary.
  static func lzma2Stored(_ data: Data) -> Data {
    var out = Data()
    var rest = data[...]
    var first = true
    while !rest.isEmpty {
      let part = rest.prefix(65_536)
      rest = rest.dropFirst(part.count)
      out.append(first ? 0x01 : 0x02)
      first = false
      out.append(contentsOf: [UInt8((part.count - 1) >> 8), UInt8((part.count - 1) & 0xFF)])
      out.append(part)
    }
    out.append(0x00)
    return out
  }

  /// An xz file of one LZMA2 block, with its check (0 none, 1 CRC-32, 4 CRC-64, 10 SHA-256), index and footer.
  static func xzStream(_ original: Data, lzma2: Data, check: UInt8, dictionary: UInt8) -> Data {
    func le32(_ value: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    func number(_ value: UInt64) -> Data {
      var value = value, out = Data()
      while value >= 0x80 {
        out.append(UInt8(value & 0x7F) | 0x80)
        value >>= 7
      }
      out.append(UInt8(value))
      return out
    }
    var out = Data(XZ.magic) + Data([0x00, check])
    out.append(le32(CRC32.of(Data([0x00, check]))))
    var block = Data([2, 0x00, 0x21, 0x01, dictionary, 0, 0, 0])
    block.append(le32(CRC32.of(block)))
    out.append(block)
    out.append(lzma2)
    let unpadded = block.count + lzma2.count
    out.append(Data(count: (4 - unpadded % 4) % 4))
    let crc64 = CRC64.of(original)
    let stored: Data =
      switch check {
      case 1: le32(CRC32.of(original))
      case 4: le32(UInt32(truncatingIfNeeded: crc64)) + le32(UInt32(truncatingIfNeeded: crc64 >> 32))
      case 10: Hashing.sha256(original)
      default: Data()
      }
    out.append(stored)
    var index = Data([0x00, 0x01]) + number(UInt64(unpadded + stored.count)) + number(UInt64(original.count))
    index.append(Data(count: (4 - index.count % 4) % 4))
    index.append(le32(CRC32.of(index)))
    out.append(index)
    var footer = le32(UInt32(index.count / 4 - 1)) + Data([0x00, check])
    footer = le32(CRC32.of(footer)) + footer + Data([0x59, 0x5A])
    out.append(footer)
    return out
  }
}
