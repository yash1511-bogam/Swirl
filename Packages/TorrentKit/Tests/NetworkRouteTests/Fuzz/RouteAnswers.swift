import Foundation
@testable import NetworkRoute

extension RouteFuzz {
  // MARK: STUN

  /// A STUN server's answer to a Binding request (RFC 8489), which anyone who can send a datagram can send instead. It's
  /// only taken with the request's number, the address it names has a kind's length, and an answer written with that
  /// address reads the same. The first byte says whether the input's own number counts as the request's.
  static func stun(_ input: Data) throws {
    guard let setup = input.first else { return }
    let answer = Data(input.dropFirst())
    let id = setup & 1 == 1 && answer.count >= 20 ? [UInt8](answer[answer.startIndex + 8..<answer.startIndex + 20]) : stunID
    guard let (address, port) = STUN.mappedAddress(in: answer, id: id) else { return }
    guard answer.count >= 20, [UInt8](answer[answer.startIndex + 8..<answer.startIndex + 20]) == id else {
      throw Violation("an answer to another request was taken")
    }
    guard address.bytes.count == 4 || address.bytes.count == 16 else { throw Violation("an address of \(address.bytes.count) bytes was taken") }
    for xor in [true, false] {
      let written = stunAnswer(address.bytes, port: port, id: id, xor: xor)
      guard let again = STUN.mappedAddress(in: written, id: id), again.address == address, again.port == port else {
        throw Violation("\(address) port \(port) doesn't read the same once written")
      }
    }
  }

  private static let stunID: [UInt8] = Array(0..<12)

  /// A Binding success answer with one address, as RFC 8489 writes it.
  static func stunAnswer(_ address: [UInt8], port: UInt16, id: [UInt8], xor: Bool) -> Data {
    let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
    var value: [UInt8] = [0, address.count == 4 ? 1 : 2]
    let shown = xor ? port ^ 0x2112 : port
    value += [UInt8(shown >> 8), UInt8(shown & 0xFF)]
    value += xor ? zip(address, cookie + id).map { $0 ^ $1 } : address
    let attribute: [UInt8] = [0, xor ? 0x20 : 0x01, 0, UInt8(value.count)] + value
    return Data([0x01, 0x01, 0, UInt8(attribute.count)] + cookie + id + attribute)
  }

  static var stunSeeds: [Data] {
    var padded = stunAnswer([198, 51, 100, 7], port: 54_321, id: stunID, xor: false)
    // An attribute nobody knows, of three bytes and its padding, comes first.
    padded.replaceSubrange(3..<4, with: [UInt8(padded.count - 20 + 8)])
    padded.insert(contentsOf: [0x80, 0x22, 0, 3, 0x41, 0x42, 0x43, 0], at: 20)
    return [
      Data([0]) + stunAnswer([203, 0, 113, 5], port: 6_881, id: stunID, xor: true),
      Data([0]) + stunAnswer([0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 11) + [1], port: 443, id: stunID, xor: true),
      Data([0]) + padded,
      Data([1]) + stunAnswer([10, 0, 0, 1], port: 1, id: [UInt8](repeating: 0xEE, count: 12), xor: false),
      Data([0, 0x01, 0x01, 0x00, 0x08, 0x21, 0x12, 0xA4, 0x42]) + Data(stunID) + Data([0, 0x20, 0x00, 0x08, 0, 1, 0, 0]),
    ]
  }

  // MARK: Name servers

