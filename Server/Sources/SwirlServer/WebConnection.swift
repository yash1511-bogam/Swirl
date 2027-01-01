import Foundation
import CLinux
import Glibc
import RemoteKit
import ServerCore
import ServerWeb
import Synchronization

/// An answer of the web port, written out by the connection, which knows whether it stays open.
struct WebAnswer: Sendable {
  var status: Int
  var type: String?
  var body = Data()
  var cache = "no-store"
  /// Lines such as "ETag: …" or "Set-Cookie: …", which the server makes itself.
  var headers: [String] = []
  /// The Host the request was allowed for, which the policy names for the socket.
  var host: String?
  /// Whether the connection has to end after it, such as when a body wasn't read.
  var closes = false

  func bytes(keepsOpen: Bool, isHead: Bool) -> Data {
    let hasBody = status != 204 && status != 304
    var data = Self.head(status: status, type: type, length: hasBody ? body.count : nil, cache: cache, headers: headers, host: host, keepsOpen: keepsOpen && !closes)
    if hasBody, !isHead { data.append(body) }
    return data
  }

  /// The head of an answer with every header of "Headers" in Docs/REMOTE.md.
  static func head(status: Int, type: String?, length: Int?, cache: String, headers: [String], host: String?, keepsOpen: Bool) -> Data {
    var text = "HTTP/1.1 \(status) \(reason(status))\r\n"
    if let type { text += "Content-Type: \(type)\r\n" }
    if let length { text += "Content-Length: \(length)\r\n" }
    for (name, value) in WebGuard.pageHeaders(host: host).sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
    text += "Cache-Control: \(cache)\r\n"
    for line in headers where !line.contains("\r") && !line.contains("\n") { text += line + "\r\n" }
    text += keepsOpen ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
    return Data(text.utf8)
  }

  static func json(_ status: Int, _ value: JSONValue, host: String?, headers: [String] = []) -> WebAnswer {
    WebAnswer(status: status, type: "application/json", body: value.serialized, headers: headers, host: host)
  }

  /// `{"error": {"code", "message"}}`, with `retryAfter` and `Retry-After` for a wait.
  static func error(_ status: Int, _ code: String, _ message: String, host: String?, retryAfter: Int? = nil, headers: [String] = [], closes: Bool = false) -> WebAnswer {
    var members: [String: JSONValue] = ["code": .string(code), "message": .string(message)]
    var lines = headers
    if let retryAfter {
      members["retryAfter"] = .integer(Int64(retryAfter))
      lines.append("Retry-After: \(retryAfter)")
    }
    var answer = json(status, .object(["error": .object(members)]), host: host, headers: lines)
    answer.closes = closes
    return answer
  }

  static func reason(_ status: Int) -> String {
    switch status {
    case 101: "Switching Protocols"
    case 200: "OK"
    case 204: "No Content"
    case 206: "Partial Content"
    case 304: "Not Modified"
    case 400: "Bad Request"
    case 401: "Unauthorized"
    case 403: "Forbidden"
    case 404: "Not Found"
    case 405: "Method Not Allowed"
    case 413: "Content Too Large"
    case 416: "Range Not Satisfiable"
    case 426: "Upgrade Required"
    case 429: "Too Many Requests"
    case 431: "Request Header Fields Too Large"
    case 500: "Internal Server Error"
    case 502: "Bad Gateway"
    case 503: "Service Unavailable"
    case 505: "HTTP Version Not Supported"
    default: "Status"
    }
  }
}

/// What the page does with a request.
enum WebOutcome: Sendable {
  case answer(WebAnswer)
  /// The socket, for a session: the answer to the upgrade, and the link that `RemoteServer` then serves.
  case socket(WebSocketStart)
  /// A file of the server that plays, for a session.
  case play(WebPlayStart)
}

struct WebSocketStart: Sendable {
  let person: Int
  let server: RemoteServer
  let facts: LinkFacts
  /// The SHA-256 of the session's cookie.
  let session: Data
  /// `101 Switching Protocols`.
  let response: Data
}

