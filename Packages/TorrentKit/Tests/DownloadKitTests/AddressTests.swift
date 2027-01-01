import Foundation
import Testing

@testable import DownloadKit

/// Links come from strangers, who'd like this device to call itself, the router, or something else in the same home.
@Suite("Addresses")
struct AddressTests {
  @Test(arguments: [
    "127.0.0.1", "127.1", "2130706433", "0x7f000001", "0177.0.0.1", "0x7f.1", "10.0.0.8", "192.168.1.1", "172.16.4.4", "172.31.255.255", "169.254.1.1",
    "100.64.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "192.0.0.8",
  ])
  func ipv4ThatIsNotPublic(_ host: String) throws {
    let address = try #require(IPAddress(host))
    #expect(!address.isPublic)
  }

  @Test(arguments: [
    "::1", "::", "fe80::1%en0", "fe80::1", "fd00::1", "fc00::1", "::ffff:127.0.0.1", "::ffff:7f00:1", "64:ff9b::7f00:1", "64:ff9b::a00:1",
    "64:ff9b:1::5", "2002:7f00:1::1", "2002:c0a8:101::", "ff02::1", "[::1]", "fec0::1", "100::1", "::7f00:1",
  ])
  func ipv6ThatIsNotPublic(_ host: String) throws {
    let address = try #require(IPAddress(host))
    #expect(!address.isPublic)
  }

  @Test(arguments: ["93.184.216.34", "8.8.8.8", "203.0.113.7", "172.32.0.1", "2606:4700:4700::1111", "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1"])
  func publicAddresses(_ host: String) throws {
    let address = try #require(IPAddress(host))
    #expect(address.isPublic)
  }

  @Test func numbersAreReadTheWayTheSystemReadsThem() throws {
    #expect(try #require(IPAddress("127.1")).bytes == [127, 0, 0, 1])
    #expect(try #require(IPAddress("2130706433")).bytes == [127, 0, 0, 1])
    #expect(try #require(IPAddress("0x7f.0.0.1")).bytes == [127, 0, 0, 1])
    #expect(try #require(IPAddress("0177.0.0.01")).bytes == [127, 0, 0, 1])
    #expect(try #require(IPAddress("10.1")).bytes == [10, 0, 0, 1])
    #expect(IPAddress("127.0.0.1")?.description == "127.0.0.1")
    #expect(IPAddress("2001:0db8:0000::1")?.description == "2001:db8::1")
  }

  @Test(arguments: ["example.com", "1.2.3.4.example", "files.test", "x"])
  func namesAreNotNumbers(_ host: String) {
    #expect(IPAddress(host) == nil)
  }

  /// The system would take these as numbers, or refuse them, so they can't be treated as names.
  @Test(arguments: ["1.2.3.999", "08.1.1.1", "0xg.1", "1.2.3.4.5", "4294967296", "0xffffffffff"])
  func brokenNumbers(_ host: String) {
    #expect(IPAddress(host) == nil)
    #expect(IPAddress.looksNumeric(host))
  }

  @Test(arguments: ["localhost", "printer.local", "router", "nas.home.arpa", "box.internal", "foo.localhost", "x.lan", "LOCALHOST.", "intranet"])
  func namesInTheSameNetwork(_ host: String) {
    #expect(AddressRules.isLocalName(host))
  }

  @Test(arguments: ["example.com", "files.example.org", "local.example.com", "home.example.net"])
  func publicNames(_ host: String) {
    #expect(!AddressRules.isLocalName(host))
  }

  private let addresses = AddressGuard(
    network: TestNetwork(
      port: 1,
      names: [
        "rebind.test": ["127.0.0.1"], "mixed.test": ["93.184.216.34", "10.0.0.1"], "fine.test": ["93.184.216.34", "2606:4700::1"],
        "own.test": ["198.51.100.77"], "nothing.test": [], "garbage.test": ["not an address"],
      ]))

