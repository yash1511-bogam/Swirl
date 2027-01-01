import Foundation

/// The parts of DNS messages (RFC 1035) that a server needs to answer for its one service in the home network with Multicast
/// DNS (RFC 6762) and DNS-SD (RFC 6763), as Swirl Server does on Linux (`ServiceAnnouncer`). Everyone in the network can send
/// these, so reading is strict and has limits: 9,000 bytes, 256 records, names of at most 255 bytes, compression only backwards
/// and at most 32 jumps, and nothing before or after a value that doesn't belong to it.
enum DNS {
  static let maximumPacket = 9_000
  /// What this side sends stays within the same 9,000 bytes with its IPv6 and UDP headers (RFC 6762, section 17).
  static let maximumSent = maximumPacket - 48
  static let maximumRecords = 256

  enum Kind {
    static let a: UInt16 = 1
    static let pointer: UInt16 = 12
    static let text: UInt16 = 16
    static let aaaa: UInt16 = 28
    static let service: UInt16 = 33
    static let any: UInt16 = 255
  }

  static let internet: UInt16 = 1

  enum ParseError: Error, Equatable {
    case size, truncated, pointer, name, label, records, value, trailing
  }

  /// A name, compared as DNS does: ASCII letters in any case are the same.
  struct Name: Hashable, CustomStringConvertible {
    let labels: [[UInt8]]

    init(labels: [[UInt8]]) { self.labels = labels }

    /// From dotted text, whose labels may have any characters but dots, as service instances do.
    init(_ text: String) { labels = text.split(separator: ".", omittingEmptySubsequences: true).map { Array($0.utf8) } }

    init(_ first: String, _ rest: Name) { labels = [Array(first.utf8)] + rest.labels }

    var folded: [[UInt8]] { labels.map { $0.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 } } }

    static func == (lhs: Name, rhs: Name) -> Bool { lhs.folded == rhs.folded }
    func hash(into hasher: inout Hasher) { hasher.combine(folded) }

