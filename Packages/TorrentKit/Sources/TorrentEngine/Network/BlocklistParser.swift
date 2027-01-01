#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// What reading a blocklist found.
struct BlocklistReading: Sendable {
  /// Not merged yet.
  var ranges = AddressRanges()
  /// Lines that named addresses.
  var entries = 0
  /// Lines that were neither entries, comments nor empty.
  var unreadable = 0
  /// Entries that were left out: far too broad to be meant, or allowed by their level in a DAT list.
  var leftOut = 0
}

/// Why a list isn't used, in words people can read. The version that was used before stays.
public enum BlocklistProblem: Error, LocalizedError, Sendable, Hashable {
  case tooLarge
  case tooManyEntries
  /// Nothing in it reads as an address: an error page, or another kind of file.
  case noAddresses
  case mostlyUnreadable
  case unsupportedPacking
  case damagedPacking
  case server(Int)
  /// An imported list whose copy isn't there anymore.
  case missingFile
  case cantSave(String)

  public var errorDescription: String? {
    switch self {
    case .tooLarge: String(localized: "The list is larger than Swirl takes.")
    case .tooManyEntries: String(localized: "The list has more entries than Swirl takes.")
    case .noAddresses: String(localized: "The list has no addresses in a form Swirl reads.")
    case .mostlyUnreadable: String(localized: "Most lines of the list can’t be read, so it isn’t used.")
    case .unsupportedPacking: String(localized: "The list is packed in a way Swirl doesn’t read. Use plain text, gzip, xz or ZIP.")
    case .damagedPacking: String(localized: "The packed list is damaged.")
    case .server(let status): String(localized: "The server answered with HTTP \(status).")
    case .missingFile: String(localized: "The imported file is gone. Import it again.")
    case .cantSave(let why): String(localized: "Couldn’t save the list: \(why)")
    }
  }
}

/// Reads blocklists in the usual forms, line by line, whatever comes in a line:
///
/// - ranges with a name, as PeerGuardian's P2P lists have them: `Some name:1.2.3.0-1.2.3.255`;
/// - eMule's DAT lists: `001.002.003.000 - 001.002.003.255 , 000 , Some name`, where a level above 127 allows the range;
/// - networks in short form, `1.2.3.0/24` or `2001:db8::/32`, ranges without a name, and single addresses;
/// - IPv4 and IPv6 in all of them, and comments after `#`, `;` or `//`.
///
/// Also packed with gzip or xz, or in a ZIP archive with the list in it, with the unpackers that categories use.
///
/// Lists come from strangers, so everything has a limit: the file, what it unpacks to, a line, and the entries. One that's
/// mostly unreadable is damaged, or not a list at all, and isn't used.
enum BlocklistParser {
  /// What's downloaded or imported, packed or not.
  static let largestFile: Int64 = 64 << 20
  /// What a packed list may unpack to.
  static let largestText: Int64 = 512 << 20
  static let largestLine = 1024
  static let largestEntries = 4_000_000
  /// Entries larger than these are left out: they'd cut off a large part of the internet, which no list means to do.
  static let broadestIPv4: UInt32 = 1 << 24
  static let broadestIPv6: UInt128 = 1 << 112

  static func read(fileAt url: URL) throws -> BlocklistReading {
    let fd = url.withUnsafeFileSystemRepresentation { path in path.map { openList($0) } ?? -1 }
    guard fd >= 0 else { throw BlocklistProblem.missingFile }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw BlocklistProblem.missingFile }
    let size = Int64(info.st_size)
    guard size <= largestFile else { throw BlocklistProblem.tooLarge }
    let reader = ListReader()
    do {
      let head = try size >= 2 ? Zip.read(fd, at: 0, count: Int(min(size, 6))) : []
      if head.starts(with: Gzip.magic) {
        try Gzip.decode(ByteReader(fd: fd, offset: 0, length: size)) { try reader.feed($0) }
      } else if head == XZ.magic {
        try XZ.decode(ByteReader(fd: fd, offset: 0, length: size)) { try reader.feed($0) }
      } else if head.starts(with: Zip.magic) || head.starts(with: Zip.emptyMagic) {
        try unzip(fd: fd, size: size, into: reader)
      } else if isOtherPacking(head) {
        throw BlocklistProblem.unsupportedPacking
      } else {
        let text = ByteReader(fd: fd, offset: 0, length: size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: ByteReader.bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
          let count = try text.read(into: buffer)
          if count == 0 { break }
          try reader.feed(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        }
      }
    } catch let problem as BlocklistProblem {
      throw problem
    } catch ArchiveProblem.unsupported {
      throw BlocklistProblem.unsupportedPacking
    } catch {
      throw BlocklistProblem.damagedPacking
    }
    return try reader.finish()
  }

