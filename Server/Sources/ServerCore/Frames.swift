import Foundation

/// Messages between the server and each person's engine process: four bytes of length, most significant first, then JSON.
public enum Frame {
  /// Larger than any answer the bridge gives (RemoteKit refuses those above 16 MB), so only a broken process gets there.
  public static let maximumSize = 64 << 20

  public static func encode(_ payload: Data) -> Data {
    var length = UInt32(payload.count).bigEndian
    var data = Data(bytes: &length, count: 4)
    data.append(payload)
    return data
  }

  /// A message of a type, with its members.
  public static func message(_ type: String, _ members: [String: Any] = [:]) -> Data {
    var object = members
    object["type"] = type
    let payload = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    return encode(payload)
  }

  /// A message that carries JSON as it is, such as an answer of the bridge, without reading it first.
  public static func message(_ type: String, _ members: [String: Any], raw key: String, _ json: Data) -> Data {
    var object = members
    object["type"] = type
    var payload = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    // Into the object as its last member: `{...}` becomes `{...,"key":json}`.
    guard payload.last == UInt8(ascii: "}"), !json.isEmpty else { return encode(payload) }
    payload.removeLast()
    if payload.count > 1 { payload.append(UInt8(ascii: ",")) }
    payload.append(contentsOf: Array("\"\(key)\":".utf8))
    payload.append(json)
    payload.append(UInt8(ascii: "}"))
    return encode(payload)
  }
}

public enum FrameError: Error, Equatable {
  case tooLarge(Int)
}

/// Collects bytes as they come and hands out whole messages.
public struct FrameReader: Sendable {
  private var buffer: [UInt8] = []
  private var start = 0

  public init() {}

  public mutating func append(_ data: Data) {
    // What was handed out already goes once it's most of the buffer.
    if start > 0, start >= buffer.count / 2 {
      buffer.removeFirst(start)
      start = 0
    }
    buffer.append(contentsOf: data)
  }

  /// The next whole message, or nil until more bytes come.
  public mutating func next() throws -> Data? {
    guard buffer.count - start >= 4 else { return nil }
    let length = buffer[start..<start + 4].reduce(0) { $0 << 8 | Int($1) }
    guard length <= Frame.maximumSize else { throw FrameError.tooLarge(length) }
    guard buffer.count - start - 4 >= length else { return nil }
    let payload = Data(buffer[start + 4..<start + 4 + length])
    start += 4 + length
    return payload
  }

  public var pendingBytes: Int { buffer.count - start }
}
