import Foundation
import Testing

@testable import TorrentEngine

/// IPv6 answers leave from the address they were asked at (IPV6_PKTINFO): what the system says about where a datagram
/// went is read with care, and the shared socket sends from there.
@Suite("Which address answers leave from")
struct PacketInfoTests {
  @Test func whatIsWrittenIsReadBack() throws {
    let info = try #require(PacketInfo(address: "2001:db8::5", interface: 3))
    #expect(info.address == "2001:db8::5" && info.isUnicast)
    let control = info.control()
    let read = control.withUnsafeBytes { PacketInfo(control: $0) }
    #expect(read == info)
    // After another message, as the system can add some.
    var two = Self.message(level: Int32(IPPROTO_IPV6), type: 99, data: [UInt8](repeating: 7, count: 5))
    two += control
    #expect(two.withUnsafeBytes { PacketInfo(control: $0) } == info)
  }

  @Test func damagedControlDataIsNeverTrusted() throws {
    let control = try #require(PacketInfo(address: "2001:db8::5")).control()
    #expect([UInt8]().withUnsafeBytes { PacketInfo(control: $0) } == nil)
    // Cut short anywhere before its end.
    for length in 0..<Self.dataOffset + 20 {
      #expect(Array(control.prefix(length)).withUnsafeBytes { PacketInfo(control: $0) } == nil)
    }
    // Of another kind, or with a length that's too small or larger than what's there.
    #expect(Self.message(level: Int32(IPPROTO_IP), type: PacketInfo.option, data: [UInt8](repeating: 1, count: 20)).withUnsafeBytes { PacketInfo(control: $0) } == nil)
    #expect(Self.message(level: Int32(IPPROTO_IPV6), type: PacketInfo.option, data: [UInt8](repeating: 1, count: 8)).withUnsafeBytes { PacketInfo(control: $0) } == nil)
    for length in [0, 1, 4096] {
      var bad = control
      bad.withUnsafeMutableBytes { raw in
        var header = raw.loadUnaligned(as: cmsghdr.self)
        header.cmsg_len = numericCast(length)
        raw.storeBytes(of: header, as: cmsghdr.self)
      }
      #expect(bad.withUnsafeBytes { PacketInfo(control: $0) } == nil)
    }
    // Anything at all is read without harm.
    var generator = SystemRandomNumberGenerator()
    for _ in 0..<2_000 {
      let noise = (0..<Int.random(in: 0...96, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) }
      _ = noise.withUnsafeBytes { PacketInfo(control: $0) }
    }
  }

  @Test func answersOnlyLeaveFromAnAddressOfOne() throws {
    #expect(try #require(PacketInfo(address: "ff02::1")).isUnicast == false)
    #expect(try #require(PacketInfo(address: "::")).isUnicast == false)
    #expect(try #require(PacketInfo(address: "fe80::1", interface: 1)).isUnicast)
    #expect(PacketInfo(address: "192.0.2.1") == nil && PacketInfo(address: "not an address") == nil)
  }

  @Test func whoWroteToWhichAddressStaysSmall() throws {
    var arrivals = PacketArrivals()
    let info = try #require(PacketInfo(address: "2001:db8::5"))
    let first = PeerAddress(host: "2001:db8::1", port: 1)
    arrivals.note(info, from: first)
    for port in 2...UInt16(PacketArrivals.most * 2 + 10) { arrivals.note(info, from: PeerAddress(host: "2001:db8::1", port: port)) }
    // The oldest are forgotten, the newest kept.
    #expect(arrivals.info(for: first) == nil)
    #expect(arrivals.info(for: PeerAddress(host: "2001:db8::1", port: UInt16(PacketArrivals.most * 2 + 10))) == info)
    arrivals.forget(PeerAddress(host: "2001:db8::1", port: UInt16(PacketArrivals.most * 2 + 10)))
    #expect(arrivals.info(for: PeerAddress(host: "2001:db8::1", port: UInt16(PacketArrivals.most * 2 + 10))) == nil)
  }

  /// Over this device's own IPv6 address, where there is one: the server learns which address it was asked at, and its
  /// answer leaves from it and arrives.
  @Test func anAnswerLeavesFromTheAddressThatWasAsked() async throws {
    let queue = DispatchQueue(label: "Swirl.test.pktinfo")
    let heard = Locked<[PeerAddress]>([])
    let answers = Locked<[PeerAddress]>([])
    guard let server = try? UDPSocket(port: 0, family: .ipv6, queue: queue, handler: { _, from in heard.withLock { $0.append(from) } }) else { return }
    defer { server.close() }
    guard let client = try? UDPSocket(port: 0, address: "::1", family: .ipv6, queue: queue, handler: { _, from in answers.withLock { $0.append(from) } })
    else { return }
    defer { client.close() }
    // A device without IPv6 can't take part.
    guard client.send(Data("question".utf8), to: PeerAddress(host: "::1", port: server.localPort)) == .sent else { return }
    let deadline = ContinuousClock.now + .seconds(10)
    while heard.withLock({ $0.isEmpty }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let asker = try #require(heard.withLock { $0.first })
    #expect(server.answerAddress(for: asker) == "::1")
    #expect(server.send(Data("answer".utf8), to: asker) == .sent)
    // It was sent from there, which the system took: otherwise the address would have been forgotten.
    #expect(server.answerAddress(for: asker) == "::1")
    while answers.withLock({ $0.isEmpty }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(answers.withLock { $0.first } == PeerAddress(host: "::1", port: server.localPort))
  }

  /// One control message of any kind, laid out as the system lays them out.
  private static func message(level: Int32, type: Int32, data: [UInt8]) -> [UInt8] {
    let start = Self.dataOffset
    var bytes = [UInt8](repeating: 0, count: Self.align(start + data.count))
    bytes.withUnsafeMutableBytes { raw in
      var message = cmsghdr()
      message.cmsg_len = numericCast(start + data.count)
      message.cmsg_level = level
      message.cmsg_type = type
      raw.storeBytes(of: message, as: cmsghdr.self)
      for (index, byte) in data.enumerated() { raw[start + index] = byte }
    }
    return bytes
  }

  #if canImport(Darwin)
  private static let alignment = 4
  #else
  private static let alignment = MemoryLayout<Int>.size
  #endif
  private static func align(_ length: Int) -> Int { (length + alignment - 1) & ~(alignment - 1) }
  private static var dataOffset: Int { align(MemoryLayout<cmsghdr>.size) }
}
