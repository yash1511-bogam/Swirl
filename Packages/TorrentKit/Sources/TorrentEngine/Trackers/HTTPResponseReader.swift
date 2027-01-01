import Foundation

/// Why a tracker's HTTP answer wasn't taken.
enum HTTPResponseProblem: Error, Sendable, Equatable {
  case malformed
  case tooLarge
  /// The connection ended before all of it came.
  case truncated
}

/// The start of an HTTP/1.1 response (RFC 9112), read strictly, because a tracker can send anything: lines end with CR LF,
/// field names are tokens with nothing between them and the colon, nothing is folded, there are no control characters, and
/// there's a limit to everything.
struct HTTPResponseHead: Sendable, Hashable {
  struct Field: Sendable, Hashable {
    var name: String
    var value: String
  }

  var status: Int
  var fields: [Field]

  static let fieldLimit = 100

  func value(_ name: String) -> String? { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
  func values(_ name: String) -> [String] { fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value) }

  /// Reads everything before the empty line, which isn't part of `bytes`.
  static func parse(_ bytes: ArraySlice<UInt8>) throws(HTTPResponseProblem) -> HTTPResponseHead {
    var lines: [ArraySlice<UInt8>] = []
    var lineStart = bytes.startIndex, index = bytes.startIndex
    while index < bytes.endIndex {
      let byte = bytes[index]
      if byte == 13 {
        guard index + 1 < bytes.endIndex, bytes[index + 1] == 10 else { throw .malformed }
        lines.append(bytes[lineStart..<index])
        guard lines.count <= fieldLimit else { throw .malformed }
        index += 2
        lineStart = index
        continue
      }
      // A line feed without its carriage return, and control characters other than tab, are how answers get split.
      if byte == 10 || (byte < 32 && byte != 9) || byte == 127 { throw .malformed }
      index += 1
    }
    lines.append(bytes[lineStart..<bytes.endIndex])
    let status = try statusCode(lines[0])
    var fields: [Field] = []
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: 0x3A), colon > line.startIndex, line[line.startIndex..<colon].allSatisfy(isToken) else {
        throw .malformed
      }
      var value = line[(colon + 1)...]
      while let first = value.first, first == 32 || first == 9 { value = value.dropFirst() }
      while let last = value.last, last == 32 || last == 9 { value = value.dropLast() }
      fields.append(Field(name: String(decoding: line[line.startIndex..<colon], as: UTF8.self), value: String(decoding: value, as: UTF8.self)))
    }
    return HTTPResponseHead(status: status, fields: fields)
  }

  /// "HTTP/1.1 200 OK", or 1.0, with or without the words after the number.
  private static func statusCode(_ line: ArraySlice<UInt8>) throws(HTTPResponseProblem) -> Int {
    let bytes = Array(line)
    guard bytes.count >= 12, bytes[0..<7].elementsEqual("HTTP/1.".utf8), bytes[7] == 0x30 || bytes[7] == 0x31, bytes[8] == 32 else {
      throw .malformed
    }
    guard bytes.count == 12 || bytes[12] == 32 else { throw .malformed }
    var status = 0
    for digit in bytes[9..<12] {
      guard (0x30...0x39).contains(digit) else { throw .malformed }
      status = status * 10 + Int(digit - 0x30)
    }
    guard (100...599).contains(status) else { throw .malformed }
    return status
  }

  /// What a field's name may be made of (RFC 9110, section 5.6.2).
  private static func isToken(_ byte: UInt8) -> Bool {
    switch byte {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
    default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
    }
  }
}

/// A tracker's HTTP/1.1 answer as it arrives, in pieces of any size (RFC 9112): interim answers are passed over, and the body
/// ends with its length, its last chunk, or the connection. The body is kept as it came, still packed if it is: see
/// `TrackerHTTP.unpacked`. Nothing that comes is kept beyond the limits, however it's split or framed.
struct HTTPResponseReader: Sendable {
  static let headLimit = 16 * 1024
  /// Interim answers (1xx) before the real one, at most.
  static let interimLimit = 4
  /// A chunk's size with its extensions, or a trailer.
  private static let lineLimit = 1024

