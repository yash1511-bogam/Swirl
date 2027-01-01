import Foundation

/// The pieces a peer may ask for while it's choked (BEP 6). Every client that offers them computes the same ones, from the
/// peer's network and the info hash, so that a peer with many addresses in one network doesn't get more of them.
public enum AllowedFast {
  /// How many BEP 6 suggests, and how many pieces a peer may have and still count as starting.
  public static let count = 10

  /// The set in BEP 6's order, at most `count` pieces and never more than the torrent has.
  /// - Parameters:
  ///   - address: The peer's address as 4 bytes, or 16 for IPv6. An IPv4 address inside IPv6 counts as IPv4.
  ///   - infoHash: The 20 bytes of the handshake.
  public static func pieces(count: Int = AllowedFast.count, pieceCount: Int, infoHash: Data, address: [UInt8]) -> [Int] {
    let wanted = min(count, pieceCount)
    guard wanted > 0, infoHash.count == 20 else { return [] }
    var x: Data
    if let ipv4 = ipv4(address) {
      // The three bytes of the network, as BEP 6 says.
      x = Data([ipv4[0], ipv4[1], ipv4[2], 0])
    } else if address.count == 16 {
      // BEP 6 has nothing for IPv6. A site's network is its first six bytes, as IPv4's is its first three.
      x = Data(address.prefix(6))
    } else {
      return []
    }
    x.append(infoHash)
    var set: [Int] = [], seen = Set<Int>()
    let size = UInt32(clamping: pieceCount)
    // Each round adds a new piece with a likelihood of at least 1 - wanted / pieceCount, so this many always do.
    for _ in 0..<10_000 where set.count < wanted {
      x = Hashing.sha1(x)
      let bytes = [UInt8](x)
      for i in 0..<5 where set.count < wanted {
        let j = i * 4
        let y = UInt32(bytes[j]) << 24 | UInt32(bytes[j + 1]) << 16 | UInt32(bytes[j + 2]) << 8 | UInt32(bytes[j + 3])
        let index = Int(y % size)
        if seen.insert(index).inserted { set.append(index) }
      }
    }
    return set
  }

  private static func ipv4(_ address: [UInt8]) -> [UInt8]? {
    if address.count == 4 { return address }
    guard address.count == 16, address[0..<10].allSatisfy({ $0 == 0 }), address[10] == 0xFF, address[11] == 0xFF else { return nil }
    return Array(address[12..<16])
  }
}
