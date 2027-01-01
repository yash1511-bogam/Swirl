import Foundation

/// BEP 10 extension handshake and the extensions Swirl speaks.
struct ExtensionHandshake: Sendable, Equatable {
  /// Local message IDs we assign; peers send these IDs to us.
  static let ourMetadataID: UInt8 = 1
  static let ourPEXID: UInt8 = 2
  /// BEP 54, for pieces a peer no longer has.
  static let ourDontHaveID: UInt8 = 7
  /// libtorrent's `upload_only`: a peer tells that it became upload only (BEP 21), or isn't anymore, without another handshake.
  static let ourUploadOnlyID: UInt8 = 3
  /// BEP 55, for introducing peers behind closed routers to each other: Peer/Holepunch.swift. libtorrent uses the same number.
  static let ourHolepunchID: UInt8 = 4

  var messageIDs: [String: UInt8] = [:]
  var metadataSize: Int?
  var listenPort: UInt16?
  var client: String?
  var requestQueueLength: Int?
  var yourIP: Data?
  var isUploadOnly = false
  /// The peer said it prefers encrypted connections (`e`), which peer exchange passes on.
  var prefersEncryption: Bool?

  /// - Parameters:
  ///   - listenPort: The port others may connect to, or nil to say none, such as through a proxy.
  ///   - client: The app's name and version, or nil to say nothing about the app.
  ///   - holepunch: Whether to say that it speaks `ut_holepunch` (BEP 55).
  static func ours(
    metadataSize: Int?, listenPort: UInt16?, pexEnabled: Bool, uploadOnly: Bool, client: String? = PeerIdentity.clientVersion,
    holepunch: Bool = false
  ) -> ExtensionHandshake {
    var ids = ["ut_metadata": ourMetadataID, DontHaveMessage.name: ourDontHaveID, "upload_only": ourUploadOnlyID]
    if pexEnabled { ids["ut_pex"] = ourPEXID }
    if holepunch { ids[HolepunchMessage.name] = ourHolepunchID }
    // Never this device's own addresses, nor what it sees of the other's: neither is needed, and both can tell where it is.
    return ExtensionHandshake(
      messageIDs: ids, metadataSize: metadataSize, listenPort: listenPort, client: client, requestQueueLength: 500, yourIP: nil,
      isUploadOnly: uploadOnly)
  }

  func encoded() -> Data {
    var m: [Data: BencodeValue] = [:]
    for (name, id) in messageIDs { m[Data(name.utf8)] = .integer(Int64(id)) }
    var dict: [Data: BencodeValue] = [Data("m".utf8): .dictionary(m)]
    if let metadataSize { dict[Data("metadata_size".utf8)] = .int(metadataSize) }
    if let listenPort { dict[Data("p".utf8)] = .int(Int(listenPort)) }
    if let client { dict[Data("v".utf8)] = .string(client) }
    if let requestQueueLength { dict[Data("reqq".utf8)] = .int(requestQueueLength) }
    if let yourIP { dict[Data("yourip".utf8)] = .bytes(yourIP) }
    if isUploadOnly { dict[Data("upload_only".utf8)] = 1 }
    if let prefersEncryption { dict[Data("e".utf8)] = .int(prefersEncryption ? 1 : 0) }
    return Bencode.encode(.dictionary(dict))
  }

  init(
    messageIDs: [String: UInt8], metadataSize: Int?, listenPort: UInt16?, client: String?,
    requestQueueLength: Int?, yourIP: Data?, isUploadOnly: Bool
  ) {
    self.messageIDs = messageIDs
    self.metadataSize = metadataSize
    self.listenPort = listenPort
    self.client = client
    self.requestQueueLength = requestQueueLength
    self.yourIP = yourIP
    self.isUploadOnly = isUploadOnly
  }

  init(payload: Data) throws {
    let value = try Bencode.decode(payload, limits: .message)
    for (key, id) in value["m"]?.dictionary ?? [:] {
      guard let name = String(data: key, encoding: .utf8), let id = id.int, (0...255).contains(id) else { continue }
      if id > 0 { messageIDs[name] = UInt8(id) }
    }
    if let size = value["metadata_size"]?.int, size > 0, size < 64 * 1024 * 1024 { metadataSize = size }
    if let port = value["p"]?.int, (1...65535).contains(port) { listenPort = UInt16(port) }
    client = value["v"]?.string
    requestQueueLength = value["reqq"]?.int.map { min(max($0, 1), 2000) }
    yourIP = value["yourip"]?.data
    isUploadOnly = value["upload_only"]?.integer == 1
    prefersEncryption = value["e"]?.integer.map { $0 != 0 }
  }
}

