import Foundation

#if canImport(FoundationXML)
import FoundationXML
#endif

/// XML-RPC, which rTorrent speaks.
public indirect enum XMLRPCValue: Sendable, Hashable {
  case int(Int64)
  case bool(Bool)
  case string(String)
  case double(Double)
  case base64(Data)
  case array([XMLRPCValue])
  case structure([String: XMLRPCValue])
  case null

  public var intValue: Int64? {
    switch self {
    case .int(let value): value
    case .string(let text): Int64(text)
    case .bool(let value): value ? 1 : 0
    default: nil
    }
  }

  public var stringValue: String? {
    switch self {
    case .string(let text): text
    case .int(let value): String(value)
    default: nil
    }
  }

  public var arrayValue: [XMLRPCValue]? { if case .array(let items) = self { items } else { nil } }
}

public enum XMLRPC {
  /// Larger answers aren't from rTorrent.
  public static let maximumSize = 16 << 20
  static let maximumDepth = 32
  static let maximumElements = 2_000_000

  public static func call(_ method: String, _ parameters: [XMLRPCValue]) -> Data {
    var xml = "<?xml version=\"1.0\"?><methodCall><methodName>\(escape(method))</methodName><params>"
    for parameter in parameters { xml += "<param>\(encode(parameter))</param>" }
    xml += "</params></methodCall>"
    return Data(xml.utf8)
  }

  static func encode(_ value: XMLRPCValue) -> String {
    switch value {
    case .int(let number): "<value><i8>\(number)</i8></value>"
    case .bool(let flag): "<value><boolean>\(flag ? 1 : 0)</boolean></value>"
    case .string(let text): "<value><string>\(escape(text))</string></value>"
    case .double(let number): "<value><double>\(number)</double></value>"
    case .base64(let data): "<value><base64>\(data.base64EncodedString())</base64></value>"
    case .array(let items): "<value><array><data>\(items.map(encode).joined())</data></array></value>"
    case .structure(let members):
      "<value><struct>\(members.sorted { $0.key < $1.key }.map { "<member><name>\(escape($0.key))</name>\(encode($0.value))</member>" }.joined())</struct></value>"
    case .null: "<value><nil/></value>"
    }
  }

  static func escape(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.utf8.count)
    for character in text.unicodeScalars {
      switch character {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      default: out.unicodeScalars.append(character)
      }
    }
    return out
  }

  /// The value of a `methodResponse`. A fault becomes an error with its message.
  public static func parseResponse(_ data: Data) throws -> XMLRPCValue {
    guard data.count <= maximumSize else { throw InteropError.client("XML-RPC answer of \(data.count) bytes") }
    // XML-RPC has no document types. Without them, nothing can expand into something huge or point to a file.
    if data.range(of: Data("<!".utf8)) != nil { throw InteropError.client("XML-RPC answer with a document type") }
    let reader = XMLRPCReader()
    let parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.delegate = reader
    guard parser.parse(), reader.failure == nil else {
      throw InteropError.client("Unreadable XML-RPC answer: \(reader.failure ?? parser.parserError.map { String(describing: $0) } ?? "?")")
    }
    guard let value = reader.values.first else { throw InteropError.client("XML-RPC answer without a value") }
    if reader.isFault {
      if case .structure(let members) = value {
        throw InteropError.client("XML-RPC fault \(members["faultCode"]?.intValue ?? 0): \(members["faultString"]?.stringValue ?? "")")
      }
      throw InteropError.client("XML-RPC fault")
    }
    return value
  }
}

/// Builds values from the parser's events: each `<value>` is a frame on a stack until it ends.
final class XMLRPCReader: NSObject, XMLParserDelegate {
  enum Container {
    case none
    case array([XMLRPCValue])
    case structure([String: XMLRPCValue], pendingName: String?)
  }

  struct Frame {
    var container = Container.none
    var type: String?
    var isInsideType = false
    var text = ""

