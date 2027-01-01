import Foundation

/// A value of a TOML document (TOML 1.0, https://toml.io/en/v1.0.0), as Swirl Server's settings file has them.
public indirect enum TOMLValue: Sendable, Equatable {
  case string(String)
  case integer(Int64)
  case float(Double)
  case bool(Bool)
  case array([TOMLValue])
  case table(TOMLTable)

  /// What it is, in the words of a message to the server's owner.
  public var kindName: String {
    switch self {
    case .string: "text"
    case .integer: "a whole number"
    case .float: "a number with a point"
    case .bool: "true or false"
    case .array: "a list"
    case .table: "a table"
    }
  }

  /// The same as JSON has it, for the engine's settings, which are JSON.
  public var json: Any {
    switch self {
    case .string(let text): text
    case .integer(let number): Int(exactly: number).map { $0 as Any } ?? Double(number)
    case .float(let number): number
    case .bool(let value): value
    case .array(let items): items.map(\.json)
    case .table(let table): table.json
    }
  }
}

/// A table, with its keys in the order they came and the line of each.
public struct TOMLTable: Sendable, Equatable {
  public private(set) var keys: [String] = []
  private var values: [String: TOMLValue] = [:]
  private var lines: [String: Int] = [:]
  /// Where it starts: its header, or 1 for the document itself.
  public let line: Int

  public init(line: Int = 1) { self.line = line }

  public subscript(key: String) -> TOMLValue? { values[key] }
  public var isEmpty: Bool { keys.isEmpty }
  /// The line a key was set on.
  public func line(of key: String) -> Int { lines[key] ?? line }

  public mutating func set(_ key: String, _ value: TOMLValue, line: Int) {
    if values.updateValue(value, forKey: key) == nil { keys.append(key) }
    lines[key] = line
  }

  public mutating func remove(_ key: String) {
    guard values.removeValue(forKey: key) != nil else { return }
    keys.removeAll { $0 == key }
    lines[key] = nil
  }

  public var json: [String: Any] { values.mapValues(\.json) }
}

/// What's wrong with a document, and on which line.
public struct TOMLError: Error, Sendable, Equatable, CustomStringConvertible {
  public let line: Int
  public let message: String

  public init(line: Int, _ message: String) {
    self.line = line
    self.message = message
  }

  public var description: String { "line \(line): \(message)" }
}

/// Reads TOML 1.0, except dates and times, which no setting uses. Everything else is refused with its line: what's written
/// twice, what isn't closed, control characters, and documents, strings, lists and tables beyond what any settings file needs.
public enum TOML {
  public static let maximumSize = 1 << 20
  static let maximumDepth = 32
  static let maximumString = 64 << 10
  static let maximumItems = 10_000
  static let maximumValues = 100_000

  public static func parse(_ data: Data) throws -> TOMLTable {
    guard data.count <= maximumSize else { throw TOMLError(line: 1, "The file is larger than 1 MB.") }
    guard let text = String(data: data, encoding: .utf8) else { throw TOMLError(line: 1, "The file isn't UTF-8 text.") }
    return try parse(text)
  }

  public static func parse(_ text: String) throws -> TOMLTable {
    var bytes = Array(text.utf8)
    guard bytes.count <= maximumSize else { throw TOMLError(line: 1, "The file is larger than 1 MB.") }
    // A byte order mark says nothing in UTF-8.
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
    var parser = Parser(bytes)
    return try parser.document()
  }
}

/// A table or list while the document is read: what made it decides what may still be added.
private final class Node {
  enum Kind { case table, tables, value }

  let kind: Kind
  let line: Int
  /// Made by a header of its own, which can't come twice.
  var isDefined = false
  /// Made by a dotted key, which a header can't open again.
  var isDotted = false
  /// An inline table or a value: closed to everything else.
  var isClosed = false
  var children: [String: Node] = [:]
  var order: [String] = []
  var items: [Node] = []
  var value: TOMLValue?

