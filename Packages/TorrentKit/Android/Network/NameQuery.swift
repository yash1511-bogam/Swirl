/// A question to a name server about one name, and what its answer says. Linux needs it for lookups that may only go through
/// one interface (`LinuxNameLookup`), because the system's own lookup can't be bound to one. Answers come from strangers: every
/// length is checked before it's read, a name may point back only a few times, and only the answer to the question asked counts.
///
/// It has nothing of Linux in it, so the engine's tests on a Mac check it too (`Tests/NetworkRouteTests/LinuxNameQuery.swift`
/// is a link to this file).
struct NameQuery: Sendable {
  enum Kind: UInt16, Sendable { case ipv4 = 1, ipv6 = 28 }

  enum Answer: Sendable, Equatable {
    /// 4 or 16 bytes each, and possibly none: then the name has no address of that kind.
    case addresses([[UInt8]])
    case noSuchName
    /// The server couldn't or wouldn't say.
    case failed
  }

  /// One datagram that no router has to cut into pieces, as name servers agree to send.
  static let payloadSize: UInt16 = 1232
  /// More than any real answer about one name.
  static let answerLimit = 65_535, recordLimit = 64

  let id: UInt16
  /// In lower case, without a dot at the end.
  let name: String
  let kind: Kind

  /// Nil for a name that can't be asked.
  init?(id: UInt16, name: String, kind: Kind) {
    guard let name = Self.normalized(name) else { return nil }
    self.id = id
    self.name = name
    self.kind = kind
  }

  /// The name in lower case without a dot at the end, if it's one that can be asked: labels of 1 to 63 bytes, at most 253 in all.
  static func normalized(_ name: String) -> String? {
    var text = name.lowercased()
    if text.hasSuffix(".") { text.removeLast() }
    guard !text.isEmpty, text.utf8.count <= 253, text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ (1...63).contains($0.utf8.count) })
    else { return nil }
    return text
  }

  /// The question as it's sent: recursion wanted, and EDNS, so that an answer may be as long as `payloadSize`.
  var message: [UInt8] {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(name.utf8.count + 30)
    Self.append(id, to: &bytes)
    // Recursion desired; one question and one additional record.
    bytes += [0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 1]
    for label in name.split(separator: ".") {
      bytes.append(UInt8(label.utf8.count))
      bytes += label.utf8
    }
    bytes.append(0)
    Self.append(kind.rawValue, to: &bytes)
    bytes += [0, 1]
    // OPT: the root's name, type 41, the size it takes, no flags and no data.
    bytes += [0, 0, 41]
    Self.append(Self.payloadSize, to: &bytes)
    bytes += [0, 0, 0, 0, 0, 0]
    return bytes
  }

  /// What an answer says. Nil when it isn't the answer to this question, which anyone on the way could send instead.
  func read(_ answer: [UInt8]) -> Answer? {
    guard answer.count <= Self.answerLimit else { return nil }
    var reader = Reader(bytes: answer)
    // An answer (QR), to a standard query, with this question and no other.
    guard reader.uint16() == id, let flags = reader.uint16(), flags & 0x8000 != 0, flags & 0x7800 == 0, reader.uint16() == 1,
      let count = reader.uint16(), reader.skip(4), reader.name() == name, reader.uint16() == kind.rawValue, reader.uint16() == 1
    else { return nil }
    switch flags & 0x000F {
    case 0: break
    case 3: return .noSuchName
    default: return .failed
    }
    // The name asked for, and those it stands for.
    var names: Set<String> = [name]
    var found: [[UInt8]] = []
    for _ in 0..<min(Int(count), Self.recordLimit) {
      guard let owner = reader.name(), let type = reader.uint16(), let recordClass = reader.uint16(), reader.skip(4), let length = reader.uint16()
      else { break }
      let start = reader.position
      guard let data = reader.take(Int(length)) else { break }
      guard recordClass == 1, names.contains(owner) else { continue }
      if type == 5 {
        // A CNAME's name may point back into the answer, so it's read there.
        if let target = Reader.name(in: answer, at: start)?.text { names.insert(target) }
      } else if type == kind.rawValue, data.count == (kind == .ipv4 ? 4 : 16), !found.contains(data) {
        found.append(data)
      }
    }
    return .addresses(found)
  }

  private static func append(_ value: UInt16, to bytes: inout [UInt8]) { bytes += [UInt8(value >> 8), UInt8(value & 0xFF)] }

  private struct Reader {
    let bytes: [UInt8]
    var position = 0

    mutating func uint16() -> UInt16? {
      guard position + 2 <= bytes.count else { return nil }
      defer { position += 2 }
      return UInt16(bytes[position]) << 8 | UInt16(bytes[position + 1])
    }

    mutating func skip(_ count: Int) -> Bool {
      guard position + count <= bytes.count else { return false }
      position += count
      return true
    }

    mutating func take(_ count: Int) -> [UInt8]? {
      guard position + count <= bytes.count else { return nil }
      defer { position += count }
      return Array(bytes[position..<position + count])
    }

    /// The name at the position, which then moves past it.
    mutating func name() -> String? {
      guard let (text, end) = Self.name(in: bytes, at: position) else { return nil }
      position = end
      return text
    }

    /// A name and where what follows it starts. A pointer may only point back, at most 16 times, so that none goes round for
    /// ever, and a name has at most 255 bytes. A label with a dot in it would read as two, so it makes the name unreadable.
    static func name(in bytes: [UInt8], at start: Int) -> (text: String, end: Int)? {
      var labels: [String] = [], offset = start, end: Int?, jumps = 0, length = 0
      while offset < bytes.count {
        let count = Int(bytes[offset])
        switch count & 0xC0 {
        case 0 where count == 0:
          return (labels.joined(separator: "."), end ?? offset + 1)
        case 0:
          length += count + 1
          guard offset + 1 + count <= bytes.count, length <= 255 else { return nil }
          let label = bytes[(offset + 1)..<(offset + 1 + count)]
          guard !label.contains(0x2E) else { return nil }
          labels.append(String(decoding: label, as: UTF8.self).lowercased())
          offset += 1 + count
        case 0xC0:
          guard offset + 1 < bytes.count else { return nil }
          let target = (count & 0x3F) << 8 | Int(bytes[offset + 1])
          jumps += 1
          guard target < offset, jumps <= 16 else { return nil }
          if end == nil { end = offset + 2 }
          offset = target
        default:
          return nil
        }
      }
      return nil
    }
  }
}

extension NameQuery {
  /// The name servers that a resolv.conf names, in its order, as text.
  static func nameServers(in text: String) -> [String] {
    text.split(whereSeparator: \.isNewline).prefix(1_000).compactMap { line in
      let fields = line.prefix { $0 != "#" && $0 != ";" }.split { $0 == " " || $0 == "\t" }
      return fields.count >= 2 && fields[0] == "nameserver" ? String(fields[1]) : nil
    }
  }

  /// The addresses that a hosts file gives a name, as text, in its order.
  static func hostsAddresses(of name: String, in text: String) -> [String] {
    guard let name = normalized(name) else { return [] }
    return text.split(whereSeparator: \.isNewline).prefix(10_000).compactMap { line in
      let fields = line.prefix { $0 != "#" }.split { $0 == " " || $0 == "\t" }
      guard fields.count >= 2, fields.dropFirst().contains(where: { normalized(String($0)) == name }) else { return nil }
      return String(fields[0])
    }
  }
}
