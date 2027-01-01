import Foundation

/// A name in WebDAV's answers: its namespace and its own name, such as "DAV:" and "href".
struct DAVName: Hashable, Sendable {
  var namespace: String
  var name: String

  static func dav(_ name: String) -> DAVName { DAVName(namespace: "DAV:", name: name) }
  /// Properties of ownCloud and Nextcloud.
  static func owncloud(_ name: String) -> DAVName { DAVName(namespace: "http://owncloud.org/ns", name: name) }
  static let sabre = "http://sabredav.org/ns"
}

/// One `response` of a multistatus answer (RFC 4918, 14.16): what it's about, and the properties that were found.
struct DAVResponse: Sendable, Equatable {
  /// As the server wrote it, still percent-encoded.
  var href = ""
  /// The status of the response as a whole, which servers give for something they can't say anything else about.
  var status: Int?
  /// The properties whose `propstat` said that they're there.
  var properties: [DAVName: DAVProperty] = [:]
}

/// What a property has in it.
struct DAVProperty: Sendable, Equatable {
  /// All of its text, also that of the elements inside it, without the white space around it.
  var text = ""
  /// The elements right inside it, such as `collection` in `resourcetype`.
  var children: Set<DAVName> = []
  /// The `href`s inside it, such as that of `current-user-principal`.
  var hrefs: [String] = []
}

/// Reads WebDAV's XML answers strictly and within limits. There's no document type, so there are no entities of a server's
/// own and nothing is ever loaded from anywhere. Only UTF-8, and only as deep, as long and as many as an answer about files
/// needs. Anything else isn't an answer that's used.
enum DAVXML {
  struct Limits: Sendable {
    /// How deep elements go. Answers about files need about eight.
    var depth = 32
    /// The text of one element, and of all that's in one property.
    var text = 65_536
    /// The responses of one answer: the files of one folder.
    var responses = 200_000
    var attributes = 64
    /// A name of an element or an attribute.
    var name = 256
  }

  /// The responses of a multistatus answer. Nil if it isn't one, or is damaged, or goes beyond the limits.
  static func multistatus(_ data: Data, limits: Limits = Limits()) -> [DAVResponse]? {
    var reading = MultistatusReader(limits: limits), tokens = XMLTokens(Array(data), limits: limits)
    guard tokens.read(into: &reading), reading.isComplete else { return nil }
    return reading.responses
  }

  /// The text of the first element with this name, such as the `message` of SabreDAV's errors. Nil if there's none.
  static func text(of name: DAVName, in data: Data, limits: Limits = Limits()) -> String? {
    var reading = FirstTextReader(wanted: name, limits: limits), tokens = XMLTokens(Array(data), limits: limits)
    _ = tokens.read(into: &reading)
    return reading.found
  }

  /// "HTTP/1.1 200 OK" is 200.
  static func status(_ text: String) -> Int? {
    let parts = text.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1].count == 3 else { return nil }
    return Int(parts[1])
  }

  /// Text that's safe to show and to put into a request: for names in XML that Swirl writes itself.
  static func escape(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&apos;"
      default: out.unicodeScalars.append(scalar)
      }
    }
    return out
  }
}

/// What reading XML finds, in order. Returning false stops it.
private protocol XMLEvents {
  mutating func start(_ name: DAVName) -> Bool
  mutating func text(_ bytes: ArraySlice<UInt8>) -> Bool
  mutating func end() -> Bool
}

/// Goes through XML 1.0 without a document type. Comments, processing instructions and CDATA are understood, namespaces are
/// resolved, and the five entities of XML itself and character references are decoded. Everything else fails.
private struct XMLTokens {
  private let bytes: [UInt8]
  private let limits: DAVXML.Limits
  private var index = 0
  /// The names of the open elements as they were written, to match their ends.
  private var open: [ArraySlice<UInt8>] = []
  /// The namespaces each open element declared.
  private var scopes: [[String: String]] = []

  init(_ bytes: [UInt8], limits: DAVXML.Limits) {
    self.bytes = bytes
    self.limits = limits
  }