  init(_ kind: Kind, line: Int) {
    self.kind = kind
    self.line = line
  }

  func child(_ key: String) -> Node? { children[key] }

  func add(_ key: String, _ node: Node) {
    children[key] = node
    order.append(key)
  }

  var table: TOMLTable {
    var result = TOMLTable(line: line)
    for key in order {
      guard let node = children[key] else { continue }
      switch node.kind {
      case .value: if let value = node.value { result.set(key, value, line: node.line) }
      case .table: result.set(key, .table(node.table), line: node.line)
      case .tables: result.set(key, .array(node.items.map { .table($0.table) }), line: node.line)
      }
    }
    return result
  }
}

private struct Parser {
  private let bytes: [UInt8]
  private var index = 0
  private var line = 1
  private var values = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  private var peek: UInt8? { index < bytes.count ? bytes[index] : nil }
  private func peek(_ offset: Int) -> UInt8? { index + offset < bytes.count ? bytes[index + offset] : nil }
  private func fail(_ message: String) -> TOMLError { TOMLError(line: line, message) }

  mutating func document() throws -> TOMLTable {
    let root = Node(.table, line: 1)
    root.isDefined = true
    var current = root
    while true {
      skipSpaces()
      guard let byte = peek else { break }
      switch byte {
      case UInt8(ascii: "\n"), UInt8(ascii: "\r"): try newline()
      case UInt8(ascii: "#"): try comment()
      case UInt8(ascii: "["):
        current = try header(root)
        try endOfLine()
      default:
        try pair(in: current)
        try endOfLine()
      }
    }
    return root.table
  }

  // MARK: Lines

  private mutating func skipSpaces() {
    while let byte = peek, byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") { index += 1 }
  }

  private mutating func newline() throws {
    if peek == UInt8(ascii: "\r") {
      guard peek(1) == UInt8(ascii: "\n") else { throw fail("A carriage return without a line feed.") }
      index += 1
    }
    index += 1
    line += 1
  }

  private mutating func comment() throws {
    index += 1
    while let byte = peek, byte != UInt8(ascii: "\n") {
      if byte == UInt8(ascii: "\r"), peek(1) == UInt8(ascii: "\n") { break }
      if Self.isControl(byte) { throw fail("A control character in a comment.") }
      index += 1
    }
  }

  /// After a pair or a header, only a comment may follow on the same line.
  private mutating func endOfLine() throws {
    skipSpaces()
    if peek == UInt8(ascii: "#") { try comment() }
    guard let byte = peek else { return }
    guard byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") else { throw fail("Something more after a value: start a new line.") }
    try newline()
  }