    var description: String { labels.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ".") }

    /// The bytes it takes without compression.
    var wireLength: Int { labels.reduce(1) { $0 + 1 + $1.count } }
  }

  struct Question: Equatable {
    var name: Name
    var type: UInt16
    /// The top bit of the class in a query: whoever asks would like the answer sent to it alone.
    var wantsUnicast: Bool = false
    var recordClass: UInt16 = DNS.internet
  }

  enum Value: Equatable {
    case pointer(Name)
    case service(priority: UInt16, weight: UInt16, port: UInt16, target: Name)
    case text([[UInt8]])
    case address([UInt8])
    case other([UInt8])
  }

  struct Record: Equatable {
    var name: Name
    var type: UInt16
    var recordClass: UInt16 = DNS.internet
    /// The top bit of the class in an answer: this record replaces whatever was known of its name and type.
    var flushesCache = false
    var ttl: UInt32
    var value: Value
  }

  struct Message: Equatable {
    var id: UInt16 = 0
    var isResponse = false
    /// The TC bit: in a query, more known answers follow; in a plain resolver's answer, some didn't fit (RFC 6762, section 18.5).
    var isTruncated = false
    var questions: [Question] = []
    var answers: [Record] = []
    var authorities: [Record] = []
    var additionals: [Record] = []

    var records: [Record] { answers + authorities + additionals }
  }

  // MARK: Reading

  static func parse(_ bytes: [UInt8]) throws -> Message {
    guard bytes.count >= 12, bytes.count <= maximumPacket else { throw ParseError.size }
    var reader = Reader(bytes: bytes)
    var message = Message()
    message.id = try reader.u16()
    let flags = try reader.u16()
    message.isResponse = flags & 0x8000 != 0
    message.isTruncated = flags & 0x0200 != 0
    // Only standard queries and answers; anything else is no one's business here.
    guard (flags >> 11) & 0xF == 0 else { throw ParseError.value }
    let counts = [try reader.u16(), try reader.u16(), try reader.u16(), try reader.u16()].map(Int.init)
    guard counts.reduce(0, +) <= maximumRecords else { throw ParseError.records }
    for _ in 0..<counts[0] {
      let name = try reader.name()
      let type = try reader.u16(), recordClass = try reader.u16()
      message.questions.append(Question(name: name, type: type, wantsUnicast: recordClass & 0x8000 != 0, recordClass: recordClass & 0x7FFF))
    }
    message.answers = try (0..<counts[1]).map { _ in try reader.record() }
    message.authorities = try (0..<counts[2]).map { _ in try reader.record() }
    message.additionals = try (0..<counts[3]).map { _ in try reader.record() }
    guard reader.offset == bytes.count else { throw ParseError.trailing }
    return message
  }

  private struct Reader {
    let bytes: [UInt8]
    var offset = 0

    mutating func u8() throws -> UInt8 {
      guard offset < bytes.count else { throw ParseError.truncated }
      defer { offset += 1 }
      return bytes[offset]
    }

    mutating func u16() throws -> UInt16 { UInt16(try u8()) << 8 | UInt16(try u8()) }

    mutating func u32() throws -> UInt32 { UInt32(try u16()) << 16 | UInt32(try u16()) }

    mutating func take(_ count: Int) throws -> [UInt8] {
      guard count >= 0, count <= bytes.count - offset else { throw ParseError.truncated }
      defer { offset += count }
      return Array(bytes[offset..<offset + count])
    }

    /// A name at the reader's place, which moves past it: labels, or a pointer to an earlier name, never forwards or to itself.
    mutating func name() throws -> Name {
      var labels: [[UInt8]] = []
      var length = 1
      var position = offset
      var jumps = 0
      var end: Int?
      // A pointer has to point before every label of this name that was read so far.
      var lowest = offset
      while true {
        guard position < bytes.count else { throw ParseError.truncated }
        let size = Int(bytes[position])
        switch size & 0xC0 {
        case 0x00:
          if size == 0 {
            offset = end ?? position + 1
            return Name(labels: labels)
          }
          guard position + 1 + size <= bytes.count else { throw ParseError.truncated }
          length += 1 + size
          guard length <= 255, labels.count < 128 else { throw ParseError.name }
          labels.append(Array(bytes[position + 1..<position + 1 + size]))
          position += 1 + size
        case 0xC0:
          guard position + 1 < bytes.count else { throw ParseError.truncated }
          let target = (size & 0x3F) << 8 | Int(bytes[position + 1])
          jumps += 1
          guard target < lowest, jumps <= 32 else { throw ParseError.pointer }
          if end == nil { end = position + 2 }
          lowest = target
          position = target
        default:
          // 0x40 and 0x80 are extended labels, which mDNS doesn't use.
          throw ParseError.label
        }
      }
    }

    mutating func record() throws -> Record {
      let name = try self.name()
      let type = try u16(), recordClass = try u16(), ttl = try u32()
      let length = Int(try u16())
      guard length <= bytes.count - offset else { throw ParseError.truncated }
      let end = offset + length
      let value: Value
      switch type {
      case Kind.pointer:
        value = .pointer(try self.name())
      case Kind.service:
        let priority = try u16(), weight = try u16(), port = try u16()
        value = .service(priority: priority, weight: weight, port: port, target: try self.name())
      case Kind.text:
        var strings: [[UInt8]] = []
        while offset < end {
          let count = Int(try u8())
          guard count <= end - offset else { throw ParseError.value }
          strings.append(try take(count))
        }
        value = .text(strings)
      case Kind.a, Kind.aaaa:
        guard length == (type == Kind.a ? 4 : 16) else { throw ParseError.value }
        value = .address(try take(length))
      default:
        value = .other(try take(length))
      }
      // A value is exactly as long as its record says.
      guard offset == end else { throw ParseError.value }
      return Record(name: name, type: type, recordClass: recordClass & 0x7FFF, flushesCache: recordClass & 0x8000 != 0, ttl: ttl, value: value)
    }
  }

  // MARK: Writing

  static func encode(_ message: Message) -> [UInt8] {
    var writer = Writer()
    writer.u16(message.id)
    writer.u16((message.isResponse ? 0x8400 : 0) | (message.isTruncated ? 0x0200 : 0))
    for count in [message.questions.count, message.answers.count, message.authorities.count, message.additionals.count] { writer.u16(UInt16(count)) }
    for question in message.questions {
      writer.name(question.name)
      writer.u16(question.type)
      writer.u16(question.recordClass | (question.wantsUnicast ? 0x8000 : 0))
    }
    for record in message.records { writer.record(record) }
    return writer.bytes
  }

  private struct Writer {
    var bytes: [UInt8] = []
    /// Where each name that was written begins, by its folded labels, for compression.
    var names: [[[UInt8]]: Int] = [:]

    mutating func u16(_ value: UInt16) { bytes += [UInt8(value >> 8), UInt8(value & 0xFF)] }
    mutating func u32(_ value: UInt32) {
      u16(UInt16(value >> 16))
      u16(UInt16(value & 0xFFFF))
    }

    mutating func name(_ name: Name) {
      let folded = name.folded
      for index in name.labels.indices {
        let rest = Array(folded[index...])
        if let earlier = names[rest] {
          u16(0xC000 | UInt16(earlier))
          return
        }
        if bytes.count < 0x3FFF { names[rest] = bytes.count }
        let label = name.labels[index].prefix(63)
        bytes.append(UInt8(label.count))
        bytes += label
      }
      bytes.append(0)
    }

    mutating func record(_ record: Record) {
      name(record.name)
      u16(record.type)
      u16(record.recordClass | (record.flushesCache ? 0x8000 : 0))
      u32(record.ttl)
      let lengthAt = bytes.count
      u16(0)
      let start = bytes.count
      switch record.value {
      case .pointer(let target): name(target)
      case .service(let priority, let weight, let port, let target):
        u16(priority)
        u16(weight)
        u16(port)
        name(target)
      case .text(let strings):
        // An empty TXT record still has one empty string (RFC 6763, 6.1).
        for string in strings.isEmpty ? [[]] : strings {
          bytes.append(UInt8(min(string.count, 255)))
          bytes += string.prefix(255)
        }
      case .address(let address): bytes += address
      case .other(let data): bytes += data
      }
      let length = bytes.count - start
      bytes[lengthAt] = UInt8(length >> 8)
      bytes[lengthAt + 1] = UInt8(length & 0xFF)
    }
  }
}

