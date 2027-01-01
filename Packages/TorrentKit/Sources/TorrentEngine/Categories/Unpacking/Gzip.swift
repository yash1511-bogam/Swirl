import Foundation

/// Reads gzip files (RFC 1952): one member after another, each checked with its CRC-32 and its size.
enum Gzip {
  static let magic: [UInt8] = [0x1F, 0x8B]

  /// Hands on everything the file holds. Nothing that comes out counts until its member's check passed, so whoever
  /// takes it has to throw away what it made if this throws.
  static func decode(_ reader: ByteReader, output: @escaping (UnsafeRawBufferPointer) throws -> Void) throws {
    var members = 0
    while true {
      let first = try reader.next()
      if first < 0 {
        guard members > 0 else { throw ArchiveProblem.damaged }
        return
      }
      // Some tools leave zeros at the end.
      if first == 0, members > 0 {
        while true {
          let byte = try reader.next()
          if byte < 0 { return }
          guard byte == 0 else { throw ArchiveProblem.damaged }
        }
      }
      let header = try [UInt8(first)] + reader.bytes(9)
      guard header[0] == 0x1F, header[1] == 0x8B else { throw ArchiveProblem.damaged }
      guard header[2] == 8 else { throw ArchiveProblem.unsupported(UnpackError.otherKind) }
      let flags = header[3]
      guard flags & 0xE0 == 0 else { throw ArchiveProblem.damaged }
      if flags & 4 != 0 {
        let extra = try reader.bytes(2)
        try reader.skip(Int64(extra.uint16(at: 0)))
      }
      if flags & 8 != 0 { try skipText(reader) }
      if flags & 16 != 0 { try skipText(reader) }
      if flags & 2 != 0 { try reader.skip(2) }
      var crc = CRC32()
      var size: UInt32 = 0
      let inflater = Inflater(reader: reader) { part in
        crc.update(part)
        size &+= UInt32(truncatingIfNeeded: part.count)
        try output(part)
      }
      try inflater.run()
      let trailer = try reader.bytes(8)
      guard trailer.uint32(at: 0) == crc.value, trailer.uint32(at: 4) == size else { throw ArchiveProblem.damaged }
      members += 1
    }
  }

  /// A name or comment in the header. It's never used: what the file is called here decides.
  private static func skipText(_ reader: ByteReader) throws {
    for _ in 0..<65_536 {
      if try reader.byte() == 0 { return }
    }
    throw ArchiveProblem.damaged
  }
}
