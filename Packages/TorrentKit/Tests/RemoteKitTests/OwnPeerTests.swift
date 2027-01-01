import Foundation
import Synchronization
import Testing

@testable import RemoteKit

/// A device that sent a transfer to a server stays its peer ("Send To"): it may name itself, at the address its connection comes from,
/// although it doesn't manage the server, and nothing else in the server's network (OwnPeer.swift).
@Suite("A device as its own transfer's peer", .timeLimit(.minutes(1)))
struct OwnPeerTests {
  private static func interface(_ text: String, prefix bits: Int) -> LocalNetwork.Interface {
    let address = RemoteAddress.bytes(of: text)!
    let mask = (0..<address.count).map { index -> UInt8 in
      let left = bits - index * 8
      return left >= 8 ? 0xFF : left <= 0 ? 0 : UInt8(0xFF) << (8 - left)
    }
    return LocalNetwork.Interface(address: address, mask: mask)
  }

  @Test func aDeviceThatControlsMayNameItself() async throws {
    let rig = Rig()
    var connector = MemoryConnector(server: rig.server)
    // In the home network, with a random prefix of its own (RFC 4193), so that no machine that runs the tests has it too.
    connector.address = RemoteAddress("[fd5c:1e2f:9a3b::20]:50000")!
    let (paired, _) = try await Harness.pair(rig.server, rights: .control, connector: connector)
    let connection = try await RemoteConnection.open(to: paired, as: Harness.me, using: connector)
    _ = try await connection.call("torrent.addPeer", ["id": "a", "host": "fd5c:1e2f:9a3b::20", "port": 51_413])
    #expect(rig.dispatch.arguments("torrent.addPeer").last == ["id": "a", "host": "fd5c:1e2f:9a3b::20", "port": 51_413])
    // The same device, written out in full.
    _ = try await connection.call("torrent.addPeer", ["id": "a", "host": "FD5C:1E2F:9A3B:0:0:0:0:20", "port": 51_413])
    #expect(rig.dispatch.arguments("torrent.addPeer").last?[RemoteMethods.internetOnly] == nil)
    // Anyone else, and a port of a system's service, stay on the internet.
    _ = try await connection.call("torrent.addPeer", ["id": "a", "host": "fd5c:1e2f:9a3b::21", "port": 51_413])
    #expect(rig.dispatch.arguments("torrent.addPeer").last?[RemoteMethods.internetOnly] == true)
    _ = try await connection.call("torrent.addPeer", ["id": "a", "host": "fd5c:1e2f:9a3b::20", "port": 22])
    #expect(rig.dispatch.arguments("torrent.addPeer").last?[RemoteMethods.internetOnly] == true)
    // Other methods that name it are as limited as before.
    _ = try await connection.call("torrent.addTracker", ["id": "a", "url": "http://[fd5c:1e2f:9a3b::20]:8080/announce"])
    #expect(rig.dispatch.arguments("torrent.addTracker").last?[RemoteMethods.internetOnly] == true)
    await connection.close()
  }

  @Test func asASocketForBothKindsWritesIt() {
    let caller = RemoteAddress("192.168.1.20:50000")
    #expect(RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "::ffff:192.168.1.20", "port": 6_881], from: caller, own: []))
    #expect(RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "192.168.1.20", "port": 6_881], from: RemoteAddress("[::ffff:192.168.1.20]:5"), own: []))
    #expect(!RemoteMethods.namesItself("torrent.addTracker", ["id": "a", "host": "192.168.1.20", "port": 6_881], from: caller, own: []))
  }