  mutating func read(into events: inout some XMLEvents) -> Bool {
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { index = 3 }
    var hasRoot = false
    while index < bytes.count {
      guard bytes[index] == UInt8(ascii: "<") else {
        let end = bytes[index...].firstIndex(of: UInt8(ascii: "<")) ?? bytes.count
        if open.isEmpty {
          // Outside the root element only white space belongs.
          guard bytes[index..<end].allSatisfy(Self.isSpace) else { return false }
        } else {
          guard let text = decode(bytes[index..<end]), events.text(text[...]) else { return false }
        }
        index = end
        continue
      }
      if starts("<?") {
        guard declaration() else { return false }
      } else if starts("<!--") {
        guard let end = find("-->", from: index + 4) else { return false }
        index = end + 3
      } else if starts("<![CDATA[") {
        guard !open.isEmpty, let end = find("]]>", from: index + 9), isAllowed(bytes[(index + 9)..<end]) else { return false }
        guard events.text(bytes[(index + 9)..<end]) else { return false }
        index = end + 3
      } else if starts("<!") {
        // A document type, which could declare entities or load something from elsewhere.
        return false
      } else if starts("</") {
        guard endTag(&events) else { return false }
      } else {
        // Only one root element.
        guard !(hasRoot && open.isEmpty) else { return false }
        hasRoot = true
        guard startTag(&events) else { return false }
      }
    }
    return hasRoot && open.isEmpty
  }

  // MARK: Parts

