import Foundation

/// A node of the DHT as others hand it out: its ID and where it answers.
struct DHTContact: Sendable, Hashable, Codable {
  var id: Data
  var address: PeerAddress

  init(id: Data, address: PeerAddress) {
    self.id = id
    self.address = address
  }
}

/// The DHT's messages (KRPC, BEP 5), with what BEP 32 (IPv6), BEP 33 (scrapes), BEP 42 (security) and BEP 43 (read-only
/// nodes) add to them.
///
/// Every message comes from a stranger: whatever has the wrong kind or size counts as missing, and a message without what
/// it must have isn't one. The fuzzer reaches all of it through `KRPCMessage.parse`.
enum KRPC {
  /// Larger messages are dropped unread. Answers should stay within 1024 bytes (BEP 32), but some apps send a little more.
  static let largest = 4096
  /// What this node sends at most (BEP 32): it crosses any tunnel without being cut up.
  static let largestReply = 1024
  /// Nodes and peers taken from one answer. Honest nodes send 8 nodes, and peers that fit into one datagram.
  static let contactLimit = 32
  static let valueLimit = 200
  /// What questions say about the app, unless it should say nothing: two letters and a version (BEP 20's style).
  static let version = Data("ST10".utf8)

  static func key(_ text: String) -> Data { Data(text.utf8) }

  /// Compact node info: 26 bytes for IPv4, 38 for IPv6, the ID first.
  static func contactLength(_ family: AddressFamily) -> Int { family == .ipv4 ? 26 : 38 }

  /// The nodes in a `nodes` (IPv4) or `nodes6` (IPv6) string. Entries that aren't a usable address are left out, and so is
  /// anything after the last whole entry.
  static func contacts(_ data: Data?, family: AddressFamily) -> [DHTContact] {
    guard let data else { return [] }
    let length = contactLength(family)
    var contacts: [DHTContact] = []
    var offset = data.startIndex
    while offset + length <= data.endIndex, contacts.count < contactLimit {
      let id = Data(data[offset..<(offset + 20)])
      let rest = Data(data[(offset + 20)..<(offset + length)])
      let parsed = family == .ipv4 ? PeerAddress.parseCompact(rest) : PeerAddress.parseCompact6(rest)
      if let address = parsed.first, address.isValidPeer { contacts.append(DHTContact(id: id, address: address)) }
      offset += length
    }
    return contacts
  }

  /// The compact form of the contacts of one kind of address, for `nodes` or `nodes6`.
  static func compact(_ contacts: [DHTContact], family: AddressFamily) -> Data {
    var data = Data()
    for contact in contacts where contact.address.family == family && contact.id.count == 20 {
      guard let compact = contact.address.compact, compact.count == contactLength(family) - 20 else { continue }
      data.append(contact.id)
      data.append(compact)
    }
    return data
  }

  /// A peer in `values`: 6 bytes for IPv4, 18 for IPv6. BEP 32 says that one list may hold both.
  static func peer(_ data: Data) -> PeerAddress? {
    let found: PeerAddress? =
      switch data.count {
      case 6: PeerAddress.parseCompact(data).first
      case 18: PeerAddress.parseCompact6(data).first
      default: nil
      }
    guard let found, found.isValidPeer else { return nil }
    return found
  }

  /// Where an answer says its asker was seen from (BEP 42's `ip`): an address and a port, compact.
  static func address(_ data: Data) -> PeerAddress? {
    switch data.count {
    case 6: PeerAddress.parseCompact(data).first
    case 18: PeerAddress.parseCompact6(data).first
    default: nil
    }
  }

  // MARK: Writing

  /// A question. A read-only node says so in every one (BEP 43), so that nobody puts it into a routing table.
  static func query(transaction: Data, method: String, arguments: [Data: BencodeValue], id: Data, readOnly: Bool, version: Data?) -> Data {
    var arguments = arguments
    arguments[key("id")] = .bytes(id)
    var message: [Data: BencodeValue] = [
      key("t"): .bytes(transaction), key("y"): "q", key("q"): .string(method), key("a"): .dictionary(arguments),
    ]
    if readOnly { message[key("ro")] = 1 }
    if let version { message[key("v")] = .bytes(version) }
    return Bencode.encode(.dictionary(message))
  }

  /// An answer. It tells the asker where it was seen from (BEP 42), which is how nodes learn their outside address.
  static func response(transaction: Data, _ reply: [Data: BencodeValue], to address: PeerAddress, version: Data?) -> Data {
    var message: [Data: BencodeValue] = [key("t"): .bytes(transaction), key("y"): "r", key("r"): .dictionary(reply)]
    if let compact = address.compact { message[key("ip")] = .bytes(compact) }
    if let version { message[key("v")] = .bytes(version) }
    return Bencode.encode(.dictionary(message))
  }

  static func error(transaction: Data, code: Int, _ text: String) -> Data {
    Bencode.encode(["t": .bytes(transaction), "y": "e", "e": [.int(code), .string(text)]])
  }
}

/// One message of the DHT, as it arrived and was checked.
struct KRPCMessage: Sendable {
  enum Body: Sendable {
    case query(KRPCQuery)
    case response(KRPCResponse)
    /// An error, with its code. Nodes that check IDs (BEP 42) answer one that doesn't fit with one.
    case error(code: Int)
  }

