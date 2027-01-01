import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Blocklists

  /// A blocklist as it's downloaded or imported: PeerGuardian's P2P lines, eMule's DAT lines, networks, ranges and single
  /// addresses, IPv4 and IPv6, in pieces whose size the first byte says, or as a file that may be packed with gzip, xz or
  /// ZIP when its top bit is set. Then the table that lookups use is made of it and opened again, as it was or damaged as
  /// the last bytes say.
  ///
  /// Every entry is a range the right way round and no broader than is kept; merging keeps exactly the addresses that were
  /// named; and the table holds what was merged, finds what a plain search finds in at most as many probes as its count has
  /// bits, plus one, and is never opened when it's damaged in a part its checksum covers.
  static func blocklist(_ input: Data) throws {
    guard let first = input.first else { return }
    let list = Data(input.dropFirst())
    let reading: BlocklistReading
    if first & 0x80 != 0 {
      let url = scratchFile("list")
      defer { try? FileManager.default.removeItem(at: url) }
      guard (try? list.write(to: url)) != nil, let read = try? BlocklistParser.read(fileAt: url) else { return }
      reading = read
    } else {
      let reader = ListReader(), step = 1 + Int(first % 64)
      var start = 0
      do {
        while start < list.count {
          let end = min(start + step, list.count)
          try list[start..<end].withUnsafeBytes { try reader.feed($0) }
          start = end
        }
        reading = try reader.finish()
      } catch {
        return
      }
    }
    guard reading.entries == reading.ranges.count, reading.entries + reading.leftOut > 0, reading.unreadable <= reading.entries + reading.leftOut else {
      throw Violation("a list was taken with \(reading.entries) entries, \(reading.ranges.count) ranges and \(reading.unreadable) unreadable lines")
    }
    for range in reading.ranges.ipv4 where range.start > range.end || range.end - range.start >= BlocklistParser.broadestIPv4 {
      throw Violation("the range \(range.start)–\(range.end) was taken")
    }
    for range in reading.ranges.ipv6 where range.start > range.end || range.end - range.start >= BlocklistParser.broadestIPv6 {
      throw Violation("the range \(range.start)–\(range.end) was taken")
    }
    var merged = reading.ranges
    merged.merge()
    for (one, next) in zip(merged.ipv4, merged.ipv4.dropFirst()) where !(one.start <= one.end && one.end < next.start && next.start - one.end > 1) {
      throw Violation("merged ranges \(one) and \(next) touch")
    }
    for (one, next) in zip(merged.ipv6, merged.ipv6.dropFirst()) where !(one.start <= one.end && one.end < next.start && next.start - one.end > 1) {
      throw Violation("merged ranges \(one) and \(next) touch")
    }
    // Where ranges begin and end, and just outside.
    var probes: [AddressKey] = [.v4(0), .v4(.max), .v6(0), .v6(.max)]
    for range in reading.ranges.ipv4.prefix(16) { probes += [range.start, range.end, range.start &- 1, range.end &+ 1].map(AddressKey.v4) }
    for range in reading.ranges.ipv6.prefix(16) { probes += [range.start, range.end, range.start &- 1, range.end &+ 1].map(AddressKey.v6) }
    for probe in probes where isNamed(probe, in: reading.ranges) != isNamed(probe, in: merged) {
      throw Violation("merging changed whether \(probe) is on the list")
    }
    try checkTable(merged, entries: reading.entries, probes: probes, damage: Bytes(Data(list.suffix(8))))
  }

  /// Whether a plain search of the ranges finds the address.
  private static func isNamed(_ key: AddressKey, in ranges: AddressRanges) -> Bool {
    switch key {
    case .v4(let value): ranges.ipv4.contains { $0.start <= value && value <= $0.end }
    case .v6(let value): ranges.ipv6.contains { $0.start <= value && value <= $0.end }
    }
  }

  /// Writes the table, opens it, then opens it once more with one byte changed, or with ranges of the input's under a right
  /// checksum.
  private static func checkTable(_ merged: AddressRanges, entries: Int, probes: [AddressKey], damage: Bytes) throws {
    var damage = damage
    let url = scratchFile("table")
    defer { try? FileManager.default.removeItem(at: url) }
    guard let checksum = try? AddressTable.write(merged, entries: entries, fingerprint: 7, to: url) else { return }
    guard let table = try? AddressTable.open(url) else { throw Violation("a table that was just written can't be opened") }
    guard table.checksum == checksum, table.ranges() == merged, table.entries == entries, table.fingerprint == 7 else {
      throw Violation("a table doesn't hold what was written into it")
    }
    for probe in probes {
      var count = 0
      let found = table.contains(probe, probes: &count)
      let size = probe.family == .ipv4 ? table.ipv4Count : table.ipv6Count
      guard found == isNamed(probe, in: merged), count <= Int.bitWidth - size.leadingZeroBitCount + 1 else {
        throw Violation("the table says \(found) for \(probe) after \(count) probes of \(size) ranges")
      }
    }
    guard var bytes = try? [UInt8](Data(contentsOf: url)), !bytes.isEmpty else { return }
    if damage.bool() {
      // One byte changed: only the fingerprint, the count of entries and what's unused may change unnoticed.
      let offset = Int(damage.word()) % bytes.count
      bytes[offset] ^= 1 | damage.byte()
      guard (try? Data(bytes).write(to: url)) != nil else { return }
      if let opened = try? AddressTable.open(url) {
        guard (32..<AddressTable.headerSize).contains(offset), opened.ranges() == merged else { throw Violation("a table damaged at byte \(offset) was opened") }
      }
    } else {
      // Ranges of the input's, with a checksum that fits: those out of order or overlapping are refused, the rest found.
      let four = Int(damage.byte() % 16), six = Int(damage.byte() % 8)
      let ends4 = AddressTable.headerSize + 4 * four, starts6 = (ends4 + 4 * four + 15) & ~15, size = starts6 + 32 * six
      var forged = [UInt8](repeating: 0, count: size)
      forged.replaceSubrange(0..<min(bytes.count, size), with: bytes.prefix(size))
      for index in AddressTable.headerSize..<size { forged[index] ^= damage.byte() }
      forged.replaceSubrange(0..<4, with: AddressTable.magic)
      storeLittleEndian(UInt64(AddressTable.version), at: 4, count: 4, in: &forged)
      storeLittleEndian(UInt64(four), at: 8, count: 8, in: &forged)
      storeLittleEndian(UInt64(six), at: 16, count: 8, in: &forged)
      storeLittleEndian(CRC64.of(Data(forged[AddressTable.headerSize...])), at: 24, count: 8, in: &forged)
      guard (try? Data(forged).write(to: url)) != nil, let opened = try? AddressTable.open(url) else { return }
      let ranges = opened.ranges()
      guard ranges.ipv4.count == four, ranges.ipv6.count == six else { throw Violation("a table of \(four) and \(six) ranges opened with others") }
      for (one, next) in zip(ranges.ipv4, ranges.ipv4.dropFirst()) where !(one.start <= one.end && one.end < next.start) {
        throw Violation("a table with ranges out of order was opened")
      }
      for (one, next) in zip(ranges.ipv6, ranges.ipv6.dropFirst()) where !(one.start <= one.end && one.end < next.start) {
        throw Violation("a table with ranges out of order was opened")
      }
      for range in ranges.ipv4.prefix(4) {
        for value in [range.start, range.end, range.end &+ 1] where opened.contains(.v4(value)) != isNamed(.v4(value), in: ranges) {
          throw Violation("an opened table is wrong about \(value)")
        }
      }
    }
  }

  private static func storeLittleEndian(_ value: UInt64, at offset: Int, count: Int, in bytes: inout [UInt8]) {
    for index in 0..<count { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
  }

  /// A file of this process's own, for what has to be read from a file.
  static func scratchFile(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "swirl-fuzz-\(ProcessInfo.processInfo.processIdentifier)-\(name)")
  }

  static var blocklistSeeds: [Data] {
    let text = """
      \u{FEFF}# PeerGuardian's P2P format
      Some Company, Inc.:1.2.3.0-1.2.3.255
      Name: with colons:2001:db8::-2001:db8::ffff
      001.002.004.000 - 001.002.004.255 , 000 , Another company
      001.002.005.000 - 001.002.005.255 , 200 , Allowed by its level
      10.0.0.0/8
      ::ffff:192.0.2.0/120 # a network written as IPv6
      2001:db8:1::/48 ; a network
      198.51.100.7
      [2001:db8::9]
      fe80::1%en0
      0.0.0.0/0
      5.6.7.8-5.6.7.1
      // a comment
      1.2.3.4-2001:db8::1
      not an address
      """
    let lines = Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
    return [
      Data([7]) + lines, Data([0]) + Data("1.1.1.1\n1.1.1.2\n1.1.1.0-1.1.1.1\n::1\n::2\n".utf8), Data([0x80]) + gzipStream(lines),
      Data([0x80]) + zipArchive(lines, name: "list.p2p"),
    ]
  }

  /// A gzip stream of stored blocks, which every gzip reader takes.
  static func gzipStream(_ data: Data) -> Data {
    var stream = Data([0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF])
    var rest = data[...]
    repeat {
      let block = rest.prefix(65_535)
      rest = rest.dropFirst(block.count)
      let length = UInt16(block.count)
      stream.append(contentsOf: [rest.isEmpty ? 1 : 0, UInt8(length & 0xFF), UInt8(length >> 8), UInt8(~length & 0xFF), UInt8(~length >> 8)])
      stream.append(block)
    } while !rest.isEmpty
    for value in [CRC32.of(data), UInt32(truncatingIfNeeded: data.count)] { stream.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    return stream
  }

  /// A ZIP archive with one stored file.
  static func zipArchive(_ data: Data, name: String) -> Data {
    func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    let crc = Int(CRC32.of(data)), file = [UInt8](name.utf8)
    let fields = le(20, 2) + le(0, 2) + le(0, 2) + le(0, 4) + le(crc, 4) + le(data.count, 4) + le(data.count, 4) + le(file.count, 2) + le(0, 2)
    let local = [0x50, 0x4B, 0x03, 0x04] + fields + file + [UInt8](data)
    let central = [0x50, 0x4B, 0x01, 0x02] + le(20, 2) + fields + le(0, 2) + le(0, 2) + le(0, 2) + le(0, 4) + le(0, 4) + file
    let end = [0x50, 0x4B, 0x05, 0x06] + le(0, 2) + le(0, 2) + le(1, 2) + le(1, 2) + le(central.count, 4) + le(local.count, 4) + le(0, 2)
    return Data(local + central + end)
  }

  // MARK: Watched folders

  /// A file in a watched folder, by its name, the first byte's length of it, and its contents. A torrent that's taken parses
  /// with its name, and the links of a text file are magnet links that read, each once, and no more than are taken.
  static func watchedFile(_ input: Data) throws {
    var bytes = Bytes(input)
    let name = String(decoding: bytes.chunk(), as: UTF8.self)
    let data = bytes.rest()
    let kinds: [WatchedFileKind] = [.torrent, .magnets, .text] + [WatchedFileKind.of(name)].compactMap { $0 }
    if let kind = WatchedFileKind.of(name), name.hasPrefix(".") || name.hasPrefix("~$") { throw Violation("\"\(name)\" was taken for \(kind)") }
    for kind in kinds {
      switch WatchedContents.read(data, kind: kind) {
      case .torrent(let file, let title):
        guard kind == .torrent, file == data, (try? Metainfo(data: file))?.info.name == title else { throw Violation("a torrent was taken as \(kind)") }
      case .links(let links):
        guard kind != .torrent, links.count <= WatchedContents.linkLimit, Set(links.map { $0.lowercased() }).count == links.count else {
          throw Violation("\(links.count) links were taken")
        }
        for link in links where link.prefix(8).lowercased() != "magnet:?" || (try? MagnetLink(link)) == nil || link.utf8.count > WatchedContents.lineLength {
          throw Violation("\(link.prefix(80)) was taken for a magnet link")
        }
        _ = WatchedContents.links(links).title
      case .nothing, .damaged:
        break
      }
    }
  }

  static var watchedSeeds: [Data] {
    let link = "magnet:?xt=urn:btih:c12fe1c06bba254a9dc9f519b335aa7c1367a88a&dn=Sintel&tr=udp%3A%2F%2Ftracker.example.org%3A1337"
    let links = "  \(link)\r\n\(link.uppercased())\nmagnet:?xt=urn:btih:zz\n\u{2028}MAGNET:?xt=urn:btmh:1220\(String(repeating: "ab", count: 32))\nhttp://example.org\n"
    return [
      Data(FuzzBytes.chunk(Data("films.magnet".utf8))) + Data(links.utf8),
      Data(FuzzBytes.chunk(Data("notes.TXT".utf8))) + Data("nothing for Swirl\n".utf8),
      Data(FuzzBytes.chunk(Data("~$lock.torrent".utf8))) + Data("d4:infod4:name1:a6:lengthi1e12:piece lengthi16384e6:pieces20:aaaaaaaaaaaaaaaaaaaaee".utf8),
      Data(FuzzBytes.chunk(Data("film.torrent.crdownload".utf8))) + Data([0xFF, 0xFE]),
    ]
  }
}
