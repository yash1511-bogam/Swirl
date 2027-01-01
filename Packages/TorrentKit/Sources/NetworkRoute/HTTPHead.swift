import Foundation

/// Why an HTTP message couldn't be read.
enum HTTPProblem: Error, Sendable {
  case malformed
  case tooLarge
}

/// The start of an HTTP/1.1 message (RFC 9112): what a proxy or server answers, or what a program asks the relay. It's read
/// strictly, because what's taken apart here comes from anyone: lines end with CR LF, names have no spaces, nothing is folded,
/// and there's a limit to everything.
struct HTTPHead: Sendable {
  struct Field: Sendable, Hashable {
    var name: String
    var value: String
  }

  /// Method, target and version of a request; version, status and reason of a response.
  var start: [String]
  var fields: [Field]

  static let fieldLimit = 100

  var isResponse: Bool { start.first?.hasPrefix("HTTP/1.") == true }
  /// A response's three digits.
  var status: Int? {
    guard isResponse, start.count >= 2, start[1].count == 3, start[1].allSatisfy(\.isASCII) else { return nil }
    return Int(start[1]).flatMap { (100...599).contains($0) ? $0 : nil }
  }

  func value(_ name: String) -> String? { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
  func values(_ name: String) -> [String] { fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value) }

  /// Reads everything before the empty line, which isn't part of `data`.
  static func parse(_ data: Data) throws(HTTPProblem) -> HTTPHead {
    let bytes = [UInt8](data)
    // Control characters other than tab, and a CR or LF that isn't part of a line's end, are how messages get smuggled.
    for (index, byte) in bytes.enumerated() {
      if byte == 13 {
        guard index + 1 < bytes.count, bytes[index + 1] == 10 else { throw .malformed }
      } else if byte == 10 {
        guard index > 0, bytes[index - 1] == 13 else { throw .malformed }
      } else if byte < 32 && byte != 9 || byte == 127 {
        throw .malformed
      }
    }
    let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
    guard let first = lines.first, !first.isEmpty, lines.count - 1 <= fieldLimit else { throw .malformed }
    let start = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
    guard start.count >= 2, start.allSatisfy({ !$0.contains("\t") }) else { throw .malformed }
    if !(start[0].hasPrefix("HTTP/1.")) {
      // A request has exactly three parts, and its version last.
      guard start.count == 3, start[2] == "HTTP/1.1" || start[2] == "HTTP/1.0", !start[0].isEmpty, !start[1].isEmpty else { throw .malformed }
    }
    var fields: [Field] = []
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { throw .malformed }
      let name = String(line[..<colon])
      guard !name.isEmpty, name.allSatisfy({ $0.isASCII && !$0.isWhitespace && $0 != "\"" }) else { throw .malformed }
      let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      fields.append(Field(name: name, value: value))
    }
    return HTTPHead(start: start, fields: fields)
  }

  private static let end = Data("\r\n\r\n".utf8)

  /// Reads up to the empty line, starting with what was read already. Returns the head, and whatever came after it, which
  /// belongs to the body or the tunnel.
  static func read(from stream: any ByteStream, limit: Int, after start: Data = Data()) async throws -> (head: HTTPHead, rest: Data) {
    var buffer = start
    while true {
      if let range = buffer.range(of: end) {
        let head = try parse(buffer[buffer.startIndex..<range.lowerBound])
        return (head, Data(buffer[range.upperBound...]))
      }
      guard buffer.count < limit else { throw HTTPProblem.tooLarge }
      buffer += try await stream.receive(upTo: min(16_384, limit - buffer.count + end.count))
    }
  }

  /// A message's body, for one that's read whole, such as a playlist: by its length, in chunks, or up to the end. None is
  /// kept that's larger than `limit`.
  static func readBody(_ head: HTTPHead, after start: Data, from stream: any ByteStream, limit: Int) async throws -> Data {
    if let coding = head.value("Transfer-Encoding") {
      guard coding.lowercased() == "chunked" else { throw HTTPProblem.malformed }
      return try await dechunk(start, from: stream, limit: limit)
    }
    if let text = head.value("Content-Length") {
      guard text.count <= 18, text.allSatisfy(\.isASCII), let length = Int(text), length >= 0 else { throw HTTPProblem.malformed }
      guard length <= limit else { throw HTTPProblem.tooLarge }
      var body = Data(start.prefix(length))
      while body.count < length { body += try await stream.receive(upTo: min(65_536, length - body.count)) }
      return body
    }
    var body = start
    while true {
      guard body.count <= limit else { throw HTTPProblem.tooLarge }
      do {
        body += try await stream.receive(upTo: 65_536)
      } catch RouteError.closed {
        return body
      }
    }
  }

  /// The body of a chunked message (RFC 9112, section 7.1), without its trailers.
  static func dechunk(_ start: Data, from stream: any ByteStream, limit: Int) async throws -> Data {
    var buffer = start, body = Data()
    let lineEnd = Data("\r\n".utf8)
    func fill(_ count: Int) async throws {
      while buffer.count < count { buffer += try await stream.receive(upTo: max(count - buffer.count, 4_096)) }
    }
    func line() async throws -> Data {
      while true {
        if let range = buffer.range(of: lineEnd) {
          let line = Data(buffer[buffer.startIndex..<range.lowerBound])
          buffer = Data(buffer[range.upperBound...])
          return line
        }
        // A size, its extensions, or a trailer: none is anywhere near this long.
        guard buffer.count < 4_096 else { throw HTTPProblem.tooLarge }
        buffer += try await stream.receive(upTo: 4_096)
      }
    }
    while true {
      let sizeLine = String(decoding: try await line(), as: UTF8.self)
      let digits = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
      let trimmed = digits.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      guard !trimmed.isEmpty, trimmed.count <= 15, trimmed.allSatisfy(\.isHexDigit), let size = Int(trimmed, radix: 16) else {
        throw HTTPProblem.malformed
      }
      if size == 0 {
        // Trailers aren't kept, and there are no more of them than fields in a head.
        for _ in 0...fieldLimit {
          if try await line().isEmpty { return body }
        }
        throw HTTPProblem.tooLarge
      }
      guard body.count + size <= limit else { throw HTTPProblem.tooLarge }
      try await fill(size + 2)
      guard buffer[buffer.startIndex + size] == 13, buffer[buffer.startIndex + size + 1] == 10 else { throw HTTPProblem.malformed }
      body += buffer.prefix(size)
      buffer = Data(buffer.dropFirst(size + 2))
    }
  }
}
