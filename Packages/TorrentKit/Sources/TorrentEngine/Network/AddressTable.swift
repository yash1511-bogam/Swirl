#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// Ranges of addresses, as a blocklist names them: IPv4 and IPv6 apart, and once `merge` ran, sorted, with those that touch
/// or overlap made one.
struct AddressRanges: Sendable, Equatable {
  struct Four: Sendable, Hashable {
    var start: UInt32
    var end: UInt32
  }

  struct Six: Sendable, Hashable {
    var start: UInt128
    var end: UInt128
  }

  var ipv4: [Four] = []
  var ipv6: [Six] = []

  var count: Int { ipv4.count + ipv6.count }

  /// False if the two ends aren't the same kind of address, or the range is the wrong way round.
  @discardableResult
  mutating func add(_ start: AddressKey, _ end: AddressKey) -> Bool {
    switch (start, end) {
    case (.v4(let first), .v4(let last)) where first <= last: ipv4.append(Four(start: first, end: last))
    case (.v6(let first), .v6(let last)) where first <= last: ipv6.append(Six(start: first, end: last))
    default: return false
    }
    return true
  }

  /// Sorts them and makes one of those that touch or overlap, in place, so that the largest list needs no second copy.
  mutating func merge() {
    ipv4.sort { $0.start < $1.start }
    var kept = 0
    for index in ipv4.indices {
      let range = ipv4[index]
      if kept > 0, range.start <= ipv4[kept - 1].end || range.start - 1 == ipv4[kept - 1].end {
        ipv4[kept - 1].end = max(ipv4[kept - 1].end, range.end)
      } else {
        ipv4[kept] = range
        kept += 1
      }
    }
    ipv4.removeLast(ipv4.count - kept)
    ipv6.sort { $0.start < $1.start }
    kept = 0
    for index in ipv6.indices {
      let range = ipv6[index]
      if kept > 0, range.start <= ipv6[kept - 1].end || range.start - 1 == ipv6[kept - 1].end {
        ipv6[kept - 1].end = max(ipv6[kept - 1].end, range.end)
      } else {
        ipv6[kept] = range
        kept += 1
      }
    }
    ipv6.removeLast(ipv6.count - kept)
  }

  mutating func append(_ other: AddressRanges) {
    ipv4 += other.ipv4
    ipv6 += other.ipv6
  }
}

/// A blocklist compiled into a file of its own, which is mapped into memory instead of read: only the parts that lookups
/// touch are ever loaded, so a million ranges cost little memory. Each lookup is a binary search there, without making
/// anything on the heap.
///
/// The file has a header of 64 bytes, then the starts of the IPv4 ranges, their ends, and the same for IPv6, all little-endian.
/// It's checked completely when it's opened: a damaged one is never used.
final class AddressTable: @unchecked Sendable {
  enum Problem: Error, Equatable {
    case unreadable
    case damaged
    case tooLarge
  }

  static let headerSize = 64
  static let magic: [UInt8] = Array("SWBL".utf8)
  static let version: UInt32 = 1
  /// More ranges of one kind than any list has. It keeps every offset far from overflowing.
  static let largestCount = 1 << 24

  /// Where everything is, and what the header says, once the whole file was checked.
  private struct Layout {
    var ipv4Count = 0
    var ipv6Count = 0
    var checksum: UInt64 = 0
    var fingerprint: UInt64 = 0
    var entries = 0
    var ipv4Ends = 0
    var ipv6Starts = 0
    var ipv6Ends = 0
    var size = 0

    init(ipv4: Int, ipv6: Int) {
      ipv4Count = ipv4
      ipv6Count = ipv6
      ipv4Ends = AddressTable.headerSize + 4 * ipv4
      // IPv6 starts at a multiple of 16.
      ipv6Starts = (ipv4Ends + 4 * ipv4 + 15) & ~15
      ipv6Ends = ipv6Starts + 16 * ipv6
      size = ipv6Ends + 16 * ipv6
    }
  }

  let ipv4Count: Int
  let ipv6Count: Int
  /// The CRC-64 of everything after the header, which tells two tables apart.
  let checksum: UInt64
  /// What the table was made of, for one that's made of several lists: see `AddressFilter`.
  let fingerprint: UInt64
  /// How many entries the lists had before they were merged.
  let entries: Int

  private let base: UnsafeRawPointer
  private let length: Int
  private let ipv4Ends: Int
  private let ipv6Starts: Int
  private let ipv6Ends: Int

  var count: Int { ipv4Count + ipv6Count }

