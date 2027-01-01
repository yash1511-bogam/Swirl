import Foundation
@testable import TorrentCore
@testable import TorrentEngine

extension EngineFuzz {
  // MARK: Local Peer Discovery's messages

  /// An announcement as it arrives on Local Peer Discovery's port, from a sender the first byte picks, read as the socket's
  /// handler reads it, without the network: `local-discovery` plays the same over a real multicast socket, which only `run.sh`
  /// may join. What's taken is what BEP 14 allows and no more: up to 32 info hashes of 20 bytes, each once, a port that isn't 0,
  /// the sender's own address, and never this device's own announcement, which carries its cookie. Only local addresses and
  /// the networks this device is on count, and what Swirl announces reads back as what it said.
  static func localDiscoveryMessage(_ input: Data) throws {
    guard let first = input.first else { return }
    let senders = [
      PeerAddress(host: "192.168.1.20", port: 6771), PeerAddress(host: "10.0.0.7", port: 6771), PeerAddress(host: "fe80::1c2b:3ff:fe4a:5d6e", port: 6771),
      PeerAddress(host: "203.0.113.9", port: 6771), PeerAddress(host: "2001:db8:1::5", port: 6771), PeerAddress(host: "2001:db8:2::5", port: 6771),
    ]
    let sender = senders[Int(first) % senders.count]
    let message = Data(input.dropFirst())
    let cookie = "fuzz-own"
    // The networks this device is on, as `nearbyNetworks` would find them: one of the senders' public IPv6 networks.
    let networks = Set([NetworkKey("2001:db8:1::1")].compactMap { $0 })
    let isNearby = LocalPeerDiscovery.isNearby(sender, networks)
    if !sender.isLocalNetwork, let network = NetworkKey(sender.host), !networks.contains(network), isNearby {
      throw Violation("an announcement from \(sender), which isn't nearby, would count")
    }
    if sender.isLocalNetwork, !isNearby { throw Violation("an announcement from \(sender), which is local, wouldn't count") }
    guard let found = LocalPeerDiscovery.read(message, from: sender, cookie: cookie) else { return }
    guard message.count <= LocalPeerDiscovery.largest else { throw Violation("an announcement of \(message.count) bytes was read") }
    guard !found.hashes.isEmpty, found.hashes.count <= LocalPeerDiscovery.hashesTaken, Set(found.hashes).count == found.hashes.count,
      found.hashes.allSatisfy({ $0.count == 20 })
    else { throw Violation("an announcement was taken with \(found.hashes.count) info hashes") }
    guard found.peer.host == sender.host, found.peer.port > 0, found.peer.isValidPeer else {
      throw Violation("an announcement from \(sender) named the peer \(found.peer)")
    }
    // What Swirl announces of the same reads back as it was said, and never as someone else's once it carries this cookie.
    let family: AddressFamily = sender.isIPv6 ? .ipv6 : .ipv4
    let hashes = Array(found.hashes.prefix(LocalPeerDiscovery.hashesPerMessage))
    let theirs = LocalPeerDiscovery.message(hashes, port: found.peer.port, cookie: "someone-else", family: family)
    guard let again = LocalPeerDiscovery.read(theirs, from: sender, cookie: cookie), again.hashes == hashes, again.peer == found.peer else {
      throw Violation("an announcement Swirl writes doesn't read back as what it said")
    }
    let own = LocalPeerDiscovery.message(hashes, port: found.peer.port, cookie: cookie, family: family)
    if LocalPeerDiscovery.read(own, from: sender, cookie: cookie) != nil { throw Violation("this device's own announcement was taken as a peer's") }
  }

  static var discoveryMessageSeeds: [Data] {
    let hash = "c12fe1c06bba254a9dc9f519b335aa7c1367a88a"
    let many = (0..<33).map { "infohash: " + String(repeating: "0", count: 36) + String($0 + 0x1000, radix: 16) + "\r\n" }.joined()
    // Stated as text first: with the data added to it, the list is too much for the compiler.
    let texts: [String] = [
      "BT-SEARCH * HTTP/1.1\r\nHost: [ff15::efc0:988f]:6771\r\nPort: 51413\r\nInfohash: \(hash.uppercased())\r\nInfohash: \(hash)\r\ncookie: x\r\n\r\n\r\n",
      "BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\n" + many + "\r\n", "BT-SEARCH * HTTP/1.1\r\nPort: 6881\r\nInfohash: \(hash)\r\ncookie: fuzz-own\r\n\r\n",
      "BT-SEARCH * HTTP/1.1\r\n" + String(repeating: "X-Pad: y\r\n", count: 70) + "Port: 6881\r\nInfohash: \(hash)\r\n\r\n",
      "BT-SEARCH * HTTP/1.1\nPort: 6881\nInfohash: \(hash)\n\n", "BT-SEARCH * HTTP/1.1\r\nPort:  6881 \r\nInfohash:\t\(hash) \r\n\r\n",
    ]
    let messages = discoverySeeds + texts.map { Data($0.utf8) }
    return messages.enumerated().map { Data([UInt8($0.offset % 6)]) + $0.element } + [Data([3]) + Data([0xFF, 0xFE]) + Data("BT-SEARCH".utf8)]
  }
}