  /// 7z, bzip2, RAR and Zstandard, which Swirl doesn't unpack.
  private static func isOtherPacking(_ head: [UInt8]) -> Bool {
    head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) || head.starts(with: [0x42, 0x5A, 0x68]) || head.starts(with: [0x52, 0x61, 0x72, 0x21])
      || head.starts(with: [0x28, 0xB5, 0x2F, 0xFD])
  }

  /// The list in a ZIP archive: its one file, or the largest one if a few small ones such as a note came with it.
  private static func unzip(fd: Int32, size: Int64, into reader: ListReader) throws {
    let (entries, directory) = try Zip.entries(fd: fd, size: size, maximumEntries: 64)
    let files = entries.filter { !$0.isDirectory && !$0.isLink && !$0.name.hasPrefix("__MACOSX/") && !($0.name.split(separator: "/").last?.hasPrefix(".") ?? true) }
    guard let entry = files.max(by: { $0.size < $1.size }) else { throw BlocklistProblem.noAddresses }
    guard !entry.isEncrypted, entry.method == 0 || entry.method == 8 else { throw BlocklistProblem.unsupportedPacking }
    guard entry.size <= largestText else { throw BlocklistProblem.tooLarge }
    let start = try Zip.dataStart(fd: fd, of: entry)
    guard start + entry.compressedSize <= directory else { throw BlocklistProblem.damagedPacking }
    let input = ByteReader(fd: fd, offset: start, length: entry.compressedSize)
    var crc = CRC32()
    var produced: Int64 = 0
    let take: (UnsafeRawBufferPointer) throws -> Void = { part in
      crc.update(part)
      produced += Int64(part.count)
      // An entry that holds more than it says is lying.
      guard produced <= entry.size else { throw BlocklistProblem.damagedPacking }
      try reader.feed(part)
    }
    if entry.method == 0 {
      let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: ByteReader.bufferSize, alignment: 16)
      defer { buffer.deallocate() }
      while true {
        let count = try input.read(into: buffer)
        if count == 0 { break }
        try take(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
      }
    } else {
      try Inflater(reader: input, output: take).run()
    }
    guard produced == entry.size, crc.value == entry.crc else { throw BlocklistProblem.damagedPacking }
  }
}

/// Cuts what comes in into lines and reads each one. It keeps one line at a time, never more than `largestLine`.
final class ListReader {
  private(set) var reading = BlocklistReading()
  private let line = UnsafeMutableRawBufferPointer.allocate(byteCount: BlocklistParser.largestLine, alignment: 8)
  private var length = 0
  private var isTooLong = false
  private var total: Int64 = 0

  init() {}

  deinit { line.deallocate() }

  func feed(_ bytes: UnsafeRawBufferPointer) throws {
    total += Int64(bytes.count)
    guard total <= BlocklistParser.largestText else { throw BlocklistProblem.tooLarge }
    for byte in bytes {
      if byte == 0x0A || byte == 0x0D {
        try endLine()
      } else if !isTooLong {
        if length == line.count {
          isTooLong = true
        } else {
          line[length] = byte
          length += 1
        }
      }
    }
  }

  /// The last line, and whether what was read is a list.
  func finish() throws -> BlocklistReading {
    try endLine()
    guard reading.entries + reading.leftOut > 0 else { throw BlocklistProblem.noAddresses }
    guard reading.unreadable <= reading.entries + reading.leftOut else { throw BlocklistProblem.mostlyUnreadable }
    return reading
  }

  private func endLine() throws {
    defer {
      length = 0
      isTooLong = false
    }
    if isTooLong {
      reading.unreadable += 1
      return
    }
    guard length > 0 else { return }
    try read(Self.trimmed(UnsafeRawBufferPointer(rebasing: line[0..<length])))
  }

  private func read(_ text: UnsafeRawBufferPointer) throws {
    guard let first = text.first else { return }
    if first == UInt8(ascii: "#") || first == UInt8(ascii: ";") || (first == UInt8(ascii: "/") && text.count > 1 && text[1] == UInt8(ascii: "/")) { return }
    if try entry(text) { return }
    // A comment behind the entry, as some lists of networks have them.
    if let cut = text.firstIndex(where: { $0 == UInt8(ascii: "#") || $0 == UInt8(ascii: ";") }), cut > 0,
      try entry(Self.trimmed(Self.part(text, 0, cut)))
    {
      return
    }
    reading.unreadable += 1
  }

