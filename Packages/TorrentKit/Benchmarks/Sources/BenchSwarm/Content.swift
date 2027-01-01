import Foundation

/// What files in a scenario contain: the same bytes every time for the same file, at any offset, without being stored.
/// The simulated peers make each block when it's asked for, and the torrent's hashes come from the same bytes.
public struct ContentGenerator: Sendable, Hashable {
  public enum Kind: String, Codable, Sendable, Hashable {
    /// Bytes that look random, so that nothing on the way can compress them.
    case random
    /// Only zeros, for files that take no room on the disk.
    case zeros
  }

  public let kind: Kind
  let key: UInt64

  /// - Parameter path: The file's path inside the torrent. Its bytes don't depend on where in the torrent it is.
  public init(kind: Kind, seed: UInt64, path: [String]) {
    self.kind = kind
    key = Self.mix(seed ^ Self.fnv1a(path.joined(separator: "/")))
  }

  /// Fills `buffer` with the file's bytes from `offset` on.
  public func fill(_ buffer: UnsafeMutableRawBufferPointer, at offset: Int64) {
    guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
    guard kind == .random else {
      base.initializeMemory(as: UInt8.self, repeating: 0, count: buffer.count)
      return
    }
    var position = 0
    var word = UInt64(max(offset, 0)) / 8
    var skip = Int(UInt64(max(offset, 0)) % 8)
    while position < buffer.count {
      let value = Self.mix(key &+ word &* 0x9E37_79B9_7F4A_7C15).littleEndian
      if skip == 0, buffer.count - position >= 8 {
        base.storeBytes(of: value, toByteOffset: position, as: UInt64.self)
        position += 8
      } else {
        let take = min(8 - skip, buffer.count - position)
        withUnsafeBytes(of: value) { raw in (base + position).copyMemory(from: raw.baseAddress! + skip, byteCount: take) }
        position += take
        skip = 0
      }
      word &+= 1
    }
  }

  public func bytes(at offset: Int64, count: Int) -> Data {
    var data = Data(count: max(count, 0))
    data.withUnsafeMutableBytes { fill($0, at: offset) }
    return data
  }

  /// SplitMix64's finalizer: every bit of the input moves about half of the output.
  static func mix(_ value: UInt64) -> UInt64 {
    var z = value
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  static func fnv1a(_ text: String) -> UInt64 {
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for byte in text.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x100_0000_01B3
    }
    return hash
  }
}

/// Numbers that are the same every time for the same seed, so that a scenario's peers, sizes and choices repeat exactly.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
  private var state: UInt64

  public init(seed: UInt64) { state = seed }

  public mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    return ContentGenerator.mix(state)
  }
}