  /// The XML declaration, or another processing instruction. A declaration of anything but UTF-8 isn't read.
  private mutating func declaration() -> Bool {
    guard let end = find("?>", from: index + 2) else { return false }
    let text = String(decoding: bytes[(index + 2)..<end], as: UTF8.self).lowercased()
    if text.hasPrefix("xml "), let range = text.range(of: "encoding") {
      let rest = text[range.upperBound...].drop { $0 == " " || $0 == "=" || $0 == "\"" || $0 == "'" }
      let encoding = rest.prefix { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
      guard ["utf-8", "utf8", "us-ascii", "ascii"].contains(String(encoding)) else { return false }
    }
    index = end + 2
    return true
  }

  private mutating func startTag(_ events: inout some XMLEvents) -> Bool {
    index += 1
    guard let name = readName() else { return false }
    var declared: [String: String] = [:]
    var count = 0
    var isEmpty = false
    while true {
      let hadSpace = skipSpace()
      guard index < bytes.count else { return false }
      if bytes[index] == UInt8(ascii: ">") {
        index += 1
        break
      }
      if starts("/>") {
        index += 2
        isEmpty = true
        break
      }
      count += 1
      guard hadSpace, count <= limits.attributes, let attribute = readName() else { return false }
      _ = skipSpace()
      guard index < bytes.count, bytes[index] == UInt8(ascii: "=") else { return false }
      index += 1
      _ = skipSpace()
      guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") || bytes[index] == UInt8(ascii: "'") else { return false }
      let quote = bytes[index]
      guard let end = bytes[(index + 1)...].firstIndex(of: quote), end - index <= limits.text else { return false }
      let raw = bytes[(index + 1)..<end]
      guard !raw.contains(UInt8(ascii: "<")), let value = decode(raw), let text = String(bytes: value, encoding: .utf8) else { return false }
      index = end + 1
      let written = String(decoding: attribute, as: UTF8.self)
      if written == "xmlns" {
        declared[""] = text
      } else if written.hasPrefix("xmlns:") {
        let prefix = String(written.dropFirst(6))
        // A prefix can't be undeclared in XML 1.0.
        guard !prefix.isEmpty, !text.isEmpty else { return false }
        declared[prefix] = text
      }
    }
    guard open.count < limits.depth else { return false }
    scopes.append(declared)
    guard let expanded = resolve(name) else { return false }
    open.append(name)
    guard events.start(expanded) else { return false }
    if isEmpty {
      open.removeLast()
      scopes.removeLast()
      return events.end()
    }
    return true
  }

  private mutating func endTag(_ events: inout some XMLEvents) -> Bool {
    index += 2
    guard let name = readName() else { return false }
    _ = skipSpace()
    guard index < bytes.count, bytes[index] == UInt8(ascii: ">"), let last = open.last, last.elementsEqual(name) else { return false }
    index += 1
    open.removeLast()
    scopes.removeLast()
    return events.end()
  }

  /// A name as it's written, with its prefix.
  private mutating func readName() -> ArraySlice<UInt8>? {
    let start = index
    while index < bytes.count, Self.isNameByte(bytes[index], isFirst: index == start) { index += 1 }
    guard index > start, index - start <= limits.name else { return nil }
    return bytes[start..<index]
  }

  /// The namespace and the name of an element, from the declarations of it and of the elements around it.
  private func resolve(_ written: ArraySlice<UInt8>) -> DAVName? {
    let text = String(decoding: written, as: UTF8.self)
    let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2 else { return DAVName(namespace: namespace(of: "") ?? "", name: text) }
    guard !parts[0].isEmpty, !parts[1].isEmpty, !parts[1].contains(":") else { return nil }
    let prefix = String(parts[0])
    if prefix == "xml" { return DAVName(namespace: "http://www.w3.org/XML/1998/namespace", name: String(parts[1])) }
    guard let namespace = namespace(of: prefix) else { return nil }
    return DAVName(namespace: namespace, name: String(parts[1]))
  }

  private func namespace(of prefix: String) -> String? {
    for scope in scopes.reversed() { if let found = scope[prefix] { return found } }
    return nil
  }

  /// Text with its references replaced, or nil if it has one that XML doesn't define, or bytes that XML doesn't allow.
  private func decode(_ raw: ArraySlice<UInt8>) -> [UInt8]? {
    guard isAllowed(raw) else { return nil }
    guard raw.contains(UInt8(ascii: "&")) else { return Array(raw) }
    var out: [UInt8] = []
    out.reserveCapacity(raw.count)
    var position = raw.startIndex
    while position < raw.endIndex {
      let byte = raw[position]
      guard byte == UInt8(ascii: "&") else {
        out.append(byte)
        position += 1
        continue
      }
      guard let end = raw[position...].prefix(12).firstIndex(of: UInt8(ascii: ";")) else { return nil }
      let reference = String(decoding: raw[(position + 1)..<end], as: UTF8.self)
      switch reference {
      case "lt": out.append(UInt8(ascii: "<"))
      case "gt": out.append(UInt8(ascii: ">"))
      case "amp": out.append(UInt8(ascii: "&"))
      case "apos": out.append(UInt8(ascii: "'"))
      case "quot": out.append(UInt8(ascii: "\""))
      default:
        guard reference.hasPrefix("#") else { return nil }
        let digits = reference.dropFirst()
        let value = digits.hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
        // The characters XML allows: no other control characters, no halves of surrogate pairs.
        guard let value, value == 0x9 || value == 0xA || value == 0xD || (value >= 0x20 && value != 0xFFFE && value != 0xFFFF),
          let scalar = Unicode.Scalar(value)
        else { return nil }
        out.append(contentsOf: Array(String(Character(scalar)).utf8))
      }
      position = end + 1
    }
    return out
  }

  /// No control characters but tabs and line breaks.
  private func isAllowed(_ raw: ArraySlice<UInt8>) -> Bool { !raw.contains { $0 < 0x20 && $0 != 0x9 && $0 != 0xA && $0 != 0xD } }

  private func starts(_ text: StaticString) -> Bool {
    let count = text.utf8CodeUnitCount
    guard index + count <= bytes.count else { return false }
    return text.withUTF8Buffer { bytes[index..<(index + count)].elementsEqual($0) }
  }

  private func find(_ text: StaticString, from start: Int) -> Int? {
    text.withUTF8Buffer { pattern -> Int? in
      guard let first = pattern.first, start <= bytes.count else { return nil }
      var position = start
      while let found = bytes[position...].firstIndex(of: first) {
        guard found + pattern.count <= bytes.count else { return nil }
        if bytes[found..<(found + pattern.count)].elementsEqual(pattern) { return found }
        position = found + 1
      }
      return nil
    }
  }

  @discardableResult
  private mutating func skipSpace() -> Bool {
    let start = index
    while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 }
    return index > start
  }

  private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x9 || byte == 0xA || byte == 0xD }

  /// Letters, digits and the few signs names have. Bytes of characters beyond ASCII are let through.
  private static func isNameByte(_ byte: UInt8, isFirst: Bool) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "_"), UInt8(ascii: ":"), 0x80...0xFF: true
    case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."): !isFirst
    default: false
    }
  }
}

/// Collects the responses of a multistatus answer as they're read, so that only what's needed of them is kept.
private struct MultistatusReader: XMLEvents {
  let limits: DAVXML.Limits
  private(set) var responses: [DAVResponse] = []
  private(set) var isComplete = false
  /// The open elements.
  private var path: [DAVName] = []
  private var response: DAVResponse?
  private var propstat: [DAVName: DAVProperty] = [:]
  private var propstatStatus: Int?
  /// The property being read, with how deep it is.
  private var property: (name: DAVName, value: DAVProperty, text: [UInt8], depth: Int)?
  /// The text of an `href` inside the property being read.
  private var href: [UInt8]?
  /// The text of the response's `href` or `status`, or of the propstat's `status`.
  private var captured: [UInt8]?

