import Foundation

/// Sequence and acknowledgement numbers of uTP (BEP 29). They're 16 bits and start over after 65535, so they're only
/// ever compared by their distance: whichever lies less than half the space behind the other comes first.
enum UTPSequence {
  /// Whether `a` comes before `b`.
  static func precedes(_ a: UInt16, _ b: UInt16) -> Bool { Int16(bitPattern: a &- b) < 0 }

  /// Steps from `a` forward to `b`, between -32768 and 32767: negative when `b` comes before `a`.
  static func offset(from a: UInt16, to b: UInt16) -> Int { Int(Int16(bitPattern: b &- a)) }

  /// Whether `value` lies in the closed range from `low` to `high`, counted forward from `low`.
  static func contains(_ value: UInt16, from low: UInt16, through high: UInt16) -> Bool {
    UInt16(value &- low) <= UInt16(high &- low)
  }
}

/// One uTP packet (BEP 29, version 1): a header of 20 bytes, a chain of extensions, and for `data` the payload.
///
/// Everything here comes from strangers, so parsing is strict: the version must be 1, the type known, every extension
/// has to fit, a selective acknowledgement is a multiple of 4 bytes, there are at most `largestChain` extensions, and
/// only `data` carries a payload. Unknown extensions are skipped by their length, as the BEP lets newer ones be added.
struct UTPPacket: Sendable, Hashable {
  enum Kind: UInt8, Sendable, CaseIterable {
    /// Bytes of the stream. It takes a sequence number.
    case data = 0
    /// The last packet of the sender's direction. It takes a sequence number, and nothing comes after it.
    case fin = 1
    /// Only acknowledges. It takes no sequence number and is never acknowledged itself.
    case state = 2
    /// Ends the connection at once.
    case reset = 3
    /// Opens a connection. It takes a sequence number, and its connection ID is the opener's receive ID.
    case syn = 4
  }

  static let version: UInt8 = 1
  static let headerSize = 20
  /// Extensions after the header. An MTU probe with padding of 8 KB needs 33.
  static let largestChain = 40
  /// The extension type of a selective acknowledgement.
  static let selectiveAckType: UInt8 = 1
  /// The longest selective acknowledgement this side sends: 256 packets after the next one that's missing.
  static let largestSelectiveAck = 32

  var kind: Kind
  var connectionID: UInt16
  /// The sender's clock when it sent this, in microseconds, starting over after 2^32.
  var timestamp: UInt32
  /// How late the sender's last packet from us arrived by its own clock: the one-way delay of our direction, plus the
  /// difference between the two clocks. Zero if it hasn't measured one yet.
  var timestampDifference: UInt32
  /// What the sender can still take, in bytes.
  var window: UInt32
  var sequence: UInt16
  /// The last packet the sender received in order.
  var acknowledgement: UInt16
  /// Which packets after `acknowledgement + 1` arrived: bit 0 of the first byte is `acknowledgement + 2`.
  var selectiveAck: Data?
  /// Zeroed selective acknowledgements that only make the packet larger, for MTU probes. Their lengths, in bytes.
  var padding: [Int] = []
  var payload = Data()

  init(
    kind: Kind, connectionID: UInt16, timestamp: UInt32, timestampDifference: UInt32, window: UInt32, sequence: UInt16,
    acknowledgement: UInt16, selectiveAck: Data? = nil, padding: [Int] = [], payload: Data = Data()
  ) {
    self.kind = kind
    self.connectionID = connectionID
    self.timestamp = timestamp
    self.timestampDifference = timestampDifference
    self.window = window
    self.sequence = sequence
    self.acknowledgement = acknowledgement
    self.selectiveAck = selectiveAck
    self.padding = padding
    self.payload = payload
  }

  /// The packet's size on the wire, without IP and UDP.
  var size: Int {
    Self.headerSize + (selectiveAck.map { 2 + $0.count } ?? 0) + padding.reduce(0) { $0 + 2 + $1 } + payload.count
  }

  // MARK: Reading