  @Test func neverTheServerItself() {
    let caller = RemoteAddress("127.0.0.1:50000")
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "127.0.0.1", "port": 6_881], from: caller, own: []))
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "::1", "port": 6_881], from: RemoteAddress("[::1]:50000"), own: []))
    // A connection that seems to come from one of the server's own addresses, such as through a proxy on it.
    let own = [Self.interface("192.168.1.5", prefix: 24)]
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "192.168.1.5", "port": 6_881], from: RemoteAddress("192.168.1.5:40000"), own: own))
    #expect(RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "192.168.1.9", "port": 6_881], from: RemoteAddress("192.168.1.9:40000"), own: own))
    // Without an address of the connection, or with a name, there's nothing to compare.
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "192.168.1.9", "port": 6_881], from: nil, own: own))
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "phone.local", "port": 6_881], from: RemoteAddress("192.168.1.9:40000"), own: own))
    #expect(!RemoteMethods.namesItself("torrent.addPeer", ["id": "a", "host": "192.168.1.9", "port": 70_000], from: RemoteAddress("192.168.1.9:40000"), own: own))
  }

  @Test func theDevicesAddressNextToTheServer() {
    let interfaces = [
      Self.interface("127.0.0.1", prefix: 8), Self.interface("fe80::1", prefix: 64), Self.interface("10.0.0.7", prefix: 8),
      Self.interface("192.168.1.20", prefix: 24), Self.interface("100.101.102.103", prefix: 32), Self.interface("2001:db8:1:2::20", prefix: 64),
    ]
    func toward(_ address: String) -> String? { OwnPeer.address(toward: [.address(RemoteAddress(address)!)], interfaces: interfaces) }
    #expect(toward("192.168.1.5:7443") == "192.168.1.20")
    #expect(toward("10.1.2.3:7443") == "10.0.0.7")
    // Tailscale's addresses each stand alone.
    #expect(toward("100.64.0.9:7443") == "100.101.102.103")
    #expect(toward("[2001:db8:1:2::5]:7443") == "2001:db8:1:2::20")
    // A server far away, or one found only by its name, has no address of this device's next to it.
    #expect(toward("203.0.113.9:7443") == nil)
    #expect(OwnPeer.address(toward: [.service(name: "Mac mini", domain: "local.")], interfaces: interfaces) == nil)
  }

  /// Android's app reports this phone's addresses with its network (`app.network`), since the engine doesn't read them there itself.
  @Test func readsTheAddressesThatAndroidReports() {
    #expect(LocalNetwork.Interface(written: "192.168.1.20/24") == Self.interface("192.168.1.20", prefix: 24))
    #expect(LocalNetwork.Interface(written: "fd5c:1e2f:9a3b::20/64") == Self.interface("fd5c:1e2f:9a3b::20", prefix: 64))
    #expect(LocalNetwork.Interface(written: "100.101.102.103/32") == Self.interface("100.101.102.103", prefix: 32))
    let wrong = [
      "192.168.1.20", "192.168.1.20/33", "192.168.1.20/-1", "192.168.1.20/ 24", "192.168.1.20/24/8", "fd00::1/129", "/24", "phone.local/24",
      "fe80::1%wlan0/64", "", String(repeating: "1", count: 80) + "/8",
    ]
    for text in wrong { #expect(LocalNetwork.Interface(written: text) == nil, "\(text)") }

    // At most 32 are read, and what isn't an address is left out.
    OwnPeer.report(addresses: ["192.168.1.20/24", "nonsense", "fd5c:1e2f:9a3b::20/64"] + Array(repeating: "10.0.0.7/8", count: 40))
    let reported = OwnPeer.reported.withLock { $0 }
    #expect(reported.count == 31)
    #expect(OwnPeer.address(toward: [.address(RemoteAddress("192.168.1.5:7443")!)], interfaces: reported) == "192.168.1.20")
    #expect(OwnPeer.address(toward: [.address(RemoteAddress("[fd5c:1e2f:9a3b::5]:7443")!)], interfaces: reported) == "fd5c:1e2f:9a3b::20")
    // Without a network, none.
    OwnPeer.report(addresses: [])
    #expect(OwnPeer.reported.withLock { $0 }.isEmpty)
  }
}