  @Test(arguments: [
    ("http://127.0.0.1/x", DownloadError.localAddress(host: "127.0.0.1")),
    ("http://[::1]:8080/", DownloadError.localAddress(host: "::1")),
    ("http://2130706433/", DownloadError.localAddress(host: "2130706433")),
    ("http://0x7f.1/", DownloadError.localAddress(host: "0x7f.1")),
    ("http://rebind.test/", DownloadError.localAddress(host: "rebind.test")),
    ("http://mixed.test/", DownloadError.localAddress(host: "mixed.test")),
    ("http://own.test/", DownloadError.localAddress(host: "own.test")),
    ("http://198.51.100.77/", DownloadError.localAddress(host: "198.51.100.77")),
    // The same address of this device, written as IPv6.
    ("http://[::ffff:198.51.100.77]/", DownloadError.localAddress(host: "::ffff:198.51.100.77")),
    ("http://router/", DownloadError.localAddress(host: "router")),
    ("http://printer.local/", DownloadError.localAddress(host: "printer.local")),
    ("ftp://fine.test/file", DownloadError.unsupported(scheme: "ftp")),
    ("javascript:alert(1)", DownloadError.unsupported(scheme: "javascript")),
    ("http://fine.test:25/", DownloadError.blockedPort(25)),
    ("http://fine.test:6667/", DownloadError.blockedPort(6667)),
    ("http://1.2.3.999/", DownloadError.notWebAddress),
    ("http://nothing.test/", DownloadError.hostNotFound(host: "nothing.test")),
    ("http://garbage.test/", DownloadError.hostNotFound(host: "garbage.test")),
  ])
  func refusedForStrangers(_ link: String, _ expected: DownloadError) async throws {
    let url = try #require(URL(string: link))
    await #expect(throws: expected) { _ = try await addresses.check(url, allowsLocal: false) }
  }

  @Test func whatThePersonTypedMayBeNearby() async throws {
    let local = try await addresses.check(try #require(URL(string: "http://127.0.0.1:8080/file")), allowsLocal: true)
    #expect(local.isLocal)
    let port = try await addresses.check(try #require(URL(string: "http://fine.test:25/")), allowsLocal: true)
    #expect(!port.isLocal)
    let name = try await addresses.check(try #require(URL(string: "http://rebind.test/")), allowsLocal: true)
    #expect(name.isLocal)
  }

  @Test func publicAddressesPass() async throws {
    for link in ["https://fine.test/file.iso", "http://93.184.216.34/", "https://[2606:4700:4700::1111]/", "http://fine.test:8080/a"] {
      let checked = try await addresses.check(try #require(URL(string: link)), allowsLocal: false)
      #expect(!checked.isLocal)
    }
  }

  /// The system looks the name up again when it connects. Where it says where it went, that's checked too.
  @Test func theAddressAConnectionWentToIsCheckedAgain() throws {
    let direct = AddressGuard(network: DirectlyConnected())
    #expect(throws: DownloadError.localAddress(host: "files.test")) { try direct.checkPeer("10.0.0.7", of: "files.test", allowsLocal: false) }
    #expect(throws: DownloadError.localAddress(host: "files.test")) { try direct.checkPeer("::1", of: "files.test", allowsLocal: false) }
    try direct.checkPeer("93.184.216.34", of: "files.test", allowsLocal: false)
    try direct.checkPeer("10.0.0.7", of: "nas.local", allowsLocal: true)
    try direct.checkPeer(nil, of: "files.test", allowsLocal: false)
    // Through a proxy, the address is the proxy's.
    try addresses.checkPeer("127.0.0.1", of: "files.test", allowsLocal: false)
  }

  @Test func originsAndReferrers() throws {
    let page = try #require(URL(string: "https://user:pass@site.test/page?q=1#part"))
    #expect(Referrer.value(page, to: try #require(URL(string: "https://site.test/file"))) == "https://site.test/page?q=1")
    #expect(Referrer.value(page, to: try #require(URL(string: "https://cdn.test/file"))) == "https://site.test/")
    #expect(Referrer.value(page, to: try #require(URL(string: "http://site.test/file"))) == nil)
    #expect(WebOrigin(try #require(URL(string: "https://Site.Test/x"))) == WebOrigin(try #require(URL(string: "https://site.test:443/y"))))
    #expect(WebOrigin(try #require(URL(string: "https://site.test/x"))) != WebOrigin(try #require(URL(string: "http://site.test/x"))))
  }
}

/// A network whose connections go straight to servers, without any.
private struct DirectlyConnected: DownloadNetwork {
  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    FixedDownloadSession(URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil))
  }
  func addresses(of host: String) async throws -> [String]? { ["93.184.216.34"] }
  var connectsDirectly: Bool { true }
  func deviceAddresses() -> [String] { [] }
}
