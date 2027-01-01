import Foundation
import Testing
@testable import RemoteKit

/// Swirl Server's own Multicast DNS (RFC 6762, RFC 6763): what it answers, and what it refuses to read from the home network.
@Suite("Finding servers in the home network")
struct MulticastDNSTests {
  let service = MulticastService(instance: "Living room", host: "swirl-1a2b3c4d", port: 7_443, text: [("v", "1"), ("id", "1a2b3c4d5e6f7a8b")])
  let home: [[UInt8]] = [[192, 168, 1, 5], [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [5]]

  private func query(_ name: String, _ type: UInt16, unicast: Bool = false, known: [DNS.Record] = []) throws -> DNS.Message {
    // Through the wire and back, as it comes from the network.
    try DNS.parse(DNS.encode(DNS.Message(questions: [DNS.Question(name: DNS.Name(name), type: type, wantsUnicast: unicast)], answers: known)))
  }

  /// The IPv6 address fd00::`number`.
  private static func address(_ number: Int) -> [UInt8] { [0xFD, 0] + [UInt8](repeating: 0, count: 12) + [UInt8(number >> 8), UInt8(number & 0xFF)] }

  /// A header: id 0, the flags, and the four counts.
  private func header(flags: UInt16 = 0, counts: [UInt16] = [0, 0, 0, 0]) -> [UInt8] {
    [0, 0, UInt8(flags >> 8), UInt8(flags & 0xFF)] + counts.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
  }

  // MARK: Answers

  @Test func answersForItsServiceWithEverythingANewDeviceNeeds() throws {
    let answer = try #require(service.answer(try query("_swirl._tcp.local", DNS.Kind.pointer), addresses: home, sourcePort: 5_353))
    #expect(answer.delivery == .multicast)
    #expect(answer.message.answers == [service.pointer()])
    #expect(answer.message.additionals.contains(service.service()))
    #expect(answer.message.additionals.contains(service.textRecord()))
    #expect(answer.message.additionals.contains { $0.type == DNS.Kind.a && $0.value == .address([192, 168, 1, 5]) })
    #expect(answer.message.additionals.contains { $0.type == DNS.Kind.aaaa })
    // It's read back the same, with its names compressed.
    let encoded = DNS.encode(answer.message)
    let read = try DNS.parse(encoded)
    #expect(read.answers == answer.message.answers)
    #expect(read.additionals == answer.message.additionals)
    #expect(encoded.count < 300)
    #expect(read.id == 0 && read.isResponse)
  }

  @Test func answersTheInstanceTheHostAndTheList() throws {
    let instance = try #require(service.answer(try query("Living room._swirl._tcp.local", DNS.Kind.any), addresses: home, sourcePort: 5_353))
    #expect(instance.message.answers.map(\.type).sorted() == [DNS.Kind.text, DNS.Kind.service])
    #expect(instance.message.answers.contains { $0.value == .text([Array("v=1".utf8), Array("id=1a2b3c4d5e6f7a8b".utf8)]) })
    #expect(instance.message.answers.contains { $0.value == .service(priority: 0, weight: 0, port: 7_443, target: DNS.Name("swirl-1a2b3c4d.local")) })
    let host = try #require(service.answer(try query("SWIRL-1A2B3C4D.local", DNS.Kind.a), addresses: home, sourcePort: 5_353))
    #expect(host.message.answers.map(\.value) == [.address([192, 168, 1, 5])])
    let list = try #require(service.answer(try query("_services._dns-sd._udp.local", DNS.Kind.pointer), addresses: home, sourcePort: 5_353))
    #expect(list.message.answers.map(\.value) == [.pointer(DNS.Name("_swirl._tcp.local"))])
  }

  @Test func staysQuietAboutWhatIsntItsOwn() throws {
    #expect(service.answer(try query("_http._tcp.local", DNS.Kind.pointer), addresses: home, sourcePort: 5_353) == nil)
    #expect(service.answer(try query("other.local", DNS.Kind.a), addresses: home, sourcePort: 5_353) == nil)
    #expect(service.answer(try query("Living room._swirl._tcp.local", DNS.Kind.a), addresses: home, sourcePort: 5_353) == nil)
    #expect(service.answer(DNS.Message(isResponse: true, questions: [DNS.Question(name: service.serviceType, type: DNS.Kind.pointer)]), addresses: home, sourcePort: 5_353) == nil)
    #expect(service.answer(DNS.Message(), addresses: home, sourcePort: 5_353) == nil)
  }

  @Test func leavesOutWhatTheAskerKnowsAlready() throws {
    #expect(service.answer(try query("_swirl._tcp.local", DNS.Kind.pointer, known: [service.pointer()]), addresses: home, sourcePort: 5_353) == nil)
    // Unless it's going to forget it soon.
    let soon = try query("_swirl._tcp.local", DNS.Kind.pointer, known: [service.pointer(ttl: 100)])
    #expect(service.answer(soon, addresses: home, sourcePort: 5_353)?.message.answers == [service.pointer()])
  }

  @Test func answersWhoAsksForItselfAndPlainResolvers() throws {
    let alone = try #require(service.answer(try query("_swirl._tcp.local", DNS.Kind.pointer, unicast: true), addresses: home, sourcePort: 5_353))
    #expect(alone.delivery == .unicast)
    var asked = try query("swirl-1a2b3c4d.local", DNS.Kind.a)
    asked.id = 0x1234
    let plain = try #require(service.answer(asked, addresses: home, sourcePort: 53_000))
    #expect(plain.delivery == .unicast)
    #expect(plain.message.id == 0x1234)
    #expect(plain.message.questions.map(\.name) == [DNS.Name("swirl-1a2b3c4d.local")])
    #expect(plain.message.answers.allSatisfy { $0.ttl <= 10 && !$0.flushesCache })
  }

  @Test func answersNoQuestionWithMoreThanMayBeSent() throws {
    let bytes = RemoteFuzz.pointingIntoLabels(asking: service.hostName)
    let crafted = try DNS.parse(bytes)
    #expect(bytes.count < 1_000)
    // Its questions alone, written again, take more than mDNS allows.
    #expect(DNS.encode(DNS.Message(questions: crafted.questions)).count > DNS.maximumPacket)
    // A plain resolver's answer would have every question in it, so this one gets none; the group's has none of them.
    #expect(service.answer(crafted, addresses: home, sourcePort: 53_000) == nil)
    let group = try #require(service.answer(crafted, addresses: home, sourcePort: 5_353))
    #expect(group.message.answers.map(\.value) == [.address([192, 168, 1, 5])])
    #expect(DNS.encode(group.message).count < 100)
  }

  @Test func answersWithWhatFits() throws {
    let many: [[UInt8]] = [[192, 168, 1, 5]] + (1...40).map(Self.address)
    let host = try query("swirl-1a2b3c4d.local", DNS.Kind.aaaa)
    // A plain resolver gets a conventional answer, and the TC bit for the addresses left out.
    let plain = try #require(service.answer(host, addresses: many, sourcePort: 53_000))
    #expect(DNS.encode(plain.message).count <= MulticastService.legacyLimit)
    #expect(plain.message.isTruncated)
    #expect(plain.message.questions.count == 1)
    #expect(plain.message.answers.count > 10 && plain.message.answers.count < 40)
    // The group hears all of them, and never the TC bit.
    let group = try #require(service.answer(host, addresses: many, sourcePort: 5_353))
    #expect(group.message.answers.count == 40)
    #expect(!group.message.isTruncated)
    // Additional records are left out first, without the TC bit.
    let list = try #require(service.answer(try query("_swirl._tcp.local", DNS.Kind.pointer), addresses: many, sourcePort: 53_000))
    #expect(DNS.encode(list.message).count <= MulticastService.legacyLimit)
    #expect(list.message.answers.map(\.type) == [DNS.Kind.pointer])
    #expect(!list.message.isTruncated)
    #expect(list.message.additionals.prefix(2).map(\.type) == [DNS.Kind.service, DNS.Kind.text])
    #expect(list.message.additionals.count < 43)
    // Records with the cache-flush bit go together, or devices would forget the others.
    let crowded: [[UInt8]] = [[192, 168, 1, 5]] + (1...330).map(Self.address)
    let full = try #require(service.answer(try query("_swirl._tcp.local", DNS.Kind.pointer), addresses: crowded, sourcePort: 5_353))
    #expect(DNS.encode(full.message).count <= DNS.maximumSent)
    #expect(full.message.additionals.map(\.type) == [DNS.Kind.service, DNS.Kind.text, DNS.Kind.a])
  }

  @Test func announcesProbesAndSaysGoodbye() throws {
    let announcement = try DNS.parse(DNS.encode(service.announcement(home)))
    #expect(announcement.isResponse)
    #expect(announcement.answers.count == 6)
    #expect(announcement.answers.filter(\.flushesCache).map(\.type).sorted() == [DNS.Kind.a, DNS.Kind.text, DNS.Kind.aaaa, DNS.Kind.service].sorted())
    let goodbye = try DNS.parse(DNS.encode(service.announcement(home, goodbye: true)))
    #expect(goodbye.answers.allSatisfy { $0.ttl == 0 })
    let probe = try DNS.parse(DNS.encode(service.probe(home, first: true)))
    #expect(!probe.isResponse)
    #expect(probe.questions.map(\.name) == [service.instanceName, service.hostName])
    #expect(probe.questions.allSatisfy { $0.wantsUnicast && $0.type == DNS.Kind.any })
    #expect(probe.authorities.contains(service.service(flush: false)))
  }

  @Test func givesUpANameThatsTaken() throws {
    let other = MulticastService(instance: "Living room", host: "swirl-99999999", port: 7_443, text: [])
    // Another server answers for the same name.
    #expect(service.conflicts(with: other.announcement([[192, 168, 1, 9]]), isProbing: false))
    // Its own records, heard back from another interface, are no conflict.
    #expect(!service.conflicts(with: service.announcement(home), isProbing: false))
    #expect(!service.conflicts(with: service.announcement(home, goodbye: true), isProbing: true))
    // Two that probe at once: the later values win, and only while probing; a server that has the name defends it.
    let later = MulticastService(instance: "Living room", host: "swirl-ffffffff", port: 7_443, text: [])
    let earlier = MulticastService(instance: "Living room", host: "swirl-00000000", port: 7_443, text: [])
    #expect(service.conflicts(with: later.probe([], first: true), isProbing: true))
    #expect(!service.conflicts(with: earlier.probe([], first: true), isProbing: true))
    #expect(!service.conflicts(with: later.probe([], first: true), isProbing: false))

    let second = service.renamed(attempt: 2)
    #expect(second.instance == "Living room (2)")
    #expect(second.host == "swirl-1a2b3c4d-2")
    #expect(service.renamed(attempt: 3).instance == "Living room (3)")
    #expect(service.renamed(attempt: 3).host == "swirl-1a2b3c4d-3")
    // A long name gives room for its number.
    let long = MulticastService(instance: String(repeating: "a", count: 63), host: "swirl-12345678", port: 7_443, text: [])
    #expect(long.renamed(attempt: 12).instance == String(repeating: "a", count: 58) + " (12)")
    #expect(long.renamed(attempt: 12).host == "swirl-12345678-12")
  }

  @Test func makesLabelsOfNames() {
    #expect(MulticastService.label("Living room.local") == "Living room local")
    let long = MulticastService.label(String(repeating: "é", count: 40))
    #expect(long.utf8.count <= 63)
    #expect(long == String(repeating: "é", count: 31))
    #expect(MulticastService.instance("   ") == "Swirl Server")
    #expect(MulticastService.instance("NAS") == "NAS")
  }

  // MARK: Damaged and hostile messages

  @Test func refusesDamagedMessages() {
    let question = Array(DNS.encode(DNS.Message(questions: [DNS.Question(name: DNS.Name("a.local"), type: DNS.Kind.a)])).dropFirst(12))
    let cases: [(String, [UInt8])] = [
      ("shorter than a header", [0, 0, 0, 0, 0]),
      ("a question that isn't there", header(counts: [1, 0, 0, 0])),
      ("a question cut short", header(counts: [1, 0, 0, 0]) + question.dropLast(2)),
      ("bytes after the end", header(counts: [1, 0, 0, 0]) + question + [0]),
      ("a pointer to itself", header(counts: [1, 0, 0, 0]) + [0xC0, 12, 0, 1, 0, 1]),
      ("a pointer forwards", header(counts: [1, 0, 0, 0]) + [0xC0, 20, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0, 0]),
      ("a pointer past the end", header(counts: [1, 0, 0, 0]) + [0xFF, 0xFF, 0, 1, 0, 1]),
      ("half a pointer", header(counts: [1, 0, 0, 0]) + [0xC0]),
      ("an extended label", header(counts: [1, 0, 0, 0]) + [0x41] + [UInt8](repeating: 0x61, count: 1) + [0, 0, 1, 0, 1]),
      ("a label longer than what's left", header(counts: [1, 0, 0, 0]) + [10, 0x61, 0x62]),
      ("a name longer than 255", header(counts: [1, 0, 0, 0]) + (0..<5).flatMap { _ in [63] + [UInt8](repeating: 0x61, count: 63) } + [0, 0, 1, 0, 1]),
      ("more records than allowed", header(counts: [0, 300, 0, 0])),
      ("another opcode", header(flags: 0x2800, counts: [0, 0, 0, 0])),
      ("an address of five bytes", header(flags: 0x8400, counts: [0, 1, 0, 0]) + [1, 0x61, 0, 0, 1, 0, 1, 0, 0, 0, 120, 0, 5, 1, 2, 3, 4, 5]),
      ("a value longer than the message", header(flags: 0x8400, counts: [0, 1, 0, 0]) + [1, 0x61, 0, 0, 16, 0, 1, 0, 0, 0, 120, 0, 200, 3, 0x61]),
      ("text longer than its value", header(flags: 0x8400, counts: [0, 1, 0, 0]) + [1, 0x61, 0, 0, 16, 0, 1, 0, 0, 0, 120, 0, 2, 5, 0x61]),
      ("a pointer value with bytes after its name", header(flags: 0x8400, counts: [0, 1, 0, 0]) + [1, 0x61, 0, 0, 12, 0, 1, 0, 0, 0, 120, 0, 3, 0, 0x61, 0x61]),
      ("larger than mDNS allows", header() + [UInt8](repeating: 0, count: DNS.maximumPacket)),
    ]
    for (what, bytes) in cases {
      #expect(throws: DNS.ParseError.self, "\(what)") { _ = try DNS.parse(bytes) }
    }
  }

  @Test func neverReadsAPartOfAMessageAsAWhole() throws {
    let whole = DNS.encode(service.announcement(home))
    #expect(try DNS.parse(whole) == service.announcement(home))
    for length in 0..<whole.count {
      #expect(throws: DNS.ParseError.self) { _ = try DNS.parse(Array(whole.prefix(length))) }
    }
  }

  @Test func survivesNoise() throws {
    // The same bytes in every run.
    var state: UInt64 = 0x5357_4952_4C21
    func next() -> UInt8 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return UInt8(truncatingIfNeeded: state >> 33)
    }
    let whole = DNS.encode(service.announcement(home))
    for round in 0..<2_000 {
      var bytes = round.isMultiple(of: 2) ? whole : (0..<Int(next()) + 12).map { _ in next() }
      // Some bytes changed at random, which mostly makes names, pointers and lengths wrong.
      for _ in 0..<(1 + Int(next() % 4)) where !bytes.isEmpty { bytes[Int(next()) % bytes.count] = next() }
      if let message = try? DNS.parse(bytes) {
        #expect(message.records.count <= DNS.maximumRecords)
        #expect(message.questions.allSatisfy { $0.name.wireLength <= 255 })
        // What can be read can be written again.
        _ = DNS.encode(message)
      }
    }
  }
}