/// One service in the home network, and how its records answer what others ask (RFC 6762, RFC 6763): the service type points to
/// the instance, the instance has the port, the host and a TXT record, and the host has the addresses of the network that asked.
struct MulticastService: Equatable {
  static let port: UInt16 = 5353
  static let local = DNS.Name("local")
  static let enumeration = DNS.Name("_services._dns-sd._udp.local")
  /// Records with a host name live two minutes, the others 75 (RFC 6762, section 10).
  static let hostTTL: UInt32 = 120
  static let otherTTL: UInt32 = 4_500
  /// A plain resolver's answer is a conventional one, which fits in 512 bytes (RFC 1035, section 4.2.1).
  static let legacyLimit = 512

  /// Such as "Swirl Server", which people see: any characters, at most 63 bytes.
  var instance: String
  /// Such as "swirl-1a2b3c4d": letters, digits and hyphens, in `.local`.
  var host: String
  var port: UInt16
  var text: [(String, String)]

  static func == (lhs: MulticastService, rhs: MulticastService) -> Bool {
    lhs.instance == rhs.instance && lhs.host == rhs.host && lhs.port == rhs.port && lhs.text.map { $0.0 + "=" + $0.1 } == rhs.text.map { $0.0 + "=" + $0.1 }
  }

  var serviceType: DNS.Name { DNS.Name(RemoteProtocol.serviceType + ".local") }
  var instanceName: DNS.Name { DNS.Name(labels: [Array(instance.utf8)] + serviceType.labels) }
  var hostName: DNS.Name { DNS.Name(labels: [Array(host.utf8)] + Self.local.labels) }

  // MARK: Records

  func pointer(ttl: UInt32 = otherTTL) -> DNS.Record {
    DNS.Record(name: serviceType, type: DNS.Kind.pointer, ttl: ttl, value: .pointer(instanceName))
  }

  func enumerationPointer(ttl: UInt32 = otherTTL) -> DNS.Record {
    DNS.Record(name: Self.enumeration, type: DNS.Kind.pointer, ttl: ttl, value: .pointer(serviceType))
  }

  func service(ttl: UInt32 = hostTTL, flush: Bool = true) -> DNS.Record {
    DNS.Record(name: instanceName, type: DNS.Kind.service, flushesCache: flush, ttl: ttl, value: .service(priority: 0, weight: 0, port: port, target: hostName))
  }

  func textRecord(ttl: UInt32 = otherTTL, flush: Bool = true) -> DNS.Record {
    DNS.Record(name: instanceName, type: DNS.Kind.text, flushesCache: flush, ttl: ttl, value: .text(text.map { Array(($0.0 + "=" + $0.1).utf8) }))
  }