struct WebPlayStart: Sendable {
  let head: HTTPRequestHead
  /// The browser's address, for the guesses of secrets. Never written anywhere.
  let peer: String
  let host: String
  /// Where the file plays from: the streaming address's own handling.
  let server: any ServerHost
}

/// Reads a browser's connection, one read at a time: a read that takes longer than it may closes the connection, and one that
/// waits while an answer goes out says when the browser left, without losing what it reads, which the next read gets.
final class WebReader: Sendable {
  let stream: SocketStream
  private let pending = Mutex<Task<Data?, Never>?>(nil)
  private let gone = Mutex(false)

  init(_ stream: SocketStream) { self.stream = stream }

  /// Whether the connection is over: the browser closed it, or it broke.
  var isGone: Bool { gone.withLock { $0 } }

  private func read() -> Task<Data?, Never> {
    pending.withLock { current -> Task<Data?, Never> in
      if let current { return current }
      let made = Task { [self] () -> Data? in
        do {
          return try await stream.receive(maximum: 64 << 10)
        } catch {
          gone.withLock { $0 = true }
          return nil
        }
      }
      current = made
      return made
    }
  }

  /// The next bytes, or nil once the connection is over. When nothing comes within `seconds`, the connection is closed.
  func next(within seconds: Double) async -> Data? {
    let task = read()
    let stream = self.stream
    let timer = Task {
      guard (try? await Task.sleep(for: .seconds(max(seconds, 0.001)))) != nil else { return }
      stream.close()
    }
    let data = await task.value
    timer.cancel()
    pending.withLock { current in
      if current == task { current = nil }
    }
    return data
  }

  /// Starts reading ahead while an answer goes out, so that `isGone` turns true when the browser leaves.
  func watch() { _ = read() }
}

/// One browser's connection to the web port (Docs/REMOTE.md, "Where it's reached"): HTTP/1.1 requests one after another while
/// it's kept open, and perhaps the socket at the end. Every read has a time limit, and so have a whole head and a whole body,
/// so nobody keeps a connection by sending slowly; heads have ServerCore's limits for their size and number of headers.
enum WebConnection {
  /// From the first byte of a head to its end, and for a body.
  static let headTime: Double = 10
  /// For the first request after the handshake.
  static let firstTime: Double = 10
  /// Between requests on a connection that's kept open.
  static let idleTime: Double = 30
  static let requests = 1_000

  static func serve(_ stream: SocketStream, page: WebPage) async {
    let reader = WebReader(stream)
    var buffer: [UInt8] = []
    for count in 0..<requests {
      let head: HTTPRequestHead
      switch await readHead(&buffer, reader, isFirst: count == 0) {
      case .closed: return stream.close()
      case .refused(let status):
        let answer = WebAnswer.error(status, status == 431 ? "tooLarge" : "invalid", "That isn't a request the page sends.", host: nil, closes: true)
        return stream.finish(with: answer.bytes(keepsOpen: false, isHead: false))
      case .head(let read): head = read
      }
      let isHead = head.method == "HEAD"
      let keepsOpen = WebRules.keepsOpen(head.headers) && count < requests - 1
      let body: Data
      switch WebRules.body(head.headers) {
      case .none: body = Data()
      case .length(let length):
        guard let read = await readBody(&buffer, length: length, reader) else { return stream.close() }
        body = read
      case .tooLarge:
        let answer = WebAnswer.error(413, "tooLarge", "Requests have at most 64 KB.", host: nil, closes: true)
        return stream.finish(with: answer.bytes(keepsOpen: false, isHead: isHead))
      case .invalid:
        let answer = WebAnswer.error(400, "invalid", "The length of the body isn't one the page sends.", host: nil, closes: true)
        return stream.finish(with: answer.bytes(keepsOpen: false, isHead: isHead))
      }
      switch await page.handle(head, body: body, peer: stream.address) {
      case .answer(let answer):
        let staysOpen = keepsOpen && !answer.closes
        guard staysOpen else { return stream.finish(with: answer.bytes(keepsOpen: false, isHead: isHead)) }
        stream.send(answer.bytes(keepsOpen: true, isHead: isHead))
      case .socket(let start):
        stream.send(start.response)
        // What the browser sent after the upgrade belongs to the socket already.
        let link = WebSocketLink(stream: stream, reader: reader, leftover: Data(buffer), facts: start.facts, person: start.person, session: start.session)
        guard await page.opened(link) else { return link.end(.expired) }
        await start.server.accept(link)
        await link.closed()
        await page.closed(link)
        return
      case .play(let start):
        guard await WebPlay.relay(start, stream: stream, reader: reader, keepsOpen: keepsOpen) else { return stream.finish(with: Data()) }
      }
    }
    stream.finish(with: Data())
  }