  /// A name server's answer to the question that Linux asks itself when a lookup has to stay on one interface
  /// (`Android/Network/NameQuery.swift`). The first bytes make the question; then either the whole answer as the input has
  /// it, or the question's own header and question with the input's flags, counts and records after them. Whatever comes,
  /// only an answer to this question counts, an address has its kind's length and came in the answer, none comes twice,
  /// and no more than a few are taken. The same bytes as text are a resolv.conf and a hosts file.
  static func nameAnswer(_ input: Data) throws {
    var bytes = [UInt8](input)[...]
    func take(_ count: Int) -> [UInt8] {
      let part = Array(bytes.prefix(count))
      bytes = bytes.dropFirst(part.count)
      return part + [UInt8](repeating: 0, count: count - part.count)
    }
    let setup = take(3)
    let nameLength = Int(take(1)[0])
    let name = String(decoding: take(nameLength), as: UTF8.self)
    let id = UInt16(setup[1]) << 8 | UInt16(setup[2])
    if let query = NameQuery(id: id, name: name, kind: setup[0] & 1 == 0 ? .ipv4 : .ipv6) {
      let message = query.message
      guard message.count >= 12 + query.name.utf8.count + 2 + 4 + 11, message[0] == UInt8(id >> 8), message[1] == UInt8(id & 0xFF) else {
        throw Violation("the question for \(query.name) came out as \(message.count) bytes")
      }
      let answer: [UInt8]
      if setup[0] & 2 == 0 {
        // The header with the input's flags and counts, the question as asked, and the input's records.
        let flags = take(2), counts = take(6)
        let question = Array(message[12..<(message.count - 11)])
        answer = Array(message[0..<2]) + flags + [0, 1] + counts + question + Array(bytes)
      } else {
        answer = Array(bytes)
      }
      if let read = query.read(answer) {
        guard answer.count >= 12, answer[0] == message[0], answer[1] == message[1] else { throw Violation("an answer to another question was taken") }
        if case .addresses(let found) = read {
          let size = query.kind == .ipv4 ? 4 : 16
          guard found.count <= NameQuery.recordLimit, Set(found).count == found.count, found.allSatisfy({ $0.count == size }) else {
            throw Violation("\(found.count) addresses were taken for \(query.name)")
          }
          for address in found where !contains(answer, address) { throw Violation("\(address) was taken, which the answer doesn't have") }
        }
      }
    } else if let normalized = NameQuery.normalized(name) {
      throw Violation("\"\(normalized)\" can be asked, but no question was made for it")
    }
    let text = String(decoding: input, as: UTF8.self)
    for server in NameQuery.nameServers(in: text) where server.isEmpty || server.contains(where: { $0 == " " || $0 == "\t" || $0.isNewline }) {
      throw Violation("a name server was read as \"\(server)\"")
    }
    for address in NameQuery.hostsAddresses(of: name, in: text) where address.isEmpty || address.contains(where: { $0 == "#" || $0.isNewline }) {
      throw Violation("an address was read as \"\(address)\"")
    }
  }

  private static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
    guard !part.isEmpty, bytes.count >= part.count else { return false }
    return (0...(bytes.count - part.count)).contains { Array(bytes[$0..<($0 + part.count)]) == part }
  }

  static var nameSeeds: [Data] {
    func record(_ type: UInt16, _ data: [UInt8], owner: [UInt8] = [0xC0, 12]) -> [UInt8] {
      owner + [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1, 0, 0, 0x0E, 0x10, UInt8(data.count >> 8), UInt8(data.count & 0xFF)] + data
    }
    let name = "www.Example.org"
    let question: [UInt8] = [0, 0x12, 0x34, UInt8(name.utf8.count)] + Array(name.utf8)
    let alias: [UInt8] = [3] + Array("cdn".utf8) + [0xC0, 16]
    let records = record(5, alias) + record(1, [203, 0, 113, 5], owner: [0xC0, 12 + UInt8(name.utf8.count) + 2 + 4 + 12]) + record(1, [203, 0, 113, 5])
      + record(28, [UInt8](repeating: 1, count: 16)) + record(1, [1, 2, 3])
    let six: [UInt8] = [1, 0x12, 0x34, UInt8(name.utf8.count)] + Array(name.utf8)
    return [
      Data(question + [0x81, 0x80, 0, 4, 0, 0, 0, 0] + records),
      Data(six + [0x81, 0x80, 0, 2, 0, 0, 0, 0] + record(28, [0x20, 0x01, 0x0D, 0xB8] + [UInt8](repeating: 0, count: 12)) + record(28, [1, 2])),
      Data(question + [0x81, 0x83, 0, 0, 0, 0, 0, 0]),
      // A pointer that points at itself, and one that points forward.
      Data(question + [0x81, 0x80, 0, 2, 0, 0, 0, 0] + [0xC0, 0x40] + record(1, [1, 1, 1, 1], owner: [0xC0, 0xFF])),
      Data("nameserver 192.0.2.53\n# nameserver 10.0.0.1\nnameserver\t2001:db8::53 ; office\n127.0.0.1 localhost www.example.org\n".utf8),
    ]
  }
}
