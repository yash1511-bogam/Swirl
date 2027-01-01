import BenchKit
import BenchSwarm
import CryptoKit
import Foundation
import Synchronization

/// A web server on this Mac's loopback interface for the web downloads: one file, made from a seed as the torrents'
/// content is, with ranges as RFC 9110 has them, and each connection held to a speed of its own, as many servers hold
/// theirs. That's what makes several connections faster than one, for Swirl and aria2 alike.
///
/// `goQuiet()` is what a network that's gone does to the connections that went over it: not another byte arrives on them,
/// nothing says they ended, and what's asked over them gets no answer. New connections are answered again.
public final class WebServer: Sendable {
  public let port: UInt16
  public let size: Int64
  public let path = "/file.bin"
  private let content: ContentGenerator
  private let rate: Int?
  private let listener: Socket

  private struct State {
    /// Goes up with every `goQuiet()`. A response that began before stops sending.
    var era = 0
    var open: [ObjectIdentifier: Socket] = [:]
    var requests = 0
    var served: Int64 = 0
    /// When the network last went away, and what was served when, twenty times a second.
    var quietAt: UInt64?
    var samples: [(time: UInt64, served: Int64)] = []
    var isClosed = false
  }

  private let state = Mutex(State())

  /// - Parameter rate: Bytes per second for each connection, or nil for as fast as this Mac goes.
  public init(size: Int64, seed: UInt64, rate: Int?) throws {
    self.size = size
    self.rate = rate
    content = ContentGenerator(kind: .random, seed: seed, path: ["web", "file.bin"])
    let (socket, port) = try Socket.listen(backlog: 128)
    listener = socket
    self.port = port
    let thread = Thread { [self] in acceptAll() }
    thread.name = "Swirl.bench.web"
    thread.start()
    let sampler = Thread { [self] in
      while true {
        let isClosed = state.withLock { state -> Bool in
          // An hour of samples at most.
          if !state.isClosed, state.samples.count < 72_000 { state.samples.append((Monotonic.now, state.served)) }
          return state.isClosed
        }
        if isClosed { return }
        Thread.sleep(forTimeInterval: 0.05)
      }
    }
    sampler.name = "Swirl.bench.web.sampler"
    sampler.start()
  }

  public var url: URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
  /// Asking for it is what makes the server go quiet, so that the engine's process can say when its network changes.
  public var quietURL: URL { URL(string: "http://127.0.0.1:\(port)/quiet")! }

  /// Requests that got an answer, and bytes of the file that were sent.
  public var counts: (requests: Int, served: Int64) { state.withLock { ($0.requests, $0.served) } }

  /// The bytes of the file at `offset`, as they're served.
  public func bytes(at offset: Int64, count: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { content.fill($0, at: offset) }
    return data
  }

  public func goQuiet() {
    state.withLock { state in
      state.era += 1
      state.quietAt = Monotonic.now
    }
  }

  /// Seconds from the moment the network went away until the server sent at half the speed again that it had in the two
  /// seconds before, over a quarter of a second. Nil if it never went away, or never got that fast again.
  public func recoveryTime() -> Double? {
    let (quietAt, samples) = state.withLock { ($0.quietAt, $0.samples) }
    guard let quietAt, let start = samples.firstIndex(where: { $0.time >= quietAt }), start > 0 else { return nil }
    let earlier = samples.last { $0.time <= quietAt - min(quietAt, 2_000_000_000) } ?? samples[0]
    let before = samples[start - 1]
    let seconds = Monotonic.seconds(from: earlier.time, to: before.time)
    guard seconds > 0.5 else { return nil }
    let speed = Double(before.served - earlier.served) / seconds
    guard speed > 0 else { return nil }
    for index in start..<samples.count {
      guard let end = samples[index...].first(where: { $0.time >= samples[index].time + 250_000_000 }) else { return nil }
      let rate = Double(end.served - samples[index].served) / Monotonic.seconds(from: samples[index].time, to: end.time)
      if rate >= speed / 2 { return Monotonic.seconds(from: quietAt, to: samples[index].time) }
    }
    return nil
  }