    /// A value without a type is a string, and its text is its content.
    var isUntyped: Bool {
      guard type == nil else { return false }
      if case .none = container { return true }
      return false
    }
  }

  var stack: [Frame] = []
  var values: [XMLRPCValue] = []
  var isFault = false
  var failure: String?
  var elements = 0
  var name: String?

  static let scalarTypes: Set<String> = ["int", "i4", "i8", "boolean", "string", "double", "base64", "nil", "dateTime.iso8601"]

  func fail(_ parser: XMLParser, _ why: String) {
    if failure == nil { failure = why }
    parser.abortParsing()
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
    attributes attributeDict: [String: String] = [:]
  ) {
    elements += 1
    guard elements <= XMLRPC.maximumElements else { return fail(parser, "too many elements") }
    switch elementName {
    case "fault":
      isFault = true
    case "value":
      guard stack.count < XMLRPC.maximumDepth else { return fail(parser, "nested too deeply") }
      stack.append(Frame())
    case "array":
      guard !stack.isEmpty else { return fail(parser, "array outside a value") }
      stack[stack.count - 1].container = .array([])
    case "struct":
      guard !stack.isEmpty else { return fail(parser, "struct outside a value") }
      stack[stack.count - 1].container = .structure([:], pendingName: nil)
    case "name":
      name = ""
    case _ where XMLRPCReader.scalarTypes.contains(elementName):
      guard !stack.isEmpty else { return fail(parser, "\(elementName) outside a value") }
      stack[stack.count - 1].type = elementName
      stack[stack.count - 1].isInsideType = true
      stack[stack.count - 1].text = ""
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    if name != nil {
      name! += string
    } else if let frame = stack.last, frame.isInsideType || frame.isUntyped {
      guard frame.text.utf8.count + string.utf8.count <= XMLRPC.maximumSize else { return fail(parser, "text too long") }
      stack[stack.count - 1].text += string
    }
  }

  func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
    switch elementName {
    case "name":
      guard let finished = name else { return }
      name = nil
      if let frame = stack.last, case .structure(let members, _) = frame.container {
        stack[stack.count - 1].container = .structure(members, pendingName: finished)
      }
    case "value":
      guard let frame = stack.popLast() else { return fail(parser, "unbalanced value") }
      guard let value = Self.value(of: frame) else { return fail(parser, "unreadable \(frame.type ?? "value")") }
      guard let parent = stack.last else {
        values.append(value)
        return
      }
      switch parent.container {
      case .array(var items):
        items.append(value)
        stack[stack.count - 1].container = .array(items)
      case .structure(var members, let pending):
        guard let pending else { return fail(parser, "member without a name") }
        members[pending] = value
        stack[stack.count - 1].container = .structure(members, pendingName: nil)
      case .none:
        fail(parser, "value inside a value")
      }
    case _ where XMLRPCReader.scalarTypes.contains(elementName):
      if !stack.isEmpty { stack[stack.count - 1].isInsideType = false }
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) {
    if failure == nil { failure = String(describing: parseError) }
  }

  static func value(of frame: Frame) -> XMLRPCValue? {
    switch frame.container {
    case .array(let items): return .array(items)
    case .structure(let members, _): return .structure(members)
    case .none: break
    }
    let text = frame.text.trimmingCharacters(in: .whitespacesAndNewlines)
    switch frame.type {
    case "int", "i4", "i8": return Int64(text).map(XMLRPCValue.int)
    case "boolean": return text == "1" ? .bool(true) : text == "0" ? .bool(false) : nil
    case "double": return Double(text).map(XMLRPCValue.double)
    case "base64": return Data(base64Encoded: text.filter { !$0.isWhitespace }).map(XMLRPCValue.base64)
    case "nil": return .null
    case "dateTime.iso8601": return .string(text)
    default: return .string(frame.text)
    }
  }
}
