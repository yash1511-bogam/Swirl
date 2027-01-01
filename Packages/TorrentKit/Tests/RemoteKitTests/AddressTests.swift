import Foundation
import Testing
@testable import RemoteKit

@Suite("Addresses")
struct AddressTests {
  @Test func readsAddresses() throws {
    let four = try #require(RemoteAddress("192.168.1.5:7443"))
    #expect(four.host == "192.168.1.5")
    #expect(four.port == 7_443)
    #expect(four.bytes == [192, 168, 1, 5])
    let six = try #require(RemoteAddress("[FD00::5]:80"))
    #expect(six.host == "fd00::5")
    #expect(six.description == "[fd00::5]:80")
    #expect(RemoteAddress("nas.local:7443")?.bytes == nil)
    for text in ["", "a:b", ":80", "[::1]", "[::1]80", "x:0", "x:65536", "bad host:1", "-a.com:1", "a..b:1", "fd00::5:80", "\(String(repeating: "a", count: 64)).com:1"] {
      #expect(RemoteAddress(text) == nil, "\(text)")
    }
    let coded = try JSONEncoder().encode([four, six])
    #expect(try JSONDecoder().decode([RemoteAddress].self, from: coded) == [four, six])
  }

  @Test func keepsToTheHomeNetwork() {
    let own = [LocalNetwork.Interface(address: [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 7) + [1], mask: [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8))]
    func allows(_ host: String, _ reach: RemoteReach = .homeNetwork) -> Bool {
      LocalNetwork.allows(RemoteAddress(host: host, port: 1)!.bytes!, reach: reach, interfaces: own)
    }
    for host in ["192.168.1.5", "10.0.0.2", "172.16.4.4", "172.31.255.1", "169.254.1.1", "127.0.0.1", "::1", "fe80::1", "fd00::1", "::ffff:192.168.1.5", "2001:db8:0:1::99"] {
      #expect(allows(host), "\(host)")
    }
    for host in ["8.8.8.8", "172.32.0.1", "100.100.1.1", "fd7a:115c:a1e0::1", "2001:db8:0:2::1", "::ffff:8.8.8.8"] {
      #expect(!allows(host), "\(host)")
    }
    #expect(allows("100.100.1.1", .homeAndVPN))
    #expect(allows("fd7a:115c:a1e0::1", .homeAndVPN))
    #expect(!allows("8.8.8.8", .homeAndVPN))
    #expect(allows("8.8.8.8", .anywhere))
  }

  @Test func writesIPv6Addresses() {
    #expect(LocalNetwork.text(ofIPv6: [0xFD] + [UInt8](repeating: 0, count: 14) + [1]) == "fd00::1")
    #expect(LocalNetwork.text(ofIPv6: [UInt8](repeating: 0, count: 16)) == "::")
    #expect(LocalNetwork.text(ofIPv6: [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1]) == "2001:db8:0:1::1")
    #expect(LocalNetwork.text(ofIPv6: [0x20, 0x01, 0x0D, 0xB8, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1]) == "2001:db8:1:1:1:1:1:1")
    #expect(LocalNetwork.prefixLength([0xFF, 0xFF, 0xF0, 0]) == 20)
  }

  @Test func givesOutUsableAddresses() {
    let interfaces = [
      LocalNetwork.Interface(address: [127, 0, 0, 1], mask: [255, 0, 0, 0]), LocalNetwork.Interface(address: [192, 168, 1, 5], mask: [255, 255, 255, 0]),
      LocalNetwork.Interface(address: [169, 254, 3, 3], mask: [255, 255, 0, 0]), LocalNetwork.Interface(address: [100, 101, 1, 2], mask: [255, 255, 255, 255]),
      LocalNetwork.Interface(address: [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [1], mask: [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8)),
    ]
    #expect(LocalNetwork.addresses(port: 7_443, reach: .homeNetwork, interfaces: interfaces).map(\.description) == ["192.168.1.5:7443"])
    #expect(LocalNetwork.addresses(port: 7_443, reach: .homeAndVPN, interfaces: interfaces).map(\.description) == ["192.168.1.5:7443", "100.101.1.2:7443"])
  }

  /// A server bound to one address names only that one in its welcome and its QR code, each with its own port; bound to every
  /// address of a kind, those of every interface.
  @Test func namesOnlyWhereItListens() throws {
    let six = [0xFD, 0x00] + [UInt8](repeating: 0, count: 13) + [5]
    let interfaces = [
      LocalNetwork.Interface(address: [192, 168, 1, 5], mask: [255, 255, 255, 0]), LocalNetwork.Interface(address: [10, 0, 0, 7], mask: [255, 0, 0, 0]),
      LocalNetwork.Interface(address: [127, 0, 0, 1], mask: [255, 0, 0, 0]), LocalNetwork.Interface(address: six, mask: [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8)),
    ]
    func named(_ listening: [String]) throws -> [String] {
      LocalNetwork.addresses(listening: try listening.map { try #require(RemoteAddress($0)) }, reach: .homeNetwork, interfaces: interfaces).map(\.description)
    }
    #expect(try named(["10.0.0.7:7443"]) == ["10.0.0.7:7443"])
    #expect(try named(["[fd00::5]:8443", "192.168.1.5:7443"]) == ["192.168.1.5:7443", "[fd00::5]:8443"])
    #expect(try named(["0.0.0.0:7443"]) == ["192.168.1.5:7443", "10.0.0.7:7443"])
    #expect(try named(["0.0.0.0:7443", "[::]:7443"]) == ["192.168.1.5:7443", "10.0.0.7:7443", "[fd00::5]:7443"])
    // Only this computer reaches its loopback, and an address it doesn't have reaches nothing.
    #expect(try named(["127.0.0.1:7443"]).isEmpty)
    #expect(try named(["192.168.9.9:7443"]).isEmpty)
  }
}