  /// Tries each form, the one with most to recognize first. True if the line was an entry.
  private func entry(_ text: UnsafeRawBufferPointer) throws -> Bool {
    // DAT: the range, its level, a name.
    if let comma = text.firstIndex(of: UInt8(ascii: ",")), let bounds = Self.range(Self.trimmed(Self.part(text, 0, comma))) {
      let rest = Self.part(text, comma + 1, text.count)
      let levelEnd = rest.firstIndex(of: UInt8(ascii: ",")) ?? rest.count
      if let level = Self.number(Self.trimmed(Self.part(rest, 0, levelEnd))), level > 127 {
        reading.leftOut += 1
        return true
      }
      try add(bounds)
      return true
    }
    // A range, a network or one address, alone.
    if let bounds = Self.range(text) {
      try add(bounds)
      return true
    }
    // P2P: a name, a colon and the range. The name can have colons of its own. An IPv4 range has none, so it's what comes
    // after the last one; an IPv6 range comes after the first colon that leaves one.
    if let last = text.lastIndex(of: UInt8(ascii: ":")), let bounds = Self.range(Self.trimmed(Self.part(text, last + 1, text.count))),
      case .v4 = bounds.0
    {
      try add(bounds)
      return true
    }
    var from = 0
    while from < text.count, let colon = Self.part(text, from, text.count).firstIndex(of: UInt8(ascii: ":")) {
      let at = from + colon
      if let bounds = Self.range(Self.trimmed(Self.part(text, at + 1, text.count))) {
        try add(bounds)
        return true
      }
      from = at + 1
    }
    return false
  }

  private func add(_ bounds: (AddressKey, AddressKey)) throws {
    switch bounds {
    case (.v4(let first), .v4(let last)) where first <= last:
      if last - first >= BlocklistParser.broadestIPv4 {
        reading.leftOut += 1
        return
      }
    case (.v6(let first), .v6(let last)) where first <= last:
      if last - first >= BlocklistParser.broadestIPv6 {
        reading.leftOut += 1
        return
      }
    default:
      // Two kinds of address, or the wrong way round.
      reading.unreadable += 1
      return
    }
    guard reading.entries < BlocklistParser.largestEntries else { throw BlocklistProblem.tooManyEntries }
    reading.ranges.add(bounds.0, bounds.1)
    reading.entries += 1
  }

  // MARK: Pieces of a line

  /// `start-end`, `address/prefix` or one address.
  static func range(_ text: UnsafeRawBufferPointer) -> (AddressKey, AddressKey)? {
    guard !text.isEmpty else { return nil }
    if let dash = text.firstIndex(of: UInt8(ascii: "-")) {
      guard let start = AddressKey.parse(trimmed(part(text, 0, dash))), let end = AddressKey.parse(trimmed(part(text, dash + 1, text.count))) else {
        return nil
      }
      return (start, end)
    }
    if let slash = text.firstIndex(of: UInt8(ascii: "/")) {
      let written = trimmed(part(text, 0, slash))
      guard let address = AddressKey.parse(written), var prefix = number(trimmed(part(text, slash + 1, text.count))) else { return nil }
      switch address {
      case .v4(let value):
        // An IPv4 network written as IPv6 (::ffff:10.0.0.0/104) counts the IPv6 bits.
        if written.contains(UInt8(ascii: ":")) {
          guard prefix >= 96 else { return nil }
          prefix -= 96
        }
        guard prefix <= 32 else { return nil }
        let mask = UInt32.max << (32 - prefix)
        return (.v4(value & mask), .v4(value | ~mask))
      case .v6(let value):
        guard prefix <= 128 else { return nil }
        let mask = UInt128.max << (128 - prefix)
        return (.v6(value & mask), .v6(value | ~mask))
      }
    }
    guard let address = AddressKey.parse(text) else { return nil }
    return (address, address)
  }

  /// A small number in digits, such as a prefix or a level.
  static func number(_ text: UnsafeRawBufferPointer) -> Int? {
    guard !text.isEmpty, text.count <= 4 else { return nil }
    var value = 0
    for byte in text {
      guard byte >= 0x30, byte <= 0x39 else { return nil }
      value = value * 10 + Int(byte - 0x30)
    }
    return value
  }

  /// Without spaces, tabs and the byte order mark that some editors put at the start of a file.
  static func trimmed(_ text: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer {
    var start = 0
    var end = text.count
    if end >= 3, text[0] == 0xEF, text[1] == 0xBB, text[2] == 0xBF { start = 3 }
    while start < end, text[start] == 0x20 || text[start] == 0x09 { start += 1 }
    while end > start, text[end - 1] == 0x20 || text[end - 1] == 0x09 { end -= 1 }
    return part(text, start, end)
  }

  @inline(__always)
  static func part(_ text: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> UnsafeRawBufferPointer {
    UnsafeRawBufferPointer(rebasing: text[start..<end])
  }
}

/// The system's `open`, for reading.
private func openList(_ path: UnsafePointer<CChar>) -> Int32 { open(path, O_RDONLY | O_CLOEXEC) }
