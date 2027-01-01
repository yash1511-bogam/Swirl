import Foundation
import TorrentCore

/// An HTTP tracker (BEP 3, compact peers of BEP 23) on the loopback interface. It only knows the simulated peers, and tells
/// every client about all of them. Other clients can't be handed peers directly, so it's how they find them.
struct LocalTracker: Sendable {
  let infoHashes: [Data]
  let ports: [UInt16]
  let seeds: Int
  let leechers: Int
  /// A request is a line and a few headers. Anything longer isn't one.
  static let requestLimit = 16 * 1024

  /// Answers one connection: one request, one answer, closed.
  func answer(_ socket: Socket) {
    defer { socket.close() }
    socket.setReadTimeout(seconds: 10)
    var request: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while !Self.hasEnded(request) {
      guard request.count < Self.requestLimit else { return }
      let count = buffer.withUnsafeMutableBytes { socket.receive(into: $0) }
      guard count > 0 else { return }
      request += buffer[0..<count]
    }
    let body = response(to: request)
    let header = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/plain\r\nContent-Length: \(body?.count ?? 0)\r\n"
      + "Connection: close\r\n\r\n"
    _ = socket.send(Array(header.utf8) + (body ?? []))
  }

  static func hasEnded(_ request: [UInt8]) -> Bool {
    guard request.count >= 4 else { return false }
    for index in 0...(request.count - 4) where request[index] == 13 && request[index + 1] == 10 && request[index + 2] == 13 && request[index + 3] == 10 {
      return true
    }
    return false
  }

  /// The bencoded answer to an announce, or nil for anything else.
  func response(to request: [UInt8]) -> [UInt8]? {
    guard let line = String(bytes: request.prefix { $0 != 13 && $0 != 10 }, encoding: .utf8) else { return nil }
    let parts = line.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET" else { return nil }
    let target = parts[1]
    guard let question = target.firstIndex(of: "?"), target[..<question].hasSuffix("/announce") else { return nil }
    var found: Data?
    for pair in target[target.index(after: question)...].split(separator: "&") {
      let field = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard field.count == 2, field[0] == "info_hash" else { continue }
      found = Self.percentDecoded(field[1]).map { Data($0) }
    }
    guard let infoHash = found, infoHash.count == 20 else { return Array(Bencode.encode(["failure reason": "missing info_hash"])) }
    guard infoHashes.contains(infoHash) else { return Array(Bencode.encode(["failure reason": "unknown torrent"])) }
    var peers = Data()
    for port in ports.prefix(1_000) { peers.append(contentsOf: [127, 0, 0, 1, UInt8(port >> 8), UInt8(port & 0xFF)]) }
    let answer: BencodeValue = [
      "complete": .int(seeds), "incomplete": .int(leechers), "interval": 1800, "min interval": 60, "peers": .bytes(peers),
    ]
    return Array(Bencode.encode(answer))
  }

  /// `%XX` and plain characters, as an announce's `info_hash` has them. Nil if it isn't valid.
  static func percentDecoded(_ text: Substring) -> [UInt8]? {
    var bytes: [UInt8] = []
    var iterator = text.utf8.makeIterator()
    func hex(_ byte: UInt8) -> UInt8? {
      switch byte {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
      case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
      case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
      default: nil
      }
    }
    while let byte = iterator.next() {
      guard bytes.count < 256 else { return nil }
      if byte == UInt8(ascii: "%") {
        guard let high = iterator.next().flatMap(hex), let low = iterator.next().flatMap(hex) else { return nil }
        bytes.append(high << 4 | low)
      } else if byte == UInt8(ascii: "+") {
        bytes.append(UInt8(ascii: " "))
      } else {
        bytes.append(byte)
      }
    }
    return bytes
  }
}
