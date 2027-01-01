import Foundation

/// The parts of the peer wire protocol (BEP 3) that the simulated peers speak. Written from the standard, not from the
/// engine, so that a misreading of it in the engine shows up as a failed scenario.
public enum Wire {
  static let protocolName = Array("BitTorrent protocol".utf8)
  static let handshakeLength = 68
  /// A bitfield for the most pieces a torrent may have, with room to spare. Anything longer is hostile.
  public static let maximumLength = (1 << 21) / 8 + (1 << 16)

  public struct Handshake: Equatable, Sendable {
    public var reserved: [UInt8]
    public var infoHash: Data
    public var peerID: Data
  }

  public enum Message: Equatable, Sendable {
    case keepAlive
    case choke, unchoke, interested, notInterested
    case have(Int)
    case bitfield([UInt8])
    case request(piece: Int, offset: Int, length: Int)
    case piece(piece: Int, offset: Int, block: ArraySlice<UInt8>)
    case cancel(piece: Int, offset: Int, length: Int)
    /// Everything else a peer may send, such as the DHT port or extension messages, which these peers ignore.
    case other(UInt8)
  }

  public static func handshake(infoHash: Data, peerID: Data) -> [UInt8] {
    [19] + protocolName + [UInt8](repeating: 0, count: 8) + [UInt8](infoHash) + [UInt8](peerID)
  }

  /// Nil unless it's 68 bytes of a BitTorrent handshake.
  public static func parseHandshake(_ bytes: [UInt8]) -> Handshake? {
    guard bytes.count == handshakeLength, bytes[0] == 19, Array(bytes[1..<20]) == protocolName else { return nil }
    return Handshake(reserved: Array(bytes[20..<28]), infoHash: Data(bytes[28..<48]), peerID: Data(bytes[48..<68]))
  }

  /// A message's body, everything after its length. Nil if it's malformed, which ends the connection.
  public static func parse(_ body: ArraySlice<UInt8>) -> Message? {
    guard let id = body.first else { return .keepAlive }
    let payload = body.dropFirst()
    func int(_ at: Int) -> Int? {
      guard payload.count >= at + 4 else { return nil }
      let start = payload.startIndex + at
      return Int(UInt32(payload[start]) << 24 | UInt32(payload[start + 1]) << 16 | UInt32(payload[start + 2]) << 8 | UInt32(payload[start + 3]))
    }
    switch id {
    case 0, 1, 2, 3:
      guard payload.isEmpty else { return nil }
      return [Message.choke, .unchoke, .interested, .notInterested][Int(id)]
    case 4:
      guard payload.count == 4, let index = int(0) else { return nil }
      return .have(index)
    case 5: return .bitfield(Array(payload))
    case 6, 8:
      guard payload.count == 12, let piece = int(0), let offset = int(4), let length = int(8) else { return nil }
      return id == 6 ? .request(piece: piece, offset: offset, length: length) : .cancel(piece: piece, offset: offset, length: length)
    case 7:
      guard payload.count >= 8, let piece = int(0), let offset = int(4) else { return nil }
      return .piece(piece: piece, offset: offset, block: payload.dropFirst(8))
    default: return .other(id)
    }
  }

  public static func encode(_ message: Message) -> [UInt8] {
    var body: [UInt8] = []
    func int(_ value: Int) { append(UInt32(truncatingIfNeeded: value), to: &body) }
    switch message {
    case .keepAlive: break
    case .choke: body = [0]
    case .unchoke: body = [1]
    case .interested: body = [2]
    case .notInterested: body = [3]
    case .have(let index):
      body = [4]
      int(index)
    case .bitfield(let bits): body = [5] + bits
    case .request(let piece, let offset, let length), .cancel(let piece, let offset, let length):
      if case .request = message { body = [6] } else { body = [8] }
      int(piece)
      int(offset)
      int(length)
    case .piece(let piece, let offset, let block):
      body = [7]
      int(piece)
      int(offset)
      body += block
    case .other(let id): body = [id]
    }
    var out: [UInt8] = []
    out.reserveCapacity(body.count + 4)
    append(UInt32(body.count), to: &out)
    return out + body
  }

  static func append(_ value: UInt32, to bytes: inout [UInt8]) {
    bytes.append(UInt8(value >> 24))
    bytes.append(UInt8(value >> 16 & 0xFF))
    bytes.append(UInt8(value >> 8 & 0xFF))
    bytes.append(UInt8(value & 0xFF))
  }

  /// Writes a piece message's header in front of a block that's already in place: 13 bytes.
  static func pieceHeader(piece: Int, offset: Int, length: Int, into buffer: UnsafeMutableRawBufferPointer) {
    var header: [UInt8] = []
    header.reserveCapacity(13)
    append(UInt32(9 + length), to: &header)
    header.append(7)
    append(UInt32(truncatingIfNeeded: piece), to: &header)
    append(UInt32(truncatingIfNeeded: offset), to: &header)
    header.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: 13) }
  }

  /// Which pieces a bitfield says a peer has. Nil if its length or its spare bits are wrong.
  public static func pieces(in bitfield: [UInt8], count: Int) -> [Bool]? {
    guard bitfield.count == (count + 7) / 8 else { return nil }
    var result = [Bool](repeating: false, count: count)
    for index in 0..<count { result[index] = bitfield[index >> 3] & (0x80 >> UInt8(index & 7)) != 0 }
    let spare = bitfield.count * 8 - count
    if spare > 0, let last = bitfield.last, last & UInt8((1 << spare) - 1) != 0 { return nil }
    return result
  }

  public static func bitfield(_ has: [Bool]) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: (has.count + 7) / 8)
    for (index, present) in has.enumerated() where present { bytes[index >> 3] |= 0x80 >> UInt8(index & 7) }
    return bytes
  }
}