  let bodyLimit: Int
  /// The real answer's head, once it's there.
  private(set) var head: HTTPResponseHead?
  private(set) var body = Data()
  private(set) var isComplete = false

  private enum Framing: Sendable {
    case none, length(Int), chunked, untilClose
  }

  private enum ChunkStep: Sendable {
    case size
    case data(left: Int)
    case dataEnd
    case trailers(read: Int)
  }

  private var framing = Framing.none
  private var step = ChunkStep.size
  /// What came and wasn't read yet starts at `start`. What's before it is dropped now and then, never byte by byte.
  private var pending: [UInt8] = []
  private var start = 0
  private var interim = 0
  private var received = 0

  init(bodyLimit: Int) { self.bodyLimit = bodyLimit }

  /// Takes what came next. Throws as soon as it can't be an answer, or would be too large.
  mutating func take(_ data: Data) throws(HTTPResponseProblem) {
    guard !isComplete, !data.isEmpty else { return }
    received += data.count
    // Sizes, extensions and trailers get only so much beyond the body itself.
    guard received <= bodyLimit * 2 + Self.headLimit * (Self.interimLimit + 2) else { throw .tooLarge }
    if start > 0, start >= pending.count / 2 {
      pending.removeFirst(start)
      start = 0
    }
    pending.append(contentsOf: data)
    try advance()
  }

  /// The connection ended. Only an answer that ends with the connection is whole then.
  mutating func end() throws(HTTPResponseProblem) {
    guard !isComplete else { return }
    guard head != nil, case .untilClose = framing else { throw .truncated }
    isComplete = true
  }

  private mutating func advance() throws(HTTPResponseProblem) {
    while !isComplete {
      guard head != nil else {
        guard try readHead() else { return }
        continue
      }
      switch framing {
      case .none:
        isComplete = true
      case .untilClose:
        try keep(pending.count - start)
        return
      case .length(let length):
        try keep(min(length - body.count, pending.count - start))
        guard body.count == length else { return }
        isComplete = true
      case .chunked:
        guard try readChunks() else { return }
        isComplete = true
      }
    }
  }

  /// Reads a head if it's all there. An interim one is passed over, and the next one is read after it.
  private mutating func readHead() throws(HTTPResponseProblem) -> Bool {
    guard let end = Self.find([13, 10, 13, 10], in: pending, from: start, within: Self.headLimit + 4) else {
      if pending.count - start > Self.headLimit { throw .tooLarge }
      // A line that ends in anything but CR LF can't become a head, however much more comes.
      for index in start..<pending.count where pending[index] == 10 && (index == start || pending[index - 1] != 13) { throw .malformed }
      for index in stride(from: start, to: pending.count - 1, by: 1) where pending[index] == 13 && pending[index + 1] != 10 { throw .malformed }
      return false
    }
    let parsed = try HTTPResponseHead.parse(pending[start..<end])
    start = end + 4
    if parsed.status < 200 {
      // Switching to another protocol is nothing a tracker does.
      guard parsed.status != 101, interim < Self.interimLimit else { throw .malformed }
      interim += 1
      return true
    }
    framing = try Self.framing(of: parsed, bodyLimit: bodyLimit)
    head = parsed
    return true
  }

  /// What's wrong with the way `head` says its body ends, for an answer another reader took apart (curl's, on Android and
  /// Linux), which lets through more than this one does, such as a length next to chunks. Nil if nothing is.
  static func framingProblem(of head: HTTPResponseHead, bodyLimit: Int) -> HTTPResponseProblem? {
    do throws(HTTPResponseProblem) {
      _ = try framing(of: head, bodyLimit: bodyLimit)
      return nil
    } catch {
      return error
    }
  }

