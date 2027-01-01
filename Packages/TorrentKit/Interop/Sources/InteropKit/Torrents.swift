import Foundation
import TorrentCore

/// Changes to a torrent file that leave its info dictionary, and so its hash, exactly as it was.
public enum Torrents {
  /// The same torrent with other web seeds (BEP 19 `url-list`). Swirl on the Mac and the clients in the network reach the
  /// web server at different addresses, so each gets a copy of its own.
  public static func withWebSeeds(_ torrent: Data, _ urls: [String]) throws -> Data {
    let decoded = try Bencode.decode(torrent, capturingRawValueOf: "info")
    guard var root = decoded.value.dictionary, let info = decoded.raw else { throw InteropError.io("Not a torrent file") }
    root[Data("info".utf8)] = nil
    root[Data("url-list".utf8)] = urls.isEmpty ? nil : .list(urls.map(BencodeValue.string))
    // The info dictionary goes back byte for byte, at its place in the sorted keys.
    var output = Data("d".utf8)
    var keys = Array(root.keys)
    keys.append(Data("info".utf8))
    for key in keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
      output.append(Bencode.encode(.bytes(key)))
      output.append(key == Data("info".utf8) ? info : Bencode.encode(root[key]!))
    }
    output.append(Data("e".utf8))
    return output
  }
}