  /// The file's SHA-256, in hexadecimal, made the way it's served.
  public func sha256() -> String {
    var hasher = SHA256()
    var offset: Int64 = 0
    while offset < size {
      let count = Int(min(Int64(4 << 20), size - offset))
      hasher.update(data: bytes(at: offset, count: count))
      offset += Int64(count)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// The SHA-256 of a file on the disk, in hexadecimal, read a part at a time. Nil if it can't be read.
  public static func sha256(of file: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while let data = try? handle.read(upToCount: 4 << 20), !data.isEmpty { hasher.update(data: data) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  public func close() {
    listener.close()
    let open = state.withLock { state -> [Socket] in
      defer { state.open = [:] }
      state.isClosed = true
      return Array(state.open.values)
    }
    for socket in open { socket.close() }
  }

  // MARK: Serving

  private func acceptAll() {
    while let socket = listener.accept() {
      state.withLock { $0.open[ObjectIdentifier(socket)] = socket }
      let thread = Thread { [self] in
        serve(socket)
        state.withLock { _ = $0.open.removeValue(forKey: ObjectIdentifier(socket)) }
        socket.close()
      }
      thread.name = "Swirl.bench.web.connection"
      thread.start()
    }
  }

  struct Request: Equatable {
    var method: String
    var path: String
    /// The first and the last byte asked for, or nil for all of it.
    var range: (first: Int64, last: Int64?)?

    static func == (a: Request, b: Request) -> Bool {
      a.method == b.method && a.path == b.path && a.range?.first == b.range?.first && a.range?.last == b.range?.last
    }
  }

  /// The head of a request, read strictly: a method, a path, and at most one range of bytes.
  static func parse(_ head: String) -> Request? {
    let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
    guard let first = lines.first else { return nil }
    let parts = first.split(separator: " ")
    guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
    var request = Request(method: String(parts[0]), path: String(parts[1]), range: nil)
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      guard name == "range" else { continue }
      guard value.hasPrefix("bytes="), !value.contains(",") else { return nil }
      let bounds = value.dropFirst("bytes=".count).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
      guard bounds.count == 2, let start = Int64(bounds[0]), start >= 0 else { return nil }
      let end = bounds[1].isEmpty ? nil : Int64(bounds[1])
      if !bounds[1].isEmpty, end == nil { return nil }
      request.range = (start, end)
    }
    return request
  }

  private func serve(_ socket: Socket) {
    socket.setReadTimeout(seconds: 60)
    // Everything that went over the network before it changed is gone: also what this connection would be asked next.
    let born = state.withLock { $0.era }
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 16_384)
    while true {
      // One request after the other on the same connection, as HTTP/1.1 keeps it open.
      var head: String?
      while head == nil {
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
          head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
          buffer.removeSubrange(..<end.upperBound)
          break
        }
        guard buffer.count < 16_384 else { return }
        let count = chunk.withUnsafeMutableBytes { socket.receive(into: $0) }
        guard count > 0 else { return }
        buffer.append(contentsOf: chunk[0..<count])
      }
      guard let head, let request = Self.parse(head) else { return reply(socket, status: "400 Bad Request") }
      if request.path == "/quiet" {
        goQuiet()
        return reply(socket, status: "204 No Content")
      }
      guard state.withLock({ $0.era }) == born else {
        _ = waitForTheEnd(socket)
        return
      }
      guard request.path == path, request.method == "GET" || request.method == "HEAD" else { return reply(socket, status: "404 Not Found") }
      state.withLock { $0.requests += 1 }
      let era = born
      var first: Int64 = 0, last = size - 1
      var status = "200 OK"
      if let range = request.range {
        guard range.first < size else { return reply(socket, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n") }
        first = range.first
        last = min(range.last ?? size - 1, size - 1)
        guard last >= first else { return reply(socket, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n") }
        status = "206 Partial Content"
      }
      let length = last - first + 1
      var header = "HTTP/1.1 \(status)\r\nContent-Length: \(length)\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\n"
      header += "ETag: \"swirl-bench-\(size)\"\r\nLast-Modified: Thu, 01 Jan 2026 00:00:00 GMT\r\n"
      if request.range != nil { header += "Content-Range: bytes \(first)-\(last)/\(size)\r\n" }
      header += "\r\n"
      guard socket.send(Array(header.utf8)) else { return }
      if request.method == "HEAD" { continue }
      guard send(socket, from: first, length: length, era: era) else { return }
    }
  }

  /// Sends a part of the file at the connection's speed. False once the connection is gone, or went quiet.
  private func send(_ socket: Socket, from first: Int64, length: Int64, era: Int) -> Bool {
    let piece = 65_536
    let started = Monotonic.now
    var sent: Int64 = 0
    var block = Data(count: piece)
    while sent < length {
      // A network that's gone: the connection stays, and nothing more comes over it.
      if state.withLock({ $0.era }) != era { return waitForTheEnd(socket) }
      let count = Int(min(Int64(piece), length - sent))
      block.withUnsafeMutableBytes { content.fill(UnsafeMutableRawBufferPointer(rebasing: $0[0..<count]), at: first + sent) }
      let isSent = block.withUnsafeBytes { socket.send(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
      guard isSent else { return false }
      sent += Int64(count)
      state.withLock { $0.served += Int64(count) }
      if let rate {
        // Ahead of the connection's speed, it waits until it isn't.
        let due = Double(sent) / Double(rate)
        let ahead = due - Monotonic.seconds(from: started, to: Monotonic.now)
        if ahead > 0 { Thread.sleep(forTimeInterval: ahead) }
      }
    }
    return true
  }

  /// Reads and drops what comes until the other side closes, which is all a connection over a network that's gone can do.
  private func waitForTheEnd(_ socket: Socket) -> Bool {
    var chunk = [UInt8](repeating: 0, count: 4_096)
    while chunk.withUnsafeMutableBytes({ socket.receive(into: $0) }) > 0 {}
    return false
  }

  private func reply(_ socket: Socket, status: String, extra: String = "") {
    _ = socket.send(Array("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\(extra)\r\n".utf8))
  }
}