  private enum Head {
    case head(HTTPRequestHead)
    case refused(Int)
    case closed
  }

  private static func readHead(_ buffer: inout [UInt8], _ reader: WebReader, isFirst: Bool) async -> Head {
    var deadline: ContinuousClock.Instant? = buffer.isEmpty ? nil : ContinuousClock.now + .seconds(headTime)
    while true {
      do {
        if let parsed = try HTTPRequestHead.parse(buffer) {
          buffer.removeFirst(parsed.length)
          return .head(parsed.head)
        }
      } catch HTTPRequestHead.Problem.tooLarge {
        return .refused(431)
      } catch HTTPRequestHead.Problem.version {
        return .refused(505)
      } catch {
        return .refused(400)
      }
      let wait = deadline.map { seconds(until: $0) } ?? (isFirst ? firstTime : idleTime)
      guard wait > 0, let data = await reader.next(within: wait) else { return .closed }
      if deadline == nil { deadline = ContinuousClock.now + .seconds(headTime) }
      buffer.append(contentsOf: data)
    }
  }

  private static func readBody(_ buffer: inout [UInt8], length: Int, _ reader: WebReader) async -> Data? {
    let deadline = ContinuousClock.now + .seconds(headTime)
    while buffer.count < length {
      let wait = seconds(until: deadline)
      guard wait > 0, let data = await reader.next(within: wait) else { return nil }
      buffer.append(contentsOf: data)
    }
    let body = Data(buffer[..<length])
    buffer.removeFirst(length)
    return body
  }

  static func seconds(until deadline: ContinuousClock.Instant) -> Double {
    let left = ContinuousClock.now.duration(to: deadline)
    return Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18
  }
}