  init(limits: DAVXML.Limits) { self.limits = limits }

  mutating func start(_ name: DAVName) -> Bool {
    defer { path.append(name) }
    switch path.count {
    case 0: return name == .dav("multistatus")
    case 1:
      guard name == .dav("response") else { return true }
      guard responses.count < limits.responses else { return false }
      response = DAVResponse()
    case 2 where response != nil && path[1] == .dav("response"):
      if name == .dav("href") || name == .dav("status") { captured = [] }
      if name == .dav("propstat") {
        propstat = [:]
        propstatStatus = nil
      }
    case 3 where response != nil && path[2] == .dav("propstat"):
      if name == .dav("status") { captured = [] }
    case 4 where response != nil && path[2] == .dav("propstat") && path[3] == .dav("prop"):
      property = (name, DAVProperty(), [], 5)
    default:
      guard var current = property else { return true }
      if path.count == current.depth { current.value.children.insert(name) }
      if name == .dav("href") { href = [] }
      property = current
    }
    return true
  }

  mutating func text(_ bytes: ArraySlice<UInt8>) -> Bool {
    if captured != nil {
      guard captured!.count + bytes.count <= limits.text else { return false }
      captured!.append(contentsOf: bytes)
    }
    if property != nil {
      guard property!.text.count + bytes.count <= limits.text else { return false }
      property!.text.append(contentsOf: bytes)
    }
    if href != nil {
      guard href!.count + bytes.count <= limits.text else { return false }
      href!.append(contentsOf: bytes)
    }
    return true
  }

  mutating func end() -> Bool {
    guard let name = path.popLast() else { return false }
    switch path.count {
    case 0:
      isComplete = true
    case 1 where name == .dav("response"):
      // One that doesn't say what it's about says nothing.
      if let response, !response.href.isEmpty { responses.append(response) }
      response = nil
    case 2 where response != nil && path[1] == .dav("response"):
      if name == .dav("href"), let text = string(captured), response?.href.isEmpty == true { response?.href = text }
      if name == .dav("status"), let text = string(captured) { response?.status = DAVXML.status(text) }
      if name == .dav("propstat"), let status = propstatStatus, (200..<300).contains(status) {
        response?.properties.merge(propstat) { first, _ in first }
      }
      if name == .dav("href") || name == .dav("status") { captured = nil }
    case 3 where response != nil && path[2] == .dav("propstat"):
      if name == .dav("status") {
        propstatStatus = string(captured).flatMap(DAVXML.status)
        captured = nil
      }
    case 4 where property != nil && path.count + 1 == property?.depth:
      if var done = property {
        // Text that isn't UTF-8 makes the property unusable, not the answer.
        if let text = String(bytes: done.text, encoding: .utf8) {
          done.value.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
          propstat[done.name] = done.value
        }
      }
      property = nil
      href = nil
    default:
      if name == .dav("href"), let text = string(href), property != nil {
        if (property?.value.hrefs.count ?? 0) < 64 { property?.value.hrefs.append(text) }
        href = nil
      }
    }
    return true
  }

  private func string(_ bytes: [UInt8]?) -> String? {
    bytes.flatMap { String(bytes: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Finds the text of the first element with a name.
private struct FirstTextReader: XMLEvents {
  let wanted: DAVName
  let limits: DAVXML.Limits
  private(set) var found: String?
  private var depth = 0
  private var collecting: (depth: Int, text: [UInt8])?

  init(wanted: DAVName, limits: DAVXML.Limits) {
    self.wanted = wanted
    self.limits = limits
  }

  mutating func start(_ name: DAVName) -> Bool {
    depth += 1
    if found == nil, collecting == nil, name == wanted { collecting = (depth, []) }
    return true
  }

  mutating func text(_ bytes: ArraySlice<UInt8>) -> Bool {
    guard collecting != nil else { return true }
    guard collecting!.text.count + bytes.count <= limits.text else { return false }
    collecting!.text.append(contentsOf: bytes)
    return true
  }

  mutating func end() -> Bool {
    if let current = collecting, current.depth == depth {
      found = String(bytes: current.text, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
      collecting = nil
      // Nothing more is needed.
      return false
    }
    depth -= 1
    return true
  }
}