/// BEP 9 metadata exchange messages.
enum MetadataMessage: Sendable, Equatable {
  static let pieceSize = 16 * 1024

  case request(piece: Int)
  case data(piece: Int, totalSize: Int, payload: Data)
  case reject(piece: Int)

  func encoded() -> Data {
    switch self {
    case .request(let piece): Bencode.encode(["msg_type": 0, "piece": .int(piece)])
    case .data(let piece, let total, let payload):
      Bencode.encode(["msg_type": 1, "piece": .int(piece), "total_size": .int(total)]) + payload
    case .reject(let piece): Bencode.encode(["msg_type": 2, "piece": .int(piece)])
    }
  }

  init(payload: Data) throws {
    let (header, length) = try Bencode.decodePrefix(payload)
    guard let type = header["msg_type"]?.int, let piece = header["piece"]?.int, piece >= 0 else {
      throw ChannelError.protocolViolation("bad ut_metadata message")
    }
    switch type {
    case 0: self = .request(piece: piece)
    case 1:
      let total = header["total_size"]?.int ?? 0
      self = .data(piece: piece, totalSize: total, payload: Data(payload.dropFirst(length)))
    case 2: self = .reject(piece: piece)
    default: throw ChannelError.protocolViolation("unknown ut_metadata type \(type)")
    }
  }
}

/// BEP 11 peer exchange.
struct PEXMessage: Sendable, Equatable {
  /// BEP 11's flags for an added peer.
  static let prefersEncryption: UInt8 = 0x01
  static let seed: UInt8 = 0x02
  static let utp: UInt8 = 0x04
  static let holepunch: UInt8 = 0x08
  /// A connection to it was made, so others can reach it.
  static let reachable: UInt8 = 0x10

  var added: [PeerAddress] = []
  var dropped: [PeerAddress] = []
  /// The flags of the added peers that have any, by their addresses.
  var flags: [PeerAddress: UInt8] = [:]

  init(added: [PeerAddress], dropped: [PeerAddress], flags: [PeerAddress: UInt8] = [:]) {
    self.added = added
    self.dropped = dropped
    self.flags = flags
  }

  init(payload: Data) throws {
    let value = try Bencode.decode(payload, limits: .message)
    let added4 = PeerAddress.parseCompact(value["added"]?.data ?? Data())
    let added6 = PeerAddress.parseCompact6(value["added6"]?.data ?? Data())
    added = added4 + added6
    dropped = PeerAddress.parseCompact(value["dropped"]?.data ?? Data())
      + PeerAddress.parseCompact6(value["dropped6"]?.data ?? Data())
    // Guard against floods: BEP 11 suggests at most 50 added peers per message.
    if added.count > 200 { added = Array(added.prefix(200)) }
    // One byte for each added peer, in the same order. Missing ones say nothing, and those beyond the peers are ignored.
    let kept = Set(added)
    for (list, key) in [(added4, "added.f"), (added6, "added6.f")] {
      guard let bytes = value[key]?.data else { continue }
      for (address, flag) in zip(list, bytes) where flag != 0 && kept.contains(address) { flags[address] = flag }
    }
  }

  func encoded() -> Data {
    func pack(_ list: [PeerAddress], v6: Bool) -> (addresses: Data, flags: Data) {
      var addresses = Data()
      var flags = Data()
      for address in list where address.isIPv6 == v6 {
        guard flags.count < 50, let compact = address.compact else { continue }
        addresses.append(compact)
        flags.append(self.flags[address] ?? 0)
      }
      return (addresses, flags)
    }
    let added4 = pack(added, v6: false)
    let added6 = pack(added, v6: true)
    return Bencode.encode([
      "added": .bytes(added4.addresses),
      "added.f": .bytes(added4.flags),
      "added6": .bytes(added6.addresses),
      "added6.f": .bytes(added6.flags),
      "dropped": .bytes(pack(dropped, v6: false).addresses),
      "dropped6": .bytes(pack(dropped, v6: true).addresses),
    ])
  }
}