  /// Skips spaces, line breaks and comments, as lists may have them between their values.
  private mutating func skipBlank() throws {
    while true {
      skipSpaces()
      guard let byte = peek else { return }
      if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
        try newline()
      } else if byte == UInt8(ascii: "#") {
        try comment()
      } else {
        return
      }
    }
  }

  private static func isControl(_ byte: UInt8) -> Bool { (byte < 0x20 && byte != UInt8(ascii: "\t")) || byte == 0x7F }

  // MARK: Tables

  private mutating func header(_ root: Node) throws -> Node {
    let headerLine = line
    index += 1
    let isList = peek == UInt8(ascii: "[")
    if isList { index += 1 }
    skipSpaces()
    let path = try keyPath()
    skipSpaces()
    guard peek == UInt8(ascii: "]") else { throw fail("A table's name has to end with \(isList ? "]]" : "]").") }
    index += 1
    if isList {
      guard peek == UInt8(ascii: "]") else { throw fail("A list of tables has to end with ]].") }
      index += 1
    }
    var parent = root
    for key in path.dropLast() {
      parent = try descend(parent, key, line: headerLine, dotted: false)
    }
    let last = path[path.count - 1]
    let name = path.joined(separator: ".")
    if isList {
      let list: Node
      if let existing = parent.child(last) {
        guard existing.kind == .tables, !existing.isClosed else { throw fail("[[\(name)]] isn't a list of tables: it was set before.") }
        list = existing
      } else {
        list = Node(.tables, line: headerLine)
        parent.add(last, list)
      }
      guard list.items.count < TOML.maximumItems else { throw fail("Too many tables in [[\(name)]].") }
      let table = Node(.table, line: headerLine)
      table.isDefined = true
      list.items.append(table)
      return table
    }
    if let existing = parent.child(last) {
      guard existing.kind == .table, !existing.isClosed, !existing.isDotted else { throw fail("[\(name)] was set before.") }
      guard !existing.isDefined else { throw fail("[\(name)] comes twice.") }
      existing.isDefined = true
      return existing
    }
    let table = Node(.table, line: headerLine)
    table.isDefined = true
    parent.add(last, table)
    return table
  }

  /// The table under `key`, made if it isn't there; the last of a list of tables.
  private mutating func descend(_ parent: Node, _ key: String, line: Int, dotted: Bool) throws -> Node {
    if let existing = parent.child(key) {
      switch existing.kind {
      case .table:
        guard !existing.isClosed else { throw fail("\(key) is closed: it can't get more keys here.") }
        // A dotted key can't add to a table that a header made.
        if dotted, existing.isDefined, !existing.isDotted { throw fail("\(key) was made by a header, so its keys go under it.") }
        return existing
      case .tables:
        guard !dotted, let last = existing.items.last else { throw fail("\(key) is a list of tables.") }
        return last
      case .value: throw fail("\(key) is a value, not a table.")
      }
    }
    try count()
    let table = Node(.table, line: line)
    table.isDotted = dotted
    parent.add(key, table)
    return table
  }

  private mutating func pair(in table: Node) throws {
    let pairLine = line
    let path = try keyPath()
    skipSpaces()
    guard peek == UInt8(ascii: "=") else { throw fail("A key has to be followed by =.") }
    index += 1
    skipSpaces()
    // The key first, so that a mistake in it has its own line even when the value goes on over several.
    var parent = table
    for key in path.dropLast() { parent = try descend(parent, key, line: pairLine, dotted: true) }
    let last = path[path.count - 1]
    guard parent.child(last) == nil else { throw fail("\(path.joined(separator: ".")) is set twice.") }
    let value = try self.value(depth: 1)
    try count()
    let node = Node(.value, line: pairLine)
    node.value = value
    node.isClosed = true
    parent.add(last, node)
  }

  private mutating func count() throws {
    values += 1
    guard values <= TOML.maximumValues else { throw fail("Too many values.") }
  }

  // MARK: Keys

  private mutating func keyPath() throws -> [String] {
    var path = [try key()]
    while true {
      skipSpaces()
      guard peek == UInt8(ascii: ".") else { return path }
      index += 1
      skipSpaces()
      path.append(try key())
      guard path.count <= TOML.maximumDepth else { throw fail("A key with too many parts.") }
    }
  }

  private mutating func key() throws -> String {
    switch peek {
    case UInt8(ascii: "\""): return try basicString()
    case UInt8(ascii: "'"): return try literalString()
    default:
      let start = index
      while let byte = peek, Self.isBare(byte) { index += 1 }
      guard index > start else { throw fail(peek == nil ? "A key is missing." : "A key has a character that needs quotes.") }
      return String(decoding: bytes[start..<index], as: UTF8.self)
    }
  }

  private static func isBare(_ byte: UInt8) -> Bool {
    (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
      || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
  }

  // MARK: Values

  private mutating func value(depth: Int) throws -> TOMLValue {
    guard depth <= TOML.maximumDepth else { throw fail("Lists and tables inside each other too deeply.") }
    guard let byte = peek else { throw fail("A value is missing.") }
    switch byte {
    case UInt8(ascii: "\""):
      if peek(1) == UInt8(ascii: "\""), peek(2) == UInt8(ascii: "\"") { return .string(try multilineString(literal: false)) }
      return .string(try basicString())
    case UInt8(ascii: "'"):
      if peek(1) == UInt8(ascii: "'"), peek(2) == UInt8(ascii: "'") { return .string(try multilineString(literal: true)) }
      return .string(try literalString())
    case UInt8(ascii: "["): return try array(depth: depth)
    case UInt8(ascii: "{"): return try inlineTable(depth: depth)
    case UInt8(ascii: "t"), UInt8(ascii: "f"):
      let word = token()
      switch word {
      case "true": return .bool(true)
      case "false": return .bool(false)
      default: throw fail("\(Self.shown(word)) isn't a value. Text needs quotes.")
      }
    default: return try number()
    }
  }

  /// The characters of a word or a number, up to whatever ends a value.
  private mutating func token() -> String {
    let start = index
    while let byte = peek, Self.isBare(byte) || byte == UInt8(ascii: "+") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: ":") {
      index += 1
    }
    return String(decoding: bytes[start..<index], as: UTF8.self)
  }

  private static func shown(_ word: String) -> String { word.isEmpty ? "This" : "“\(word.prefix(40))”" }

  private mutating func number() throws -> TOMLValue {
    let word = token()
    guard !word.isEmpty else { throw fail("This isn't a value. Text needs quotes.") }
    if word.contains(":") || word.wholeMatch(of: /\d{4}-\d{2}-\d{2}.*/) != nil { throw fail("Dates and times aren't used by any setting.") }
    if let integer = try Self.integer(word, line: line) { return .integer(integer) }
    if let float = try Self.float(word, line: line) { return .float(float) }
    throw fail("\(Self.shown(word)) isn't a value. Text needs quotes.")
  }

  /// Digits with single underscores between them, in the given base.
  private static func digits(_ text: Substring, base: Int) -> String? {
    guard let first = text.first, let last = text.last, first != "_", last != "_", !text.contains("__") else { return nil }
    let plain = String(text).replacing("_", with: "")
    guard !plain.isEmpty, plain.allSatisfy({ $0.isASCII && $0.hexDigitValue.map { $0 < base } == true }) else { return nil }
    return plain
  }

  private static func integer(_ word: String, line: Int) throws -> Int64? {
    func fail(_ message: String) -> TOMLError { TOMLError(line: line, message) }
    let prefixes: [(String, Int)] = [("0x", 16), ("0o", 8), ("0b", 2)]
    for (prefix, base) in prefixes where word.hasPrefix(prefix) {
      guard let plain = digits(word.dropFirst(2), base: base) else { throw fail("\(shown(word)) isn't a number.") }
      guard let value = Int64(plain, radix: base) else { throw fail("\(shown(word)) is too large.") }
      return value
    }
    var body = Substring(word)
    var isNegative = false
    if let sign = body.first, sign == "+" || sign == "-" {
      isNegative = sign == "-"
      body = body.dropFirst()
    }
    guard let plain = digits(body, base: 10), plain.allSatisfy(\.isNumber) else { return nil }
    guard plain == "0" || !plain.hasPrefix("0") else { throw fail("\(shown(word)) has a leading zero.") }
    guard let value = Int64((isNegative ? "-" : "") + plain) else { throw fail("\(shown(word)) is too large.") }
    return value
  }

  private static func float(_ word: String, line: Int) throws -> Double? {
    func fail(_ message: String) -> TOMLError { TOMLError(line: line, message) }
    var body = Substring(word)
    if let sign = body.first, sign == "+" || sign == "-" { body = body.dropFirst() }
    if body == "inf" || body == "nan" { throw fail("\(shown(word)) isn't a number that any setting takes.") }
    let exponentAt = body.firstIndex { $0 == "e" || $0 == "E" }
    let mantissa = exponentAt.map { body[..<$0] } ?? body
    let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count <= 2, let whole = digits(parts[0], base: 10), whole.allSatisfy(\.isNumber) else { return nil }
    guard whole == "0" || !whole.hasPrefix("0") else { throw fail("\(shown(word)) has a leading zero.") }
    if parts.count == 2 { guard let fraction = digits(parts[1], base: 10), fraction.allSatisfy(\.isNumber) else { return nil } }
    if let exponentAt {
      var exponent = body[body.index(after: exponentAt)...]
      if let sign = exponent.first, sign == "+" || sign == "-" { exponent = exponent.dropFirst() }
      guard let plain = digits(exponent, base: 10), plain.allSatisfy(\.isNumber) else { return nil }
    } else if parts.count == 1 {
      return nil
    }
    guard let value = Double(word.replacing("_", with: "")), value.isFinite else { throw fail("\(shown(word)) is too large.") }
    return value
  }

  private mutating func array(depth: Int) throws -> TOMLValue {
    index += 1
    var items: [TOMLValue] = []
    while true {
      try skipBlank()
      guard let byte = peek else { throw fail("A list isn't closed with ].") }
      if byte == UInt8(ascii: "]") {
        index += 1
        return .array(items)
      }
      items.append(try value(depth: depth + 1))
      guard items.count <= TOML.maximumItems else { throw fail("A list with too many values.") }
      try count()
      try skipBlank()
      guard let next = peek else { throw fail("A list isn't closed with ].") }
      if next == UInt8(ascii: ",") {
        index += 1
      } else if next != UInt8(ascii: "]") {
        throw fail("Values in a list are separated by commas.")
      }
    }
  }

  private mutating func inlineTable(depth: Int) throws -> TOMLValue {
    let start = line
    index += 1
    let table = Node(.table, line: start)
    skipSpaces()
    if peek == UInt8(ascii: "}") {
      index += 1
      return .table(table.table)
    }
    while true {
      skipSpaces()
      let path = try keyPath()
      skipSpaces()
      guard peek == UInt8(ascii: "=") else { throw fail("A key has to be followed by =.") }
      index += 1
      skipSpaces()
      let value = try self.value(depth: depth + 1)
      var parent = table
      for key in path.dropLast() { parent = try descend(parent, key, line: start, dotted: true) }
      let last = path[path.count - 1]
      guard parent.child(last) == nil else { throw fail("\(path.joined(separator: ".")) is set twice.") }
      try count()
      let node = Node(.value, line: start)
      node.value = value
      node.isClosed = true
      parent.add(last, node)
      skipSpaces()
      guard let next = peek else { throw fail("A table isn't closed with }.") }
      index += 1
      if next == UInt8(ascii: "}") { return .table(table.table) }
      guard next == UInt8(ascii: ",") else {
        throw fail(next == UInt8(ascii: "\n") || next == UInt8(ascii: "\r") ? "A table in braces has to be on one line." : "Keys in braces are separated by commas.")
      }
    }
  }

  // MARK: Strings

  private mutating func basicString() throws -> String {
    index += 1
    var result: [UInt8] = []
    while true {
      guard let byte = peek else { throw fail("Text isn't closed with \".") }
      switch byte {
      case UInt8(ascii: "\""):
        index += 1
        return try finish(result)
      case UInt8(ascii: "\\"): try escape(into: &result)
      case UInt8(ascii: "\n"), UInt8(ascii: "\r"): throw fail("Text isn't closed with \" on its line.")
      default:
        if Self.isControl(byte) { throw fail("A control character in text: write it as \\u.") }
        result.append(byte)
        index += 1
      }
      guard result.count <= TOML.maximumString else { throw fail("Text longer than 64 KB.") }
    }
  }

  private mutating func literalString() throws -> String {
    index += 1
    let start = index
    while let byte = peek, byte != UInt8(ascii: "'") {
      if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") { throw fail("Text isn't closed with ' on its line.") }
      if Self.isControl(byte) { throw fail("A control character in text.") }
      index += 1
      guard index - start <= TOML.maximumString else { throw fail("Text longer than 64 KB.") }
    }
    guard peek != nil else { throw fail("Text isn't closed with '.") }
    let text = Array(bytes[start..<index])
    index += 1
    return try finish(text)
  }

  private mutating func multilineString(literal: Bool) throws -> String {
    let quote = literal ? UInt8(ascii: "'") : UInt8(ascii: "\"")
    index += 3
    // A line break right after the opening quotes isn't part of it.
    if peek == UInt8(ascii: "\n") || (peek == UInt8(ascii: "\r") && peek(1) == UInt8(ascii: "\n")) { try newline() }
    var result: [UInt8] = []
    while true {
      guard let byte = peek else { throw fail("Text isn't closed with \(literal ? "'''" : "\"\"\"").") }
      if byte == quote, peek(1) == quote, peek(2) == quote {
        // Up to two more quotes are the text's own.
        var extra = 0
        while extra < 2, peek(3 + extra) == quote { extra += 1 }
        result.append(contentsOf: repeatElement(quote, count: extra))
        index += 3 + extra
        return try finish(result)
      }
      switch byte {
      case UInt8(ascii: "\n"), UInt8(ascii: "\r"):
        try newline()
        result.append(UInt8(ascii: "\n"))
      case UInt8(ascii: "\\") where !literal:
        if try lineEndingBackslash() { continue }
        try escape(into: &result)
      default:
        if Self.isControl(byte) { throw fail("A control character in text.") }
        result.append(byte)
        index += 1
      }
      guard result.count <= TOML.maximumString else { throw fail("Text longer than 64 KB.") }
    }
  }

  /// A backslash at the end of a line joins it with the next, without the spaces between.
  private mutating func lineEndingBackslash() throws -> Bool {
    var probe = index + 1
    while probe < bytes.count, bytes[probe] == UInt8(ascii: " ") || bytes[probe] == UInt8(ascii: "\t") { probe += 1 }
    guard probe < bytes.count, bytes[probe] == UInt8(ascii: "\n") || bytes[probe] == UInt8(ascii: "\r") else { return false }
    index = probe
    while let byte = peek {
      if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
        try newline()
      } else if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
        index += 1
      } else {
        break
      }
    }
    return true
  }

  private mutating func escape(into result: inout [UInt8]) throws {
    index += 1
    guard let byte = peek else { throw fail("Text ends after a backslash.") }
    index += 1
    switch byte {
    case UInt8(ascii: "b"): result.append(0x08)
    case UInt8(ascii: "t"): result.append(0x09)
    case UInt8(ascii: "n"): result.append(0x0A)
    case UInt8(ascii: "f"): result.append(0x0C)
    case UInt8(ascii: "r"): result.append(0x0D)
    case UInt8(ascii: "\""): result.append(UInt8(ascii: "\""))
    case UInt8(ascii: "\\"): result.append(UInt8(ascii: "\\"))
    case UInt8(ascii: "u"), UInt8(ascii: "U"):
      let count = byte == UInt8(ascii: "u") ? 4 : 8
      guard index + count <= bytes.count else { throw fail("\\\(Character(UnicodeScalar(byte))) needs \(count) hexadecimal digits.") }
      let hex = String(decoding: bytes[index..<index + count], as: UTF8.self)
      guard hex.allSatisfy(\.isHexDigit), let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) else {
        throw fail("\\\(Character(UnicodeScalar(byte)))\(hex) isn't a character.")
      }
      index += count
      result.append(contentsOf: Array(String(Character(scalar)).utf8))
    default: throw fail("\\\(Character(UnicodeScalar(byte))) isn't an escape that TOML has.")
    }
  }

  private func finish(_ bytes: [UInt8]) throws -> String {
    // The document was valid UTF-8, and escapes only add whole characters.
    guard let text = String(bytes: bytes, encoding: .utf8) else { throw fail("Text that isn't UTF-8.") }
    return text
  }
}