  /// Only for memory that `check` found whole. It's unmapped when the table goes.
  private init(base: UnsafeRawPointer, layout: Layout) {
    self.base = base
    length = layout.size
    ipv4Count = layout.ipv4Count
    ipv6Count = layout.ipv6Count
    checksum = layout.checksum
    fingerprint = layout.fingerprint
    entries = layout.entries
    ipv4Ends = layout.ipv4Ends
    ipv6Starts = layout.ipv6Starts
    ipv6Ends = layout.ipv6Ends
  }

  deinit { munmap(UnsafeMutableRawPointer(mutating: base), length) }

  /// Reads the header and checks everything after it: its size, its checksum, and that the ranges are sorted and apart,
  /// which a binary search needs.
  private static func check(_ base: UnsafeRawPointer, length: Int) throws -> Layout {
    guard length >= headerSize, (0..<4).allSatisfy({ base.load(fromByteOffset: $0, as: UInt8.self) == magic[$0] }), read32(base, 4) == version
    else { throw Problem.damaged }
    let four = read64(base, 8), six = read64(base, 16)
    guard four <= UInt64(largestCount), six <= UInt64(largestCount) else { throw Problem.damaged }
    var layout = Layout(ipv4: Int(four), ipv6: Int(six))
    guard layout.size == length else { throw Problem.damaged }
    // Between the IPv4 ends and the IPv6 starts there's only padding, which `write` leaves zero. The counts aren't under the
    // checksum, and without this an odd count and the next even one fit the same file.
    let padding = layout.ipv4Ends + 4 * layout.ipv4Count
    guard (padding..<layout.ipv6Starts).allSatisfy({ base.load(fromByteOffset: $0, as: UInt8.self) == 0 }) else { throw Problem.damaged }
    layout.checksum = read64(base, 24)
    layout.fingerprint = read64(base, 32)
    layout.entries = Int(min(read64(base, 40), UInt64(Int.max)))
    var crc = CRC64()
    crc.update(UnsafeRawBufferPointer(start: base + headerSize, count: length - headerSize))
    guard crc.value == layout.checksum else { throw Problem.damaged }
    var previous4: UInt32 = 0
    for index in 0..<layout.ipv4Count {
      let start = read32(base, headerSize + 4 * index), end = read32(base, layout.ipv4Ends + 4 * index)
      guard start <= end, index == 0 || start > previous4 else { throw Problem.damaged }
      previous4 = end
    }
    var previous6: UInt128 = 0
    for index in 0..<layout.ipv6Count {
      let start = read128(base, layout.ipv6Starts + 16 * index), end = read128(base, layout.ipv6Ends + 16 * index)
      guard start <= end, index == 0 || start > previous6 else { throw Problem.damaged }
      previous6 = end
    }
    return layout
  }

  // MARK: Opening and writing