  /// How the end of the body is known (RFC 9112, section 6.3).
  private static func framing(of head: HTTPResponseHead, bodyLimit: Int) throws(HTTPResponseProblem) -> Framing {
    if head.status == 204 || head.status == 304 { return .none }
    let codings = head.values("Transfer-Encoding"), lengths = head.values("Content-Length")
    if !codings.isEmpty {
      // A length next to chunks is how answers get smuggled, and no other coding was asked for.
      guard lengths.isEmpty, codings.count == 1, codings[0].lowercased() == "chunked" else { throw .malformed }
      return .chunked
    }
    guard !lengths.isEmpty else { return .untilClose }
    // The same length may be said more than once, but no other one.
    let values = lengths.flatMap { $0.split(separator: ",", omittingEmptySubsequences: false) }.map {
      $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }
    guard let first = values.first, values.allSatisfy({ $0 == first }), (1...18).contains(first.utf8.count),
      first.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let length = Int(first)
    else { throw .malformed }
    guard length <= bodyLimit else { throw .tooLarge }
    return .length(length)
  }

  /// Moves `count` bytes of what came to the body.
  private mutating func keep(_ count: Int) throws(HTTPResponseProblem) {
    guard count > 0 else { return }
    guard body.count + count <= bodyLimit else { throw .tooLarge }
    body.append(contentsOf: pending[start..<(start + count)])
    start += count
  }

  /// Reads chunks as far as they came (RFC 9112, section 7.1). True once the last one and its trailers are there.
  private mutating func readChunks() throws(HTTPResponseProblem) -> Bool {
    while true {
      switch step {
      case .size:
        guard let line = try line() else { return false }
        let size = try Self.chunkSize(line, room: bodyLimit - body.count)
        step = size == 0 ? .trailers(read: 0) : .data(left: size)
      case .data(let left):
        let count = min(left, pending.count - start)
        try keep(count)
        guard count == left else {
          step = .data(left: left - count)
          return false
        }
        step = .dataEnd
      case .dataEnd:
        guard pending.count - start >= 2 else { return false }
        guard pending[start] == 13, pending[start + 1] == 10 else { throw .malformed }
        start += 2
        step = .size
      case .trailers(let read):
        guard let line = try line() else { return false }
        if line.isEmpty { return true }
        // Trailers aren't used, and they get no more room than a head.
        guard read + line.count <= Self.headLimit else { throw .tooLarge }
        step = .trailers(read: read + line.count + 2)
      }
    }
  }

  /// The next line without its CR LF, if it's all there.
  private mutating func line() throws(HTTPResponseProblem) -> ArraySlice<UInt8>? {
    guard let end = Self.find([13, 10], in: pending, from: start, within: Self.lineLimit + 2) else {
      if pending.count - start > Self.lineLimit { throw .malformed }
      return nil
    }
    let line = pending[start..<end]
    start = end + 2
    return line
  }

  /// A chunk's size in hexadecimal digits, then maybe extensions, which aren't used. Zero for the last one.
  private static func chunkSize(_ line: ArraySlice<UInt8>, room: Int) throws(HTTPResponseProblem) -> Int {
    let digits = line.prefix { isHexDigit($0) }
    guard (1...16).contains(digits.count) else { throw .malformed }
    let rest = line.dropFirst(digits.count)
    guard rest.isEmpty || rest.drop(while: { $0 == 32 || $0 == 9 }).first == 0x3B else { throw .malformed }
    var size = 0
    for digit in digits {
      size = size * 16 + hexValue(digit)
      guard size <= room else { throw .tooLarge }
    }
    return size
  }

  private static func isHexDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte) }

  private static func hexValue(_ byte: UInt8) -> Int {
    switch byte {
    case 0x30...0x39: Int(byte - 0x30)
    case 0x41...0x46: Int(byte - 0x41 + 10)
    default: Int(byte - 0x61 + 10)
    }
  }

  /// Where `pattern` starts in `bytes`, from `start` and no further than `limit` bytes on.
  private static func find(_ pattern: [UInt8], in bytes: [UInt8], from start: Int, within limit: Int) -> Int? {
    let last = min(bytes.count, start + limit) - pattern.count
    guard last >= start else { return nil }
    var index = start
    while index <= last {
      if bytes[index] == pattern[0], bytes[(index + 1)..<(index + pattern.count)].elementsEqual(pattern[1...]) { return index }
      index += 1
    }
    return nil
  }
}
