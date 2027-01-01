import Foundation
import Testing
@testable import TorrentEngine

/// What anyone in the home network can send to Local Peer Discovery's port: announcements that are too long, not text, not
/// BEP 14's, with ports that aren't ones, too many or broken info hashes, lines past the ones that are read, or this device's
/// own cookie. None of them makes a peer, or more than the limits allow.
@Suite("Damaged announcements of Local Peer Discovery", .timeLimit(.minutes(1)))
struct HostileDiscoveryTests {
  let sender = PeerAddress(host: "192.168.1.20", port: 6771)
  let hash = "c12fe1c06bba254a9dc9f519b335aa7c1367a88a"

  func read(_ text: String, from sender: PeerAddress? = nil) -> (hashes: [Data], peer: PeerAddress)? {
    LocalPeerDiscovery.read(Data(text.utf8), from: sender ?? self.sender, cookie: "mine")
  }

  @Test func refusesWhatIsntAnAnnouncement() {
    let good = "BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n\r\n"
    #expect(read(good) != nil)
    // Too long, not BEP 14's, and not text.
    #expect(read(good + String(repeating: "X-Pad: y\r\n", count: 210)) == nil)
    #expect(read("NOTIFY * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n\r\n") == nil)
    #expect(read(" " + good) == nil)
    #expect(LocalPeerDiscovery.read(Data([0xFF, 0xFE]) + Data(good.utf8), from: sender, cookie: "mine") == nil)
    #expect(LocalPeerDiscovery.read(Data("BT-SEARCH".utf8) + Data([0xC3, 0x28]) + Data(good.utf8.dropFirst(9)), from: sender, cookie: "mine") == nil)
  }

  @Test(arguments: ["0", "65536", "-1", "6881x", "", "0x1AE1", "99999999999999999999"])
  func refusesPortsThatArentOnes(port: String) {
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: \(port)\r\nInfohash: \(hash)\r\n\r\n") == nil)
  }

  @Test func takesInfoHashesWithinTheirLimits() throws {
    // Thirty-four different ones, one of them twice in other letters, and some that can't be one, within the 2 KB that are read.
    let many = (0..<33).map { "Infohash: " + String(repeating: "0", count: 36) + String($0 + 0x1000, radix: 16) + "\r\n" }.joined()
    let broken = "Infohash: \(hash.prefix(39))\r\nInfohash: \(hash)00\r\nInfohash: zz\(hash.dropFirst(2))\r\nInfohash: \(hash.uppercased())\r\n"
    let found = try #require(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n" + broken + many + "\r\n"))
    #expect(found.hashes.count == LocalPeerDiscovery.hashesTaken)
    #expect(Set(found.hashes).count == found.hashes.count)
    #expect(found.hashes.allSatisfy { $0.count == 20 })
    #expect(found.hashes.first == Data(hexString: hash))
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\n" + broken.replacingOccurrences(of: "Infohash: \(hash.uppercased())\r\n", with: "") + "\r\n") == nil)
  }

  @Test func readsOnlyTheFirstLines() {
    // A port after 64 lines isn't read, and neither is a cookie there.
    let padding = String(repeating: "X-Pad: y\r\n", count: 70)
    #expect(read("BT-SEARCH * HTTP/1.1\r\n" + padding + "Port: 6881\r\nInfohash: \(hash)\r\n\r\n") == nil)
    let late = read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n" + String(repeating: "X-Pad: y\r\n", count: 62) + "cookie: mine\r\n\r\n")
    #expect(late != nil)
  }

  @Test func neverTakesItsOwnOrNamesAnotherPeer() throws {
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\ncookie: mine\r\n\r\n") == nil)
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\ncookie: mine \r\n\r\n") == nil)
    // The peer is always at the sender's address, whatever the message says, and only one that can be a peer.
    let found = try #require(read("BT-SEARCH * HTTP/1.1\r\nHost: 203.0.113.9:6771\r\nPort: 6881\r\nInfohash: \(hash)\r\n\r\n"))
    #expect(found.peer == PeerAddress(host: "192.168.1.20", port: 6881))
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n\r\n", from: PeerAddress(host: "0.0.0.0", port: 6771)) == nil)
    #expect(read("BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\n\r\n", from: PeerAddress(host: "239.192.152.143", port: 6771)) == nil)
  }

  @Test func onlyNearbySendersCount() throws {
    let networks = Set([NetworkKey("2001:db8:1::1")].compactMap { $0 })
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "192.168.1.20", port: 6771), networks))
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "fe80::1", port: 6771), networks))
    #expect(LocalPeerDiscovery.isNearby(PeerAddress(host: "2001:db8:1::77", port: 6771), networks))
    #expect(!LocalPeerDiscovery.isNearby(PeerAddress(host: "2001:db8:2::77", port: 6771), networks))
    #expect(!LocalPeerDiscovery.isNearby(PeerAddress(host: "203.0.113.9", port: 6771), networks))
    #expect(!LocalPeerDiscovery.isNearby(PeerAddress(host: "not an address", port: 6771), networks))
  }
}
