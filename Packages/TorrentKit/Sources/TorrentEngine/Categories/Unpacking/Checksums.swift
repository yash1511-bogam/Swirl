import Foundation

/// The CRC-32 of ZIP, gzip and xz (IEEE 802.3, reflected).
struct CRC32: Sendable {
  private(set) var value: UInt32 = 0

  init() {}

  static let table: [UInt32] = (0..<256).map { index in
    var crc = UInt32(index)
    for _ in 0..<8 { crc = crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
    return crc
  }

  mutating func update(_ bytes: UnsafeRawBufferPointer) {
    var crc = ~value
    Self.table.withUnsafeBufferPointer { table in
      for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    }
    value = ~crc
  }

  mutating func update(_ data: Data) { data.withUnsafeBytes { update($0) } }

  static func of(_ data: Data) -> UInt32 {
    var crc = CRC32()
    crc.update(data)
    return crc.value
  }
}

/// The CRC-64 that xz uses by default (ECMA-182, reflected).
struct CRC64: Sendable {
  private(set) var value: UInt64 = 0

  init() {}

  static let table: [UInt64] = (0..<256).map { index in
    var crc = UInt64(index)
    for _ in 0..<8 { crc = crc & 1 == 1 ? 0xC96C_5795_D787_0F42 ^ (crc >> 1) : crc >> 1 }
    return crc
  }

  mutating func update(_ bytes: UnsafeRawBufferPointer) {
    var crc = ~value
    Self.table.withUnsafeBufferPointer { table in
      for byte in bytes { crc = table[Int((crc ^ UInt64(byte)) & 0xFF)] ^ (crc >> 8) }
    }
    value = ~crc
  }

  mutating func update(_ data: Data) { data.withUnsafeBytes { update($0) } }

  static func of(_ data: Data) -> UInt64 {
    var crc = CRC64()
    crc.update(data)
    return crc.value
  }
}