  /// Maps a table that `write` made. Throws if it's missing, can't be read or isn't whole.
  static func open(_ url: URL) throws -> AddressTable {
    let fd = url.withUnsafeFileSystemRepresentation { path in path.map(openForReading) ?? -1 }
    guard fd >= 0 else { throw Problem.unreadable }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw Problem.unreadable }
    let size = Int(info.st_size)
    guard size >= headerSize else { throw Problem.damaged }
    guard size <= Layout(ipv4: largestCount, ipv6: largestCount).size else { throw Problem.tooLarge }
    // Android's headers say it's never nil, and the others' that it can be.
    let start: UnsafeMutableRawPointer? = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
    guard let mapped = start, mapped != UnsafeMutableRawPointer(bitPattern: -1) else {
      throw Problem.unreadable
    }
    do {
      return AddressTable(base: UnsafeRawPointer(mapped), layout: try check(UnsafeRawPointer(mapped), length: size))
    } catch {
      munmap(mapped, size)
      throw error
    }
  }

  /// Writes merged ranges as a table, in place of what was there, all at once. Returns the table's checksum.
  @discardableResult
  static func write(_ ranges: AddressRanges, entries: Int, fingerprint: UInt64 = 0, to url: URL) throws -> UInt64 {
    guard ranges.ipv4.count <= largestCount, ranges.ipv6.count <= largestCount else { throw Problem.tooLarge }
    let layout = Layout(ipv4: ranges.ipv4.count, ipv6: ranges.ipv6.count)
    var data = Data(count: layout.size)
    let checksum = data.withUnsafeMutableBytes { raw -> UInt64 in
      for (index, byte) in magic.enumerated() { raw[index] = byte }
      raw.storeBytes(of: version.littleEndian, toByteOffset: 4, as: UInt32.self)
      raw.storeBytes(of: UInt64(ranges.ipv4.count).littleEndian, toByteOffset: 8, as: UInt64.self)
      raw.storeBytes(of: UInt64(ranges.ipv6.count).littleEndian, toByteOffset: 16, as: UInt64.self)
      raw.storeBytes(of: fingerprint.littleEndian, toByteOffset: 32, as: UInt64.self)
      raw.storeBytes(of: UInt64(max(entries, 0)).littleEndian, toByteOffset: 40, as: UInt64.self)
      for (index, range) in ranges.ipv4.enumerated() {
        raw.storeBytes(of: range.start.littleEndian, toByteOffset: headerSize + 4 * index, as: UInt32.self)
        raw.storeBytes(of: range.end.littleEndian, toByteOffset: layout.ipv4Ends + 4 * index, as: UInt32.self)
      }
      for (index, range) in ranges.ipv6.enumerated() {
        store6(range.start, in: raw, at: layout.ipv6Starts + 16 * index)
        store6(range.end, in: raw, at: layout.ipv6Ends + 16 * index)
      }
      var crc = CRC64()
      crc.update(UnsafeRawBufferPointer(rebasing: raw[headerSize...]))
      raw.storeBytes(of: crc.value.littleEndian, toByteOffset: 24, as: UInt64.self)
      return crc.value
    }
    try data.write(to: url, options: .atomic)
    return checksum
  }

  private static func store6(_ value: UInt128, in raw: UnsafeMutableRawBufferPointer, at offset: Int) {
    raw.storeBytes(of: UInt64(truncatingIfNeeded: value >> 64).littleEndian, toByteOffset: offset, as: UInt64.self)
    raw.storeBytes(of: UInt64(truncatingIfNeeded: value).littleEndian, toByteOffset: offset + 8, as: UInt64.self)
  }

  // MARK: Looking up

  /// Whether a range holds the address.
  func contains(_ key: AddressKey) -> Bool {
    var probes = 0
    return contains(key, probes: &probes)
  }

  /// The same, counting how many ranges the search looked at, which tests check: never more than the bits of the count, plus one.
  func contains(_ key: AddressKey, probes: inout Int) -> Bool {
    switch key {
    case .v4(let value):
      // The first range that starts after the address; the one before it is the only one that can hold it.
      var low = 0
      var high = ipv4Count
      while low < high {
        let middle = (low + high) >> 1
        probes += 1
        if start4(middle) <= value { low = middle + 1 } else { high = middle }
      }
      return low > 0 && end4(low - 1) >= value
    case .v6(let value):
      var low = 0
      var high = ipv6Count
      while low < high {
        let middle = (low + high) >> 1
        probes += 1
        if start6(middle) <= value { low = middle + 1 } else { high = middle }
      }
      return low > 0 && end6(low - 1) >= value
    }
  }

  /// Every range again, for making one table of several.
  func ranges() -> AddressRanges {
    var ranges = AddressRanges()
    ranges.ipv4.reserveCapacity(ipv4Count)
    ranges.ipv6.reserveCapacity(ipv6Count)
    for index in 0..<ipv4Count { ranges.ipv4.append(AddressRanges.Four(start: start4(index), end: end4(index))) }
    for index in 0..<ipv6Count { ranges.ipv6.append(AddressRanges.Six(start: start6(index), end: end6(index))) }
    return ranges
  }

  @inline(__always) private func start4(_ index: Int) -> UInt32 { Self.read32(base, Self.headerSize + 4 * index) }
  @inline(__always) private func end4(_ index: Int) -> UInt32 { Self.read32(base, ipv4Ends + 4 * index) }
  @inline(__always) private func start6(_ index: Int) -> UInt128 { Self.read128(base, ipv6Starts + 16 * index) }
  @inline(__always) private func end6(_ index: Int) -> UInt128 { Self.read128(base, ipv6Ends + 16 * index) }

  @inline(__always) private static func read32(_ base: UnsafeRawPointer, _ offset: Int) -> UInt32 {
    UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
  }

  @inline(__always) private static func read64(_ base: UnsafeRawPointer, _ offset: Int) -> UInt64 {
    UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
  }

  @inline(__always) private static func read128(_ base: UnsafeRawPointer, _ offset: Int) -> UInt128 {
    UInt128(read64(base, offset)) << 64 | UInt128(read64(base, offset + 8))
  }
}

/// The system's `open`, which `AddressTable.open` would hide.
private func openForReading(_ path: UnsafePointer<CChar>) -> Int32 { open(path, O_RDONLY | O_CLOEXEC) }
