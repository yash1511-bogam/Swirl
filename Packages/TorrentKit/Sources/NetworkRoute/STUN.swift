import Foundation

/// STUN's Binding request and its answer (RFC 8489): a server says from which address and port a datagram came. That's
/// what others see, and an answer at all shows that UDP goes through. The answer comes from anyone who can send a datagram,
/// so it's only taken when it has this request's number, and every length in it is checked first.
enum STUN {
  private static let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
  /// More than any answer to a Binding request has.
  static let largest = 1_500

  static func newID() -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<12).map { _ in UInt8.random(in: 0...255, using: &generator) }
  }

  static func request(id: [UInt8]) -> Data { Data([0x00, 0x01, 0x00, 0x00] + cookie + id) }

  /// The address in a Binding success answer to the request with `id`, or nil for anything else.
  static func mappedAddress(in data: Data, id: [UInt8]) -> (address: NumericAddress, port: UInt16)? {
    let bytes = [UInt8](data)
    guard id.count == 12, (20...largest).contains(bytes.count), bytes[0] == 0x01, bytes[1] == 0x01 else { return nil }
    let length = Int(bytes[2]) << 8 | Int(bytes[3])
    guard length % 4 == 0, 20 + length <= bytes.count, Array(bytes[4..<8]) == cookie, Array(bytes[8..<20]) == id else { return nil }
    let end = 20 + length
    var offset = 20
    var plain: (address: NumericAddress, port: UInt16)?
    while offset + 4 <= end {
      let type = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
      let size = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
      let start = offset + 4
      guard start + size <= end else { return nil }
      let value = Array(bytes[start..<start + size])
      // XOR-MAPPED-ADDRESS, which nothing on the way changes by mistake, and the older MAPPED-ADDRESS.
      if type == 0x0020, let found = address(value, xor: true, id: id) { return found }
      if type == 0x0001, plain == nil { plain = address(value, xor: false, id: id) }
      // Values are padded to four bytes.
      offset = start + (size + 3) / 4 * 4
    }
    return plain
  }

  private static func address(_ value: [UInt8], xor: Bool, id: [UInt8]) -> (address: NumericAddress, port: UInt16)? {
    guard value.count >= 4, value[0] == 0 else { return nil }
    let port = (UInt16(value[2]) << 8 | UInt16(value[3])) ^ (xor ? 0x2112 : 0)
    let size: Int
    switch value[1] {
    case 1: size = 4
    case 2: size = 16
    default: return nil
    }
    guard value.count == 4 + size else { return nil }
    var raw = Array(value[4...])
    if xor { raw = zip(raw, cookie + id).map { $0 ^ $1 } }
    return NumericAddress(bytes: raw).map { (address: $0, port: port) }
  }
}
