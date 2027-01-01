import Foundation

// Shared by the entrances of TorrentEngineTests and CloudStorageTests, through a link in each folder.

/// Takes structured values from the front of an input. Past its end everything is zero, so any input is a whole script.
struct FuzzBytes {
  private let data: [UInt8]
  private(set) var index = 0
  init(_ data: Data) { self.data = [UInt8](data) }

  var isEmpty: Bool { index >= data.count }
  var remaining: Int { max(data.count - index, 0) }

  mutating func byte() -> UInt8 {
    guard index < data.count else { return 0 }
    defer { index += 1 }
    return data[index]
  }
  mutating func bool() -> Bool { byte() & 1 == 1 }
  mutating func word() -> UInt16 { UInt16(byte()) << 8 | UInt16(byte()) }
  mutating func uint32() -> UInt32 {
    var value: UInt32 = 0
    for _ in 0..<4 { value = value << 8 | UInt32(byte()) }
    return value
  }
  /// A number below `bound`, from two bytes.
  mutating func number(below bound: Int) -> Int { bound <= 1 ? 0 : Int(word()) % bound }
  mutating func bytes(_ count: Int) -> Data {
    let count = min(max(count, 0), remaining)
    defer { index += count }
    return Data(data[index..<index + count])
  }
  /// One byte of length, or two more after 255, and that many bytes.
  mutating func chunk() -> Data {
    var count = Int(byte())
    if count == 255 { count = Int(word()) }
    return bytes(count)
  }
  mutating func rest() -> Data { bytes(remaining) }

  /// Writes what `chunk` reads, for seeds.
  static func chunk(_ data: Data) -> Data {
    let data = data.prefix(65_535)
    return data.count < 255 ? Data([UInt8(data.count)]) + data : Data([255, UInt8(data.count >> 8), UInt8(data.count & 0xFF)]) + data
  }
}
