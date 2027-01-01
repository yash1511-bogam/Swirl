import Foundation

@testable import ServerCore

/// ServerCore's entrances for the attack tests: the heads of requests to the server's addresses. Server/ServerFuzz links this
/// file, and FuzzRegressionTests replays what once broke one of them, so both run the same code.
///
/// Each takes any bytes. What it can't read is refused, which is fine. What it reads has to hold together, and a thrown
/// `Violation` says where it doesn't: that's a finding, like a crash.
enum ServerCoreFuzz {
  typealias Parser = (name: String, maxLength: Int, seeds: @Sendable () -> [Data], run: @Sendable (Data) throws -> Void)

  struct Violation: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static let parsers: [Parser] = [("request-head", 1 << 14, { headSeeds }, { try head($0) })]

  /// A request's head as the status, streaming, web and compatibility addresses read it: again with every read, which the first
  /// byte sizes, until it's whole. It's waited for only while it's shorter than 8 KB and has no end. What's taken ends at the
  /// first empty line, has a method of capitals, a path from "/" without its query, at most 64 headers by lowercase names whose
  /// values have no line breaks, and at most 16 fields of a query; and what comes after the head changes nothing of it.
  static func head(_ input: Data) throws {
    guard let first = input.first else { return }
    let bytes = [UInt8](input.dropFirst())
    // At most 64 reads, as a socket's are seldom smaller.
    let step = max(1 + Int(first) * 3, bytes.count / 64)
    var length = 0
    while length < bytes.count {
      length = min(length + step, bytes.count)
      let part = Array(bytes[..<length])
      let parsed: (head: HTTPRequestHead, length: Int)?
      do {
        parsed = try HTTPRequestHead.parse(part)
      } catch let problem as HTTPRequestHead.Problem {
        if problem == .tooLarge, end(of: part).map({ $0 <= HTTPRequestHead.maximumSize }) ?? (part.count < HTTPRequestHead.maximumSize) {
          throw Violation("a head of \(part.count) bytes that fits was refused as too large")
        }
        return
      }
      guard let parsed else {
        guard end(of: part) == nil, part.count < HTTPRequestHead.maximumSize else { throw Violation("a head of \(part.count) bytes is still waited for") }
        continue
      }
      try check(parsed.head, length: parsed.length, of: part)
      // Whatever follows, such as a body or the next request, is no part of it.
      guard let again = try? HTTPRequestHead.parse(part + Array("GET / HTTP/1.1\r\n\r\n".utf8)), again.head == parsed.head, again.length == parsed.length else {
        throw Violation("what came after a head changed it")
      }
      return
    }
  }

  /// Where the first empty line begins.
  private static func end(of bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    return (0...(bytes.count - 4)).first { bytes[$0] == 0x0D && bytes[$0 + 1] == 0x0A && bytes[$0 + 2] == 0x0D && bytes[$0 + 3] == 0x0A }
  }

  private static func check(_ head: HTTPRequestHead, length: Int, of bytes: [UInt8]) throws {
    guard let end = end(of: bytes), length == end + 4, end <= HTTPRequestHead.maximumSize else {
      throw Violation("a head of \(length) bytes was taken from \(bytes.count)")
    }
    guard (1...16).contains(head.method.utf8.count), head.method.utf8.allSatisfy({ (0x41...0x5A).contains($0) }) else {
      throw Violation("the method \(head.method) was taken")
    }
    guard head.path.hasPrefix("/"), !head.path.contains("?"), head.path.utf8.count <= HTTPRequestHead.maximumTarget,
      head.path.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
    else { throw Violation("the path \(head.path) was taken") }
    let token = Set("abcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_`|~".utf8)
    guard head.headers.count <= HTTPRequestHead.maximumHeaders else { throw Violation("\(head.headers.count) headers were taken") }
    for (name, value) in head.headers {
      guard !name.isEmpty, name.utf8.allSatisfy(token.contains) else { throw Violation("a header named \(name) was taken") }
      guard !value.utf8.contains(0x0D), !value.utf8.contains(0x0A) else { throw Violation("the header \(name) was taken with a line break in it") }
    }
    guard head.query.count <= 16, head.query.keys.allSatisfy({ !$0.isEmpty }) else { throw Violation("a query of \(head.query.count) fields was taken") }
  }

  static var headSeeds: [Data] {
    let heads = [
      "GET /status HTTP/1.1\r\nHost: nas.local:7444\r\nAccept: */*\r\n\r\n",
      "POST /transmission/rpc HTTP/1.1\r\nHost: nas.local\r\nX-Transmission-Session-Id: abc\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}",
      "GET /play/1?secret=a%20b&file=2&x=+&=y&%ZZ=1 HTTP/1.0\r\nCookie: SID=1; other=2\r\nX-Forwarded-For: 192.0.2.1, 10.0.0.1\r\n\r\n",
      "GET /socket HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n",
      "GET / HTTP/2\r\n\r\n", "GET  / HTTP/1.1\r\n\r\n", "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n", "GET / HTTP/1.1\r\nFolded: a\r\n b\r\n\r\n",
      "GET / HTTP/1.1\r\nSplit: a\rb\r\n\r\n", "get / HTTP/1.1\r\n\r\n", "GET /\u{7F} HTTP/1.1\r\n\r\n",
      "GET /" + String(repeating: "a", count: 2_100) + " HTTP/1.1\r\n\r\n",
      "GET / HTTP/1.1\r\n" + String(repeating: "X-A: b\r\n", count: 70) + "\r\n",
      "GET / HTTP/1.1\r\nX-Long: " + String(repeating: "v", count: 9_000) + "\r\n\r\n",
    ]
    return heads.enumerated().map { Data([UInt8($0.offset * 37 % 256)]) + Data($0.element.utf8) } + [Data([255]) + Data(repeating: 0x41, count: 9_000)]
  }
}
