#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
import Foundation

/// A file in a ZIP archive, as its central directory describes it.
struct ZipEntry: Sendable, Hashable {
  var name: String
  var isDirectory: Bool
  var isLink: Bool
  var isEncrypted: Bool
  var method: UInt16
  var crc: UInt32
  var compressedSize: Int64
  var size: Int64
  var localOffset: Int64
}

/// Reads the list of a ZIP archive (with ZIP64) from its end, as unzip does, and checks that no entry overlaps
/// another one, which is how some archives that are made to fill a disk work.
enum Zip {
  static let magic: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
  static let emptyMagic: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
  /// A list larger than this is made to take memory.
  static let maximumDirectory = 64 << 20

  /// - Returns: The entries in the order of the list, and where the list starts.
  static func entries(fd: Int32, size: Int64, maximumEntries: Int) throws -> (entries: [ZipEntry], directory: Int64) {
    guard size >= 22 else { throw ArchiveProblem.damaged }
    let tailLength = Int(min(size, 22 + 65_535 + 20))
    let tailStart = size - Int64(tailLength)
    let tail = try read(fd, at: tailStart, count: tailLength)
    var found: Int?
    var index = tail.count - 22
    while index >= 0 {
      if tail[index] == 0x50, tail[index + 1] == 0x4B, tail[index + 2] == 0x05, tail[index + 3] == 0x06,
        index + 22 + Int(tail.uint16(at: index + 20)) == tail.count
      {
        found = index
        break
      }
      index -= 1
    }
    guard let end = found else { throw ArchiveProblem.damaged }
    let endOffset = tailStart + Int64(end)
    let disk = tail.uint16(at: end + 4), directoryDisk = tail.uint16(at: end + 6)
    var count = Int64(tail.uint16(at: end + 10))
    var directorySize = Int64(tail.uint32(at: end + 12))
    var directoryOffset = Int64(tail.uint32(at: end + 16))
    var limit = endOffset
    guard disk == 0, directoryDisk == 0, tail.uint16(at: end + 8) == tail.uint16(at: end + 10) else {
      throw ArchiveProblem.unsupported(UnpackError.split)
    }
    if count == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
      // ZIP64: a locator just before, which says where the larger numbers are.
      guard end >= 20, tail.uint32(at: end - 20) == 0x0706_4B50 else { throw ArchiveProblem.damaged }
      guard tail.uint32(at: end - 16) == 0, tail.uint32(at: end - 4) <= 1 else { throw ArchiveProblem.unsupported(UnpackError.split) }
      // Numbers from the archive are compared without adding to them, so that none can overflow.
      guard let recordOffset = Int64(exactly: tail.uint64(at: end - 12)), recordOffset <= endOffset - 20 - 56 else { throw ArchiveProblem.damaged }
      let record = try read(fd, at: recordOffset, count: 56)
      guard record.uint32(at: 0) == 0x0606_4B50 else { throw ArchiveProblem.damaged }
      guard record.uint32(at: 16) == 0, record.uint32(at: 20) == 0 else { throw ArchiveProblem.unsupported(UnpackError.split) }
      guard record.uint64(at: 32) <= UInt64(Int64.max), record.uint64(at: 40) <= UInt64(Int64.max), record.uint64(at: 48) <= UInt64(Int64.max) else {
        throw ArchiveProblem.damaged
      }
      count = Int64(record.uint64(at: 32))
      directorySize = Int64(record.uint64(at: 40))
      directoryOffset = Int64(record.uint64(at: 48))
      limit = recordOffset
    }
    guard count <= Int64(maximumEntries) else { throw ArchiveProblem.tooManyFiles }
    guard directorySize <= Int64(maximumDirectory), directoryOffset >= 0, directoryOffset <= limit - directorySize else {
      throw ArchiveProblem.damaged
    }
    let directory = try read(fd, at: directoryOffset, count: Int(directorySize))
    var entries: [ZipEntry] = []
    entries.reserveCapacity(Int(count))
    var position = 0
    for _ in 0..<count {
      guard position + 46 <= directory.count, directory.uint32(at: position) == 0x0201_4B50 else { throw ArchiveProblem.damaged }
      let madeBy = directory.uint16(at: position + 4)
      let flags = directory.uint16(at: position + 8)
      let method = directory.uint16(at: position + 10)
      let crc = directory.uint32(at: position + 16)
      var compressed = Int64(directory.uint32(at: position + 20))
      var size = Int64(directory.uint32(at: position + 24))
      let nameLength = Int(directory.uint16(at: position + 28))
      let extraLength = Int(directory.uint16(at: position + 30))
      let commentLength = Int(directory.uint16(at: position + 32))
      let startDisk = directory.uint16(at: position + 34)
      let external = directory.uint32(at: position + 38)
      var offset = Int64(directory.uint32(at: position + 42))
      let nameStart = position + 46
      let next = nameStart + nameLength + extraLength + commentLength
      guard next <= directory.count else { throw ArchiveProblem.damaged }
      // Larger numbers are in the ZIP64 field, for those that didn't fit.
      var extra = nameStart + nameLength
      let extraEnd = extra + extraLength
      while extra + 4 <= extraEnd {
        let id = directory.uint16(at: extra), length = Int(directory.uint16(at: extra + 2))
        guard extra + 4 + length <= extraEnd else { break }
        if id == 0x0001 {
          var field = extra + 4
          func large() throws -> Int64 {
            guard field + 8 <= extra + 4 + length else { throw ArchiveProblem.damaged }
            let value = directory.uint64(at: field)
            field += 8
            guard value <= UInt64(Int64.max) else { throw ArchiveProblem.damaged }
            return Int64(value)
          }
          if size == 0xFFFF_FFFF { size = try large() }
          if compressed == 0xFFFF_FFFF { compressed = try large() }
          if offset == 0xFFFF_FFFF { offset = try large() }
        }
        extra += 4 + length
      }
      guard startDisk == 0 || startDisk == 0xFFFF else { throw ArchiveProblem.unsupported(UnpackError.split) }
      let name = decodeName(directory[nameStart..<nameStart + nameLength], isUTF8: flags & 0x0800 != 0)
      let mode = madeBy >> 8 == 3 ? external >> 16 : 0
      let isFolder = mode & 0o170000 == 0o040000 || (external & 0x10 != 0 && madeBy >> 8 == 0)
      let isDirectory = name.hasSuffix("/") || name.hasSuffix("\\") || isFolder
      let isLink = mode & 0o170000 == 0o120000
      entries.append(
        ZipEntry(
          name: name, isDirectory: isDirectory, isLink: isLink, isEncrypted: flags & 0x0041 != 0, method: method, crc: crc, compressedSize: compressed,
          size: size, localOffset: offset))
      position = next
    }
    // What two entries share would be unpacked twice, which is how some archives grow out of all proportion.
    let ordered = entries.filter { !$0.isDirectory || $0.compressedSize > 0 }.sorted { $0.localOffset < $1.localOffset }
    for (index, entry) in ordered.enumerated() {
      let next = index + 1 < ordered.count ? ordered[index + 1].localOffset : directoryOffset
      // The same as `localOffset + 30 + compressedSize <= next`, without adding numbers that can be as large as they like.
      guard entry.localOffset >= 0, entry.compressedSize >= 0, next - entry.localOffset >= 30, entry.compressedSize <= next - entry.localOffset - 30 else {
        throw ArchiveProblem.suspicious
      }
    }
    return (entries, directoryOffset)
  }

  /// Where an entry's data starts, after its local header.
  static func dataStart(fd: Int32, of entry: ZipEntry) throws -> Int64 {
    let header = try read(fd, at: entry.localOffset, count: 30)
    guard header.uint32(at: 0) == 0x0403_4B50 else { throw ArchiveProblem.damaged }
    return entry.localOffset + 30 + Int64(header.uint16(at: 26)) + Int64(header.uint16(at: 28))
  }

  static func read(_ fd: Int32, at offset: Int64, count: Int) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    var done = 0
    try bytes.withUnsafeMutableBytes { buffer in
      while done < count {
        let read = pread(fd, buffer.baseAddress! + done, count - done, off_t(offset) + off_t(done))
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { throw ArchiveProblem.damaged }
        done += read
      }
    }
    return bytes
  }

  /// UTF-8 when it says so, or when it is; otherwise the old DOS code page that ZIP started with.
  static func decodeName(_ bytes: ArraySlice<UInt8>, isUTF8: Bool) -> String {
    if isUTF8 || bytes.allSatisfy({ $0 < 0x80 }) { return String(decoding: bytes, as: UTF8.self) }
    if let text = String(bytes: bytes, encoding: .utf8) { return text }
    return String(bytes.map { $0 < 0x80 ? Character(Unicode.Scalar($0)) : codePage437[Int($0) - 0x80] })
  }

  static let codePage437: [Character] = Array(
    "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{00A0}")
}