/// Playing a file of the server on the web port (Docs/REMOTE.md, "Playing"). The streaming address's own handling
/// (`ServerHost.play`, which also converts) writes its answer into one end of a pair of sockets; this passes it on with the web
/// port's headers, over TLS, as fast as the browser takes it, and stops as soon as the browser leaves.
enum WebPlay {
  /// Whether the connection can go on with another request.
  static func relay(_ start: WebPlayStart, stream: SocketStream, reader: WebReader, keepsOpen: Bool) async -> Bool {
    let isHead = start.head.method == "HEAD"
    var ends: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &ends) == 0 else {
      stream.send(WebAnswer.error(503, "busy", "The server can't play this now.", host: start.host).bytes(keepsOpen: false, isHead: isHead))
      return false
    }
    let inside = ends[0], outside = ends[1]
    // The engine may wait two minutes for the pieces under the read head before it answers.
    Posix.timeouts(outside, receive: 180, send: 30)
    Posix.timeouts(inside, receive: 30, send: 60)
    let head = start.head, peer = start.peer, supervisor = start.server
    Task {
      await supervisor.play(head, peer: peer, to: inside)
      close(inside)
    }
    reader.watch()
    let staysOpen = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      let thread = Thread {
        continuation.resume(returning: pass(outside, to: stream, reader: reader, host: start.host, isHead: isHead, keepsOpen: keepsOpen))
      }
      thread.stackSize = 512 << 10
      thread.start()
    }
    // Whatever still writes into the other end now fails, and stops.
    close(outside)
    return staysOpen
  }

  /// On a thread of its own: the answer's head again with the page's headers, then its bytes.
  private static func pass(_ source: Int32, to stream: SocketStream, reader: WebReader, host: String, isHead: Bool, keepsOpen: Bool) -> Bool {
    var bytes: [UInt8] = []
    var end: Int?
    while end == nil {
      guard bytes.count <= 16 << 10, let data = Posix.read(source, limit: 16 << 10) else {
        stream.send(WebAnswer.error(502, "failed", "The engine didn't answer.", host: host).bytes(keepsOpen: false, isHead: isHead))
        return false
      }
      bytes.append(contentsOf: data)
      end = Self.end(of: bytes)
    }
    guard let end else { return false }
    let lines = String(decoding: bytes[..<end], as: UTF8.self).components(separatedBy: "\r\n")
    let status = lines.first.flatMap { line in line.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap { Int($0) } }
    guard let status, (200...599).contains(status) else {
      stream.send(WebAnswer.error(502, "failed", "The engine's answer can't be read.", host: host).bytes(keepsOpen: false, isHead: isHead))
      return false
    }
    var type: String?
    var length: Int?
    var kept: [String] = []
    var isChunked = false
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      guard value.utf8.count <= 256, value.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { continue }
      switch name {
      case "content-type": type = value
      case "content-length": length = Int(value)
      case "content-range": kept.append("Content-Range: \(value)")
      case "accept-ranges": kept.append("Accept-Ranges: \(value)")
      case "transfer-encoding":
        isChunked = true
        kept.append("Transfer-Encoding: \(value)")
      default: break
      }
    }
    // A length that's known lets the connection go on; a conversion, which has none, ends it.
    let staysOpen = keepsOpen && length != nil && !isChunked
    let hasBody = !isHead && status != 204 && status != 304
    stream.send(
      WebAnswer.head(status: status, type: type, length: isChunked ? nil : length, cache: "no-store", headers: kept, host: host, keepsOpen: staysOpen))
    guard hasBody else { return staysOpen }
    var left = length.map { max($0, 0) }
    var piece = Data(bytes[(end + 4)...])
    while true {
      if let remaining = left, piece.count > remaining { piece = piece.prefix(remaining) }
      if !piece.isEmpty {
        guard push(piece, to: stream, reader: reader) else { return false }
        if let remaining = left { left = remaining - piece.count }
      }
      if left == 0 { return staysOpen }
      guard let data = Posix.read(source, limit: 256 << 10) else {
        // Without a length the answer ends with the connection, after its last bytes went out.
        if left == nil { drain(stream, reader: reader) }
        return false
      }
      piece = data
    }
  }

  /// Waits while what was sent is still on its way, at most a minute, and not once the browser left.
  private static func drain(_ stream: SocketStream, reader: WebReader) {
    var waited = 0
    while stream.pendingBytes > 0, !reader.isGone, waited < 60_000 {
      usleep(5_000)
      waited += 5
    }
  }

  /// Sends a piece, and waits while more than 4 MB haven't gone out: at most a minute, and not once the browser left.
  private static func push(_ piece: Data, to stream: SocketStream, reader: WebReader) -> Bool {
    stream.send(piece)
    var waited = 0
    while stream.pendingBytes > 4 << 20 {
      guard !reader.isGone, waited < 60_000 else { return false }
      usleep(5_000)
      waited += 5
    }
    return !reader.isGone
  }

  private static func end(of bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(bytes.count - 4) where bytes[index] == 0x0D && bytes[index + 1] == 0x0A && bytes[index + 2] == 0x0D && bytes[index + 3] == 0x0A {
      return index
    }
    return nil
  }
}