  func addressRecords(_ addresses: [[UInt8]], ttl: UInt32 = hostTTL, flush: Bool = true) -> [DNS.Record] {
    addresses.filter { $0.count == 4 || $0.count == 16 }.map {
      DNS.Record(name: hostName, type: $0.count == 4 ? DNS.Kind.a : DNS.Kind.aaaa, flushesCache: flush, ttl: ttl, value: .address($0))
    }
  }

  /// Everything, as it's announced, or with no time left to live, as it's said goodbye to.
  func announcement(_ addresses: [[UInt8]], goodbye: Bool = false) -> DNS.Message {
    var message = DNS.Message(isResponse: true)
    message.answers = [pointer(), enumerationPointer(), service(), textRecord()] + addressRecords(addresses)
    if goodbye { message.answers = message.answers.map { record in with(record) { $0.ttl = 0 } } }
    return message
  }

  /// Asks whether anyone else has these names, with what this side would answer (RFC 6762, section 8.1).
  func probe(_ addresses: [[UInt8]], first: Bool) -> DNS.Message {
    var message = DNS.Message()
    message.questions = [
      DNS.Question(name: instanceName, type: DNS.Kind.any, wantsUnicast: first), DNS.Question(name: hostName, type: DNS.Kind.any, wantsUnicast: first),
    ]
    message.authorities = [service(flush: false), textRecord(flush: false)] + addressRecords(addresses, flush: false)
    return message
  }

  enum Delivery: Equatable {
    /// To the group, on the interface that asked.
    case multicast
    /// To whoever asked, at the port it asked from.
    case unicast
  }

  /// The answer to a query from the home network, or nil when none of it is about this service. It's never larger than what
  /// may be sent, whatever the query (`fitted`).
  /// - Parameters:
  ///   - addresses: The addresses of the interface the query came in on, which are the only ones that work for whoever asked.
  ///   - sourcePort: A port other than 5353 is a plain DNS resolver asking (RFC 6762, section 6.7), which gets a plain answer.
  func answer(_ query: DNS.Message, addresses: [[UInt8]], sourcePort: UInt16) -> (message: DNS.Message, delivery: Delivery)? {
    guard !query.isResponse, !query.questions.isEmpty else { return nil }
    let isLegacy = sourcePort != Self.port
    var answers: [DNS.Record] = []
    var additionals: [DNS.Record] = []
    var unicastOnly = true
    func add(_ records: [DNS.Record], to list: inout [DNS.Record]) {
      for record in records where !list.contains(record) { list.append(record) }
    }
    for question in query.questions where question.recordClass == DNS.internet || question.recordClass == DNS.Kind.any {
      let type = question.type, isAny = type == DNS.Kind.any
      var found: [DNS.Record] = []
      if question.name == serviceType, isAny || type == DNS.Kind.pointer {
        found = [pointer()]
        add([service(), textRecord()] + addressRecords(addresses), to: &additionals)
      } else if question.name == Self.enumeration, isAny || type == DNS.Kind.pointer {
        found = [enumerationPointer()]
      } else if question.name == instanceName {
        if isAny || type == DNS.Kind.service {
          found.append(service())
          add(addressRecords(addresses), to: &additionals)
        }
        if isAny || type == DNS.Kind.text { found.append(textRecord()) }
      } else if question.name == hostName {
        found = addressRecords(addresses).filter { isAny || $0.type == type }
      }
      guard !found.isEmpty else { continue }
      if !question.wantsUnicast { unicastOnly = false }
      add(found, to: &answers)
    }
    // What the asker knows already, for at least half of its time, isn't said again (RFC 6762, section 7.1).
    answers.removeAll { record in query.answers.contains { Self.isSame($0, record) && $0.ttl >= record.ttl / 2 } }
    guard !answers.isEmpty else { return nil }
    additionals.removeAll { record in answers.contains(record) || query.answers.contains { Self.isSame($0, record) } }
    var message = DNS.Message(isResponse: true, answers: answers, additionals: additionals)
    if isLegacy {
      // Every question comes back in its answer. Questions that take more room than such an answer has only come from a
      // stranger, and get none: written again, names that point into each other can take many times the room they took.
      guard query.questions.reduce(12, { $0 + $1.name.wireLength + 4 }) <= Self.legacyLimit else { return nil }
      // A plain resolver needs its question back, its id, short lifetimes and no cache-flush bits.
      message.id = query.id
      message.questions = query.questions.map { with($0) { $0.wantsUnicast = false } }
      message.answers = message.answers.map { record in with(record) { $0.ttl = min($0.ttl, 10); $0.flushesCache = false } }
      message.additionals = message.additionals.map { record in with(record) { $0.ttl = min($0.ttl, 10); $0.flushesCache = false } }
      guard let fitted = Self.fitted(message, into: Self.legacyLimit, marksTruncation: true) else { return nil }
      return (fitted, .unicast)
    }
    guard let fitted = Self.fitted(message, into: DNS.maximumSent, marksTruncation: false) else { return nil }
    return (fitted, unicastOnly ? .unicast : .multicast)
  }