  /// The packet in `data`, or nil if it isn't a well-formed uTP packet of version 1.
  static func parse(_ data: Data) -> UTPPacket? {
    guard data.count >= headerSize, data.count <= UDPMultiplexer.largestDatagram else { return nil }
    let base = data.startIndex
    let first = data[base]
    guard first & 0x0F == version, let kind = Kind(rawValue: first >> 4) else { return nil }
    var packet = UTPPacket(
      kind: kind, connectionID: data.uint16BE(at: 2), timestamp: data.uint32BE(at: 4), timestampDifference: data.uint32BE(at: 8),
      window: data.uint32BE(at: 12), sequence: data.uint16BE(at: 16), acknowledgement: data.uint16BE(at: 18))
    var type = data[base + 1]
    var offset = headerSize
    var chain = 0
    while type != 0 {
      chain += 1
      guard chain <= largestChain, offset + 2 <= data.count else { return nil }
      let next = data[base + offset]
      let length = Int(data[base + offset + 1])
      guard offset + 2 + length <= data.count else { return nil }
      if type == selectiveAckType {
        guard length >= 4, length % 4 == 0 else { return nil }
        // The first one counts. Later ones only pad a probe.
        if packet.selectiveAck == nil { packet.selectiveAck = Data(data[(base + offset + 2)..<(base + offset + 2 + length)]) }
      }
      offset += 2 + length
      type = next
    }
    if offset < data.count {
      guard kind == .data else { return nil }
      packet.payload = Data(data[(base + offset)...])
    }
    return packet
  }

  /// Whether the packet `acknowledgement + 2 + index` is marked as received.
  func isSelectivelyAcknowledged(_ index: Int) -> Bool {
    guard let mask = selectiveAck, index >= 0, index / 8 < mask.count else { return false }
    return mask[mask.startIndex + index / 8] & (1 << UInt8(index % 8)) != 0
  }

  // MARK: Writing

  func encoded() -> Data {
    var data = Data(capacity: size)
    data.append(kind.rawValue << 4 | Self.version)
    var extensions: [(type: UInt8, body: Data)] = []
    if let selectiveAck { extensions.append((Self.selectiveAckType, selectiveAck)) }
    for length in padding { extensions.append((Self.selectiveAckType, Data(count: length))) }
    data.append(extensions.first?.type ?? 0)
    data.appendBE(connectionID)
    data.appendBE(timestamp)
    data.appendBE(timestampDifference)
    data.appendBE(window)
    data.appendBE(sequence)
    data.appendBE(acknowledgement)
    for (index, item) in extensions.enumerated() {
      data.append(index + 1 < extensions.count ? extensions[index + 1].type : 0)
      data.append(UInt8(item.body.count))
      data.append(item.body)
    }
    data.append(payload)
    return data
  }

  /// A selective acknowledgement for the packets in `received` that came out of order after `acknowledgement`, or nil if
  /// none is near enough to say so.
  static func makeSelectiveAck(after acknowledgement: UInt16, received: some Sequence<UInt16>) -> Data? {
    var bytes = [UInt8](repeating: 0, count: largestSelectiveAck)
    var highest = -1
    for sequence in received {
      let index = UTPSequence.offset(from: acknowledgement &+ 2, to: sequence)
      guard index >= 0, index < largestSelectiveAck * 8 else { continue }
      bytes[index / 8] |= 1 << UInt8(index % 8)
      highest = max(highest, index)
    }
    guard highest >= 0 else { return nil }
    let length = (highest / 8 + 4) / 4 * 4
    return Data(bytes[0..<length])
  }

  /// Lengths of zeroed selective acknowledgements that fill `bytes` behind the header, or a few bytes less: each one is
  /// 2 bytes and a body of 4 to 252 bytes in steps of 4.
  static func paddingBlocks(filling bytes: Int) -> [Int] {
    guard bytes >= 6 else { return [] }
    let full = (bytes - 6) / 254
    var last = bytes - 254 * full - 2
    last -= last % 4
    return Array(repeating: 252, count: full) + [min(max(last, 4), 252)]
  }
}
