import Foundation
@testable import RemoteKit

extension RemoteFuzz {
  // MARK: Finding servers

  /// A Multicast DNS message from anyone in the home network, as Swirl Server's own responder on Linux reads and answers it
  /// (`ServiceAnnouncer`); or, when the first byte's second bit is set, a server's name as its owner may write it. The first
  /// byte's lowest bit says whether the message came from port 5353 or from a plain resolver.
  ///
  /// What's read keeps `DNS.parse`'s limits and reads back the same once written. An answer only speaks of the server's own
  /// names with its own records, a few of them, in no more bytes than may be sent; a plain resolver's has its question and id,
  /// short lifetimes and no cache-flush bits, and fits in 512 bytes; and a conflict is only found where someone names the
  /// server's instance. Any name becomes a label that fits, also after the tries that follow a conflict, and the server's
  /// records with it read back whole.
  static func multicastDNS(_ input: Data) throws {
    guard let first = input.first else { return }
    let bytes = [UInt8](input.dropFirst())
    let service = mdnsService
    let addresses: [[UInt8]] = [[192, 168, 1, 10], [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [10]]
    if first & 2 != 0 { return try serverName(String(decoding: bytes, as: UTF8.self), addresses: addresses) }
    guard let message = try? DNS.parse(bytes) else { return }
    guard bytes.count >= 12, bytes.count <= DNS.maximumPacket, message.questions.count + message.records.count <= DNS.maximumRecords else {
      throw Violation("a message of \(bytes.count) bytes with \(message.questions.count + message.records.count) entries was read")
    }
    for name in message.questions.map(\.name) + message.records.flatMap(names)
    where name.wireLength > 255 || name.labels.count >= 128 || name.labels.contains(where: { $0.isEmpty || $0.count > 63 }) {
      throw Violation("a name of \(name.wireLength) bytes in \(name.labels.count) labels was read")
    }
    // As far as the writer can say it: an empty TXT record has one empty string (RFC 6763, 6.1), and its compression may take
    // more room than the sender's.
    let encoded = DNS.encode(message)
    if encoded.count <= DNS.maximumPacket {
      guard let again = try? DNS.parse(encoded) else { throw Violation("a message doesn't read back once written") }
      guard again.id == message.id, again.isResponse == message.isResponse, again.questions == message.questions,
        again.answers == message.answers.map(asWritten), again.authorities == message.authorities.map(asWritten),
        again.additionals == message.additionals.map(asWritten)
      else { throw Violation("a message changed on its way through writing and reading") }
    }
    let sourcePort: UInt16 = first & 1 == 0 ? MulticastService.port : 49_152 + UInt16(first >> 2)
    if let answer = service.answer(message, addresses: addresses, sourcePort: sourcePort) {
      try check(answer, to: message, from: sourcePort, service: service, addresses: addresses)
    }
    for isProbing in [false, true] where service.conflicts(with: message, isProbing: isProbing) {
      guard message.records.contains(where: { $0.name == service.instanceName }) else {
        throw Violation("a message that doesn't name \(service.instanceName) took its name away")
      }
    }
  }

  /// The server of these tests, as Swirl Server describes itself.
  static var mdnsService: MulticastService {
    MulticastService(instance: "Swirl Server", host: "swirl-1a2b3c4d", port: 7_443, text: [("v", "1"), ("id", "1a2b3c4d5e6f7a8b")])
  }

  private static func names(_ record: DNS.Record) -> [DNS.Name] {
    switch record.value {
    case .pointer(let name): [record.name, name]
    case .service(_, _, _, let target): [record.name, target]
    default: [record.name]
    }
  }

  /// A record as it reads back once written.
  private static func asWritten(_ record: DNS.Record) -> DNS.Record {
    guard case .text(let strings) = record.value, strings.isEmpty else { return record }
    var copy = record
    copy.value = .text([[]])
    return copy
  }

  private static func check(
    _ answer: (message: DNS.Message, delivery: MulticastService.Delivery), to query: DNS.Message, from port: UInt16, service: MulticastService,
    addresses: [[UInt8]]
  ) throws {
    guard !query.isResponse, !query.questions.isEmpty, answer.message.isResponse, !answer.message.answers.isEmpty else {
      throw Violation("\(query.isResponse ? "an answer" : "a query of \(query.questions.count) questions") was answered")
    }
    let own = [service.pointer(), service.enumerationPointer(), service.service(), service.textRecord()] + service.addressRecords(addresses)
    let records = answer.message.answers + answer.message.additionals
    guard answer.message.answers.count <= own.count, answer.message.additionals.count <= own.count else {
      throw Violation("an answer of \(answer.message.answers.count) records and \(answer.message.additionals.count) more")
    }
    for record in records where !own.contains(where: { MulticastService.isSame($0, record) }) {
      throw Violation("the server answered with a record of \(record.name) that isn't its own")
    }
    let size = DNS.encode(answer.message).count
    guard size <= (port != MulticastService.port ? MulticastService.legacyLimit : DNS.maximumSent) else {
      throw Violation("an answer of \(size) bytes to a query of \(query.questions.count) questions")
    }
    if port != MulticastService.port {
      guard answer.delivery == .unicast, answer.message.id == query.id, answer.message.questions.count == query.questions.count,
        records.allSatisfy({ $0.ttl <= 10 && !$0.flushesCache })
      else { throw Violation("a plain resolver's answer isn't one it can use") }
    } else if !answer.message.questions.isEmpty || answer.message.id != 0 {
      throw Violation("an answer to the group repeats the question")
    } else if answer.message.isTruncated {
      throw Violation("an answer to the group has the TC bit")
    }
  }

  /// A name as the owner writes it: one label of at most 63 bytes without dots, also for the names after a conflict, with records
  /// that read back as they are.
  private static func serverName(_ name: String, addresses: [[UInt8]]) throws {
    let label = MulticastService.instance(name)
    guard !label.isEmpty, label.utf8.count <= 63, !label.contains(".") else { throw Violation("\"\(name)\" became the label \"\(label)\"") }
    var service = mdnsService
    service.instance = label
    for attempt in [1, 2, 10, 999] {
      let next = attempt == 1 ? service : service.renamed(attempt: attempt)
      guard next.instance.utf8.count <= 63, !next.instance.contains("."), next.instanceName.labels.count == next.serviceType.labels.count + 1 else {
        throw Violation("try \(attempt) for \"\(name)\" is the label \"\(next.instance)\"")
      }
      let announcement = next.announcement(addresses)
      guard let read = try? DNS.parse(DNS.encode(announcement)), read.answers == announcement.answers else {
        throw Violation("the announcement for \"\(next.instance)\" doesn't read back")
      }
    }
  }

  static var mdnsSeeds: [Data] {
    let service = mdnsService
    let home: [[UInt8]] = [[192, 168, 1, 10]]
    func query(_ name: DNS.Name, _ type: UInt16, unicast: Bool = false, known: [DNS.Record] = [], id: UInt16 = 0) -> [UInt8] {
      DNS.encode(DNS.Message(id: id, questions: [DNS.Question(name: name, type: type, wantsUnicast: unicast)], answers: known))
    }
    // A name that points back into the one before it, and a header that claims more than there is.
    var pointing: [UInt8] = [0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0]
    for label in ["_http", "_tcp", "local"] { pointing += [UInt8(label.utf8.count)] + Array(label.utf8) }
    pointing += [0, 0, 12, 0, 1, 0xC0, 12, 0, 12, 0, 1]
    let messages: [(UInt8, [UInt8])] = [
      (0, query(service.serviceType, DNS.Kind.pointer)), (0, query(service.instanceName, DNS.Kind.any, unicast: true)),
      (0, query(service.hostName, DNS.Kind.aaaa)), (0, query(MulticastService.enumeration, DNS.Kind.pointer)),
      (1, query(service.serviceType, DNS.Kind.pointer, id: 0x1234)), (0, query(service.serviceType, DNS.Kind.pointer, known: [service.pointer()])),
      (0, DNS.encode(service.probe(home, first: true))), (0, DNS.encode(service.announcement(home))), (0, DNS.encode(service.announcement(home, goodbye: true))),
      (0, DNS.encode(service.renamed(attempt: 2).announcement(home))), (0, pointing), (0, [0, 0, 0x84, 0, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0]),
      (0, pointingIntoLabels(asking: service.hostName)), (1, pointingIntoLabels(asking: service.hostName)),
    ]
    return messages.map { Data([$0.0]) + Data($0.1) } + [Data([2]) + Data("Living room.Swirl ✓ \(String(repeating: "é", count: 40))".utf8), Data([2])]
  }

  /// A query of under a thousand bytes whose questions, written again, take more than 12,000: names that begin in the middle of
  /// two long labels, which no compression of the writer's can shorten. Its last question asks for the address of `name`.
  static func pointingIntoLabels(asking name: DNS.Name) -> [UInt8] {
    var bytes: [UInt8] = [0, 0, 0, 0, 0, 65, 0, 0, 0, 0, 0, 0]
    var starts: [Int] = []
    for base in 0..<2 {
      starts.append(bytes.count)
      // Labels of 63 bytes whose even bytes are 63 too, then zeros, and whose odd bytes all differ: a name that begins at an
      // even byte has three labels of 63 bytes that no other name has.
      bytes += (0..<255).map { index -> UInt8 in
        switch index {
        case 0, 64, 128: 63
        case 192: 61
        case 254: 0
        case _ where index % 2 == 1: UInt8(base == 0 ? 0x80 + index / 2 : 1 + index / 2)
        case _ where index < 192: 63
        default: 0
        }
      }
      bytes += [0, 1, 0, 1]
    }
    for start in starts {
      for entry in stride(from: 2, through: 62, by: 2) { bytes += [0xC0 | UInt8((start + entry) >> 8), UInt8((start + entry) & 0xFF), 0, 1, 0, 1] }
    }
    return bytes + DNS.encode(DNS.Message(questions: [DNS.Question(name: name, type: DNS.Kind.a)])).dropFirst(12)
  }
}