  var transaction: Data
  var body: Body
  /// The sender only asks and answers no one (BEP 43): it doesn't belong in a routing table.
  var isReadOnly: Bool
  /// Where the sender of an answer saw this node (BEP 42).
  var seenAt: PeerAddress?

  /// The message in `data`, or nil if it isn't one.
  static func parse(_ data: Data) -> KRPCMessage? {
    guard data.count >= 2, data.count <= KRPC.largest, let value = try? Bencode.decode(data, limits: .message), value.dictionary != nil,
      let transaction = value["t"]?.data, (1...32).contains(transaction.count), let kind = value["y"]?.data, kind.count == 1
    else { return nil }
    let body: Body
    switch kind[kind.startIndex] {
    case UInt8(ascii: "q"):
      guard let query = KRPCQuery(value) else { return nil }
      body = .query(query)
    case UInt8(ascii: "r"):
      guard let reply = value["r"], let response = KRPCResponse(reply) else { return nil }
      body = .response(response)
    case UInt8(ascii: "e"):
      body = .error(code: value["e"]?[0]?.int ?? 0)
    default:
      return nil
    }
    return KRPCMessage(transaction: transaction, body: body, isReadOnly: value["ro"]?.integer == 1, seenAt: value["ip"]?.data.flatMap(KRPC.address))
  }
}

/// A question from another node.
struct KRPCQuery: Sendable, Equatable {
  enum Method: Sendable, Equatable {
    case ping, findNode, getPeers, announcePeer
    /// Anything else, such as BEP 44's `get`, which this node doesn't know.
    case other(String)
  }

  var method: Method
  var id: Data
  /// What `find_node` looks for.
  var target: Data?
  /// The torrent of `get_peers` and `announce_peer`.
  var infoHash: Data?
  /// BEP 32: which kinds of address the asker wants nodes of. Nil: the kind the question came over.
  var want: Set<AddressFamily>?
  var token: Data?
  var port: Int?
  var impliedPort = false
  /// BEP 33: the announcing peer is a seed.
  var isSeed = false
  /// BEP 33: peers that aren't seeds, if there's a choice, and the bloom filters of what's kept.
  var noSeed = false
  var scrape = false

  init?(_ message: BencodeValue) {
    guard let name = message["q"]?.data, (1...32).contains(name.count), let arguments = message["a"], arguments.dictionary != nil,
      let id = arguments["id"]?.data, id.count == 20
    else { return nil }
    switch String(decoding: name, as: UTF8.self) {
    case "ping": method = .ping
    case "find_node": method = .findNode
    case "get_peers": method = .getPeers
    case "announce_peer": method = .announcePeer
    case let other: method = .other(other)
    }
    self.id = id
    target = arguments["target"]?.data.flatMap { $0.count == 20 ? $0 : nil }
    infoHash = arguments["info_hash"]?.data.flatMap { $0.count == 20 ? $0 : nil }
    if let list = arguments["want"]?.list {
      var families = Set<AddressFamily>()
      // Other words may come in it later, and are ignored (BEP 32).
      for item in list.prefix(8) {
        if item.data == KRPC.key("n4") {
          families.insert(.ipv4)
        } else if item.data == KRPC.key("n6") {
          families.insert(.ipv6)
        }
      }
      want = families.isEmpty ? nil : families
    }
    token = arguments["token"]?.data.flatMap { (1...64).contains($0.count) ? $0 : nil }
    port = arguments["port"]?.int.flatMap { (1...65535).contains($0) ? $0 : nil }
    impliedPort = arguments["implied_port"]?.integer == 1
    isSeed = arguments["seed"]?.integer == 1
    noSeed = arguments["noseed"]?.integer == 1
    scrape = arguments["scrape"]?.integer == 1
  }
}

/// An answer to one of this node's questions.
struct KRPCResponse: Sendable {
  var id: Data
  var nodes: [DHTContact]
  var nodes6: [DHTContact]
  var values: [PeerAddress]
  var token: Data?
  /// BEP 33: the seeds and the other peers that the node keeps for the torrent.
  var seeds: BloomFilter?
  var downloaders: BloomFilter?

  init?(_ reply: BencodeValue) {
    guard reply.dictionary != nil, let id = reply["id"]?.data, id.count == 20 else { return nil }
    self.id = id
    nodes = KRPC.contacts(reply["nodes"]?.data, family: .ipv4)
    nodes6 = KRPC.contacts(reply["nodes6"]?.data, family: .ipv6)
    values = (reply["values"]?.list ?? []).prefix(KRPC.valueLimit).compactMap { $0.data.flatMap(KRPC.peer) }
    token = reply["token"]?.data.flatMap { (1...64).contains($0.count) ? $0 : nil }
    seeds = reply["BFsd"]?.data.flatMap(BloomFilter.init(bits:))
    downloaders = reply["BFpe"]?.data.flatMap(BloomFilter.init(bits:))
  }

  /// The nodes of one kind of address.
  func contacts(_ family: AddressFamily) -> [DHTContact] { family == .ipv4 ? nodes : nodes6 }
}
