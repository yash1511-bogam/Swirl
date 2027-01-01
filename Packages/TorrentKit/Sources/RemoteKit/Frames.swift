import Foundation

/// Frames on the encrypted connection: the length of what follows (4 bytes, big-endian), one byte for the kind, and the payload.
/// A message is kind 1, one UTF-8 JSON object. Other kinds are skipped, so a later version can add some without confusing an
/// older one, which only gets them after both said they know them.
public enum Frame {
  public static let message: UInt8 = 1

  public static func encode(_ payload: Data, kind: UInt8 = message) -> Data {
    let length = UInt32(payload.count + 1)
    var frame = Data(capacity: payload.count + 5)
    frame.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF), kind])
    frame.append(payload)
    return frame
  }

  public static func encode(_ message: JSONValue) -> Data { encode(message.serialized) }
}

public enum FrameError: Error, Sendable, Hashable {
  /// A frame that says it's longer than allowed. It's refused before anything of it is kept.
  case tooLarge(Int)
  /// A frame without even its kind.
  case empty
}

/// Takes bytes as they arrive and gives out whole messages. It never keeps more than one frame of at most `limit` bytes and
/// what came with the last read.
public struct FrameReader: Sendable {
  /// The largest payload accepted. It can change between frames, such as after pairing.
  public var limit: Int
  private var buffer: [UInt8] = []
  private var start = 0

  public init(limit: Int) { self.limit = limit }

  /// Bytes received but not yet given out.
  public var buffered: Int { buffer.count - start }

  public mutating func append(_ bytes: Data) throws {
    buffer.append(contentsOf: bytes)
    try check()
  }

  /// The next message's payload, or nil until all of it is there.
  public mutating func next() throws -> Data? {
    while true {
      try check()
      guard buffered >= 4 else { return nil }
      let length = header
      let end = start + 4 + length
      guard buffer.count >= end else { return nil }
      let kind = buffer[start + 4]
      let payload = Data(buffer[(start + 5)..<end])
      start = end
      compact()
      if kind == Frame.message { return payload }
    }
  }

  private var header: Int {
    Int(buffer[start]) << 24 | Int(buffer[start + 1]) << 16 | Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
  }

  private func check() throws {
    guard buffered >= 4 else { return }
    let length = header
    if length == 0 { throw FrameError.empty }
    if length - 1 > limit { throw FrameError.tooLarge(length - 1) }
  }

  private mutating func compact() {
    if start == buffer.count {
      buffer.removeAll(keepingCapacity: buffer.capacity <= 1 << 20)
      start = 0
    } else if start >= 1 << 16 {
      buffer.removeFirst(start)
      start = 0
    }
  }
}
