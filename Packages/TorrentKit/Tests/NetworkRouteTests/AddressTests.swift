import Foundation
import Testing
@testable import NetworkRoute

/// Addresses, names and ranges come from people, playlists, proxies and servers: only what's surely one counts as one.
@Suite("Addresses and names")
struct AddressTests {
  @Test func readsAddresses() throws {
    #expect(NumericAddress("192.0.2.1")?.bytes == [192, 0, 2, 1])
    #expect(NumericAddress("[2001:db8::1]")?.description == "2001:db8::1")
    #expect(NumericAddress("fe80::1%en0")?.isLinkLocal == true)
    // The same address, written as IPv6.
    #expect(NumericAddress("::ffff:192.0.2.1") == NumericAddress("192.0.2.1"))
    #expect(NumericAddress("::ffff:192.0.2.1")?.family == .ipv4)
  }

  @Test(arguments: ["", "1.2.3", "1.2.3.4.5", "256.1.1.1", "01.2.3.4x", "1.2.3.4 ", "example.com", ":::", "1::2::3", String(repeating: "1", count: 60), "١.٢.٣.٤"])
  func refusesWhatIsNoAddress(_ text: String) {
    #expect(NumericAddress(text) == nil)
  }

  @Test func knowsLocalRanges() {
    for local in ["10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.5", "169.254.1.1", "fd00::1", "fe80::1"] {
      #expect(NumericAddress(local)?.isPrivate == true, "\(local)")
    }
    for global in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "2001:db8::1"] {
      #expect(NumericAddress(global)?.isPrivate == false, "\(global)")
    }
    #expect(NumericAddress("127.0.0.1")?.isRoutable == false)
    #expect(NumericAddress("fe80::1")?.isRoutable == false)
    #expect(NumericAddress("10.8.0.2")?.isRoutable == true)
  }

  @Test func readsNetworks() throws {
    let network = try #require(IPNetwork("192.168.1.77/24"))
    #expect(network.description == "192.168.1.0/24")
    let inside = try #require(NumericAddress("192.168.1.200")), outside = try #require(NumericAddress("192.168.2.1"))
    let six = try #require(NumericAddress("fd00::1")), other = try #require(NumericAddress("fd12::3"))
    #expect(network.contains(inside))
    #expect(!network.contains(outside))
    #expect(!network.contains(six))
    #expect(IPNetwork("fd00::/8")?.contains(other) == true)
    #expect(IPNetwork("::ffff:10.0.0.0/104")?.description == "10.0.0.0/8")
    #expect(IPNetwork("10.0.0.1")?.prefix == 32)
    for bad in ["10.0.0.0/33", "10.0.0.0/-1", "10.0.0.0/", "/8", "fd00::/129", "10.0.0.0/8/8", "10.0.0.0/0x8"] {
      #expect(IPNetwork(bad) == nil, "\(bad)")
    }
  }

  @Test func readsHosts() {
    #expect(RouteHost("Example.COM.") == .name("example.com"))
    #expect(RouteHost("_service.example.com") == .name("_service.example.com"))
    #expect(RouteHost("[::1]")?.isLoopback == true)
    #expect(RouteHost("localhost")?.isLoopback == true)
    // Only the name itself: what's under it is anyone's, and mustn't go direct while everything else waits.
    #expect(RouteHost("app.localhost")?.isLoopback == false)
    #expect(RouteHost("nas")?.isLocalNetwork == true)
    #expect(RouteHost("printer.local")?.isLocalNetwork == true)
    #expect(RouteHost("example.com")?.isLocalNetwork == false)
    #expect(RouteHost("2001:db8::1")?.authority(443) == "[2001:db8::1]:443")
  }

  /// Text that would mean something else to a program or a server, or that looks like a name it isn't.
  @Test(arguments: [
    "", ".", "a..b", "-a.com", "a-.com", "a b.com", "a/b", "a@b", "a:b", "exa\u{212A}mple.com", "bücher.de", "a\nb", "a%00b",
    String(repeating: "a", count: 64) + ".com", String(repeating: "a.", count: 127) + "com",
  ])
  func refusesWhatIsNoName(_ text: String) {
    #expect(RouteHost(text) == nil)
  }

  @Test func readsExceptions() {
    #expect(RouteException(parsing: "192.168.1.0/24") == .network(IPNetwork("192.168.1.0/24")!))
    #expect(RouteException(parsing: " 192.168.1.5 ") == .network(IPNetwork("192.168.1.5/32")!))
    #expect(RouteException(parsing: "nas.local") == .host("nas.local"))
    #expect(RouteException(parsing: "*.home.arpa") == .domain("home.arpa"))
    #expect(RouteException(parsing: ".home.arpa") == .domain("home.arpa"))
    #expect(RouteException(parsing: "no such/thing") == nil)
    #expect(RouteException(parsing: "*") == nil)
    #expect(RouteException.domain("home.arpa").matches(.name("nas.home.arpa")))
    #expect(RouteException.domain("home.arpa").matches(.name("home.arpa")))
    #expect(!RouteException.domain("home.arpa").matches(.name("evilhome.arpa")))
    #expect(!RouteException.network(IPNetwork("192.168.1.0/24")!).matches(.name("nas.local")))
    #expect(RouteException.localNetwork.matches(.address(NumericAddress("192.168.1.5")!)))
  }
}