  /// As many of an answer's records as fit in `limit` bytes, or nil when not even its questions and one answer do. Additional
  /// records go first, which the asker can do without, then answers from the end (RFC 6762, section 17). One with the
  /// cache-flush bit takes the others of its name and type along, which devices would forget otherwise (section 10.2), and a
  /// plain resolver learns from the TC bit that answers were left out (RFC 2181, section 9).
  static func fitted(_ message: DNS.Message, into limit: Int, marksTruncation: Bool) -> DNS.Message? {
    var message = message
    while DNS.encode(message).count > limit {
      let isAdditional = !message.additionals.isEmpty
      var records = isAdditional ? message.additionals : message.answers
      guard let last = records.popLast() else { return nil }
      if last.flushesCache { records.removeAll { $0.name == last.name && $0.type == last.type } }
      if isAdditional {
        message.additionals = records
      } else {
        guard !records.isEmpty else { return nil }
        message.answers = records
        message.isTruncated = marksTruncation
      }
    }
    return message
  }

  /// Whether this side has to give up its instance name: someone else answers for it with other values, or, while this side
  /// still probes, probes for it with values that come later (RFC 6762, sections 8.2 and 9). The host name has the key's
  /// fingerprint in it, and its addresses are left out: a computer that's on the network twice hears its own on the other
  /// interface.
  func conflicts(with message: DNS.Message, isProbing: Bool) -> Bool {
    let ours = [service(), textRecord()]
    func isOurs(_ record: DNS.Record) -> Bool { ours.contains { Self.isSame($0, record) } }
    if message.isResponse {
      return (message.answers + message.additionals).contains { record in
        record.name == instanceName && (record.type == DNS.Kind.service || record.type == DNS.Kind.text) && record.ttl > 0 && !isOurs(record)
      }
    }
    guard isProbing else { return false }
    return message.authorities.contains { record in
      guard record.name == instanceName, record.type == DNS.Kind.service, !isOurs(record) else { return false }
      return Self.order(record.value).lexicographicallyPrecedes(Self.order(service().value)) == false
    }
  }

  /// A service record's value as probes compare it: its numbers, then its target without compression, in small letters.
  static func order(_ value: DNS.Value) -> [UInt8] {
    guard case .service(let priority, let weight, let port, let target) = value else { return [] }
    var bytes: [UInt8] = []
    for number in [priority, weight, port] { bytes += [UInt8(number >> 8), UInt8(number & 0xFF)] }
    for label in target.folded { bytes += [UInt8(label.count)] + label }
    return bytes + [0]
  }

  /// The same record, whatever its lifetime and cache-flush bit.
  static func isSame(_ one: DNS.Record, _ other: DNS.Record) -> Bool {
    one.name == other.name && one.type == other.type && one.recordClass == other.recordClass && one.value == other.value
  }

  /// The names of this service's try after a conflict: "Swirl Server (2)", and its host name with "-2".
  func renamed(attempt: Int) -> MulticastService {
    var next = self
    let suffix = " (\(attempt))"
    next.instance = Self.label(instance, room: 63 - suffix.utf8.count) + suffix
    next.host = host + "-\(attempt)"
    return next
  }

  /// What people see of a server's name as a label, or Swirl's own name for one that has nothing left.
  static func instance(_ name: String) -> String {
    let cleaned = label(name)
    return cleaned.isEmpty ? "Swirl Server" : cleaned
  }

  /// At most `room` bytes, cut between characters, and without dots, which would make two labels of it.
  static func label(_ text: String, room: Int = 63) -> String {
    var result = ""
    for character in text.replacing(".", with: " ") where (result + String(character)).utf8.count <= room { result.append(character) }
    return result.trimmingCharacters(in: .whitespaces)
  }
}

/// A copy with a change.
private func with<Value>(_ value: Value, _ change: (inout Value) -> Void) -> Value {
  var copy = value
  change(&copy)
  return copy
}
