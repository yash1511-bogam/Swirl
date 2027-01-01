import Foundation
import Testing

/// Linux can't bind its own name lookup to an interface, so a lookup that must stay inside the VPN asks the name servers
/// itself. Their answers come from strangers. `LinuxNameQuery.swift` is a link to the stand-in's `NameQuery`, so these
/// run on a Mac against the code the server gets.
@Suite("Name lookups through one interface")
struct NameQueryTests {
  /// An answer as a name server writes it: the header, the question, and the records.
  private func answer(
    id: UInt16 = 0x1234, flags: UInt16 = 0x8180, name: String = "www.example.org", type: UInt16 = 1, records: [[UInt8]] = [], count: Int? = nil
  ) -> [UInt8] {
    var bytes = [UInt8(id >> 8), UInt8(id & 0xFF), UInt8(flags >> 8), UInt8(flags & 0xFF), 0, 1, 0, UInt8(count ?? records.count), 0, 0, 0, 0]
    bytes += encoded(name) + [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1]
    for record in records { bytes += record }
    return bytes
  }

  private func encoded(_ name: String) -> [UInt8] {
    name.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0]
  }

  /// A record whose owner and data are written as given, with the class IN and a TTL of an hour.
  private func record(owner: [UInt8], type: UInt16, data: [UInt8]) -> [UInt8] {
    owner + [UInt8(type >> 8), UInt8(type & 0xFF), 0, 1, 0, 0, 0x0E, 0x10, UInt8(data.count >> 8), UInt8(data.count & 0xFF)] + data
  }

  /// The question's name starts right after the header.
  private let question: [UInt8] = [0xC0, 12]

  @Test func questionIsWrittenAsTheStandardSays() throws {
    let query = try #require(NameQuery(id: 0x1234, name: "Example.ORG.", kind: .ipv4))
    #expect(query.name == "example.org")
    let header: [UInt8] = [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 1]
    let name: [UInt8] = [7] + Array("example".utf8) + [3] + Array("org".utf8) + [0]
    let kind: [UInt8] = [0, 1, 0, 1], edns: [UInt8] = [0, 0, 41, 0x04, 0xD0, 0, 0, 0, 0, 0, 0]
    #expect(query.message == header + name + kind + edns)
    // The kind follows the header and the name's 13 bytes.
    #expect(try #require(NameQuery(id: 1, name: "example.org", kind: .ipv6)).message[25...26] == [0, 28])
  }

  @Test func namesThatCantBeAskedAreRefused() {
    for name in ["", ".", "a..b", ".example.org", String(repeating: "a", count: 64) + ".org", Array(repeating: "abcdefgh", count: 29).joined(separator: ".")] {
      #expect(NameQuery(id: 1, name: name, kind: .ipv4) == nil, "\(name)")
    }
    #expect(NameQuery(id: 1, name: String(repeating: "a", count: 63) + ".org", kind: .ipv4) != nil)
  }

  @Test func aliasesAndPointersLeadToTheAddresses() throws {
    let query = try #require(NameQuery(id: 0x1234, name: "www.example.org", kind: .ipv4))
    // "cdn", then a pointer to "example.org" in the question, at 12 + 4.
    let alias = record(owner: question, type: 5, data: [3] + Array("cdn".utf8) + [0xC0, 16])
    // The alias's name starts in its data: 12 + 17 + 4 for the question, then 12 for the record's own fields.
    let address = record(owner: [0xC0, 45], type: 1, data: [192, 0, 2, 7])
    let stranger = record(owner: encoded("evil.test"), type: 1, data: [6, 6, 6, 6])
    let wrongKind = record(owner: question, type: 28, data: Array(repeating: 1, count: 16))
    let short = record(owner: question, type: 1, data: [10, 0, 0])
    #expect(query.read(answer(records: [alias, address, stranger, wrongKind, short])) == .addresses([[192, 0, 2, 7]]))
  }

  @Test func onlyTheAnswerToThisQuestionCounts() throws {
    let query = try #require(NameQuery(id: 0x1234, name: "www.example.org", kind: .ipv4))
    let address = record(owner: question, type: 1, data: [192, 0, 2, 1])
    #expect(query.read(answer(records: [address])) == .addresses([[192, 0, 2, 1]]))
    #expect(query.read(answer(id: 0x4321, records: [address])) == nil)
    #expect(query.read(answer(flags: 0x0100, records: [address])) == nil)
    #expect(query.read(answer(flags: 0x8980, records: [address])) == nil)
    #expect(query.read(answer(name: "www.example.com", records: [address])) == nil)
    #expect(query.read(answer(type: 28, records: [address])) == nil)
  }

  @Test func serversThatSayNoAreHeard() throws {
    let query = try #require(NameQuery(id: 0x1234, name: "www.example.org", kind: .ipv4))
    #expect(query.read(answer(flags: 0x8183)) == .noSuchName)
    #expect(query.read(answer(flags: 0x8182)) == .failed)
    #expect(query.read(answer()) == .addresses([]))
  }

  @Test func damagedAnswersAreSafe() throws {
    let query = try #require(NameQuery(id: 0x1234, name: "www.example.org", kind: .ipv4))
    let whole = answer(records: [record(owner: question, type: 1, data: [192, 0, 2, 1])])
    // Cut off anywhere: never more than what's whole.
    for length in 0..<whole.count {
      let read = query.read(Array(whole.prefix(length)))
      #expect(read == nil || read == .addresses([]), "\(length)")
    }
    // A pointer to itself, one forward, and one that goes round between two places.
    #expect(query.read(answer(records: [[0xC0, 33] + record(owner: [], type: 1, data: [1, 2, 3, 4])])) == .addresses([]))
    #expect(query.read(answer(records: [record(owner: [0xC0, 200], type: 1, data: [1, 2, 3, 4])])) == .addresses([]))
    let looping = answer(records: [record(owner: [1, 0x61, 0xC0, 33], type: 1, data: [1, 2, 3, 4])])
    #expect(query.read(looping) == .addresses([]))
    // A label with a dot in it would read as two labels.
    #expect(query.read(answer(records: [record(owner: [7] + Array("www.exa".utf8) + [0], type: 1, data: [1, 2, 3, 4])])) == .addresses([]))
    // More records than it says, and far more than any answer has.
    #expect(query.read(answer(records: [], count: 200)) == .addresses([]))
    #expect(query.read(whole + [UInt8](repeating: 0, count: NameQuery.answerLimit)) == nil)
    // Bytes from nowhere, the same every run.
    var state: UInt64 = 0x5EED
    for _ in 0..<2_000 {
      var noise = Array(whole.prefix(12))
      for _ in 0..<(Int(state % 300)) {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        noise.append(UInt8(truncatingIfNeeded: state >> 33))
      }
      _ = query.read(noise)
    }
  }

  @Test func systemFilesAreRead() {
    let resolv = """
      # Written by NetworkManager
      search example.org
      nameserver 192.0.2.53
      nameserver\t2001:db8::53 ; the second
      ;nameserver 192.0.2.99
      options edns0 trust-ad
      nameserver
      """
    #expect(NameQuery.nameServers(in: resolv) == ["192.0.2.53", "2001:db8::53"])
    let hosts = """
      127.0.0.1 localhost
      ::1 localhost ip6-localhost
      192.0.2.5\tTracker.Example.org tracker # the tracker
      #192.0.2.6 tracker.example.org
      2001:db8::5 tracker.example.org
      """
    #expect(NameQuery.hostsAddresses(of: "tracker.example.org.", in: hosts) == ["192.0.2.5", "2001:db8::5"])
    #expect(NameQuery.hostsAddresses(of: "TRACKER", in: hosts) == ["192.0.2.5"])
    #expect(NameQuery.hostsAddresses(of: "nothing.example", in: hosts).isEmpty)
  }
}
