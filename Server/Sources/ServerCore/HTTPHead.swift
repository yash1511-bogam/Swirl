import Foundation

/// The head of an HTTP/1.x request to the status or streaming addresses, read with limits: whoever sends something else is
/// sent away before anything else happens.
public struct HTTPRequestHead: Sendable, Equatable {
  public static let maximumSize = 8 << 10
  static let maximumTarget = 2048
  static let maximumHeaders = 64

  public var method: String
  /// The path as it was sent, without the query.
  public var path: String
  public var query: [String: String]
  /// By lowercase name. Repeated ones are joined with commas.
  public var headers: [String: String]

  public enum Problem: Error, Equatable {
    case tooLarge, malformed, version
  }

  /// The head and its length once all of it has come, or nil while more is needed.
  public static func parse(_ bytes: [UInt8]) throws -> (head: HTTPRequestHead, length: Int)? {
    guard let end = Self.end(of: bytes) else {
      if bytes.count >= maximumSize { throw Problem.tooLarge }
      return nil
    }
    guard end <= maximumSize else { throw Problem.tooLarge }
    let text = bytes[..<end]
    for byte in text where byte == 0 || byte == 0x7F || (byte < 0x20 && byte != 0x0D && byte != 0x0A && byte != 0x09) {
      throw Problem.malformed
    }
    let lines = String(decoding: text, as: UTF8.self).components(separatedBy: "\r\n")
    let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
    guard request.count == 3 else { throw Problem.malformed }
    let method = String(request[0]), target = String(request[1])
    guard (1...16).contains(method.utf8.count), method.utf8.allSatisfy({ $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") }) else {
      throw Problem.malformed
    }
    guard request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { throw Problem.version }
    guard target.hasPrefix("/"), target.utf8.count <= maximumTarget, target.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else {
      throw Problem.malformed
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() where !line.isEmpty {
      guard headers.count < maximumHeaders, let colon = line.firstIndex(of: ":") else { throw Problem.malformed }
      // A lone CR or LF ends a line for some readers and not for others, which is how requests are smuggled too.
      guard !line.utf8.contains(0x0D), !line.utf8.contains(0x0A) else { throw Problem.malformed }
      let name = line[..<colon]
      // Folded lines and spaces before the colon are how requests are smuggled.
      guard !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }) else {
        throw Problem.malformed
      }
      let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
      let key = name.lowercased()
      headers[key] = headers[key].map { "\($0), \(value)" } ?? value
    }
    let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
    var query: [String: String] = [:]
    if parts.count == 2 {
      for pair in parts[1].split(separator: "&").prefix(16) {
        let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let key = String(halves[0]).removingPercentEncoding, !key.isEmpty else { continue }
        let value = halves.count == 2 ? String(halves[1]).replacing("+", with: " ").removingPercentEncoding ?? "" : ""
        query[key] = value
      }
    }
    return (HTTPRequestHead(method: method, path: String(parts[0]), query: query, headers: headers), end + 4)
  }

  /// Where the empty line that ends the head begins.
  private static func end(of bytes: [UInt8]) -> Int? {
    guard bytes.count >= 4 else { return nil }
    for index in 0...(bytes.count - 4) where bytes[index] == 0x0D && bytes[index + 1] == 0x0A && bytes[index + 2] == 0x0D && bytes[index + 3] == 0x0A {
      return index
    }
    return nil
  }

  /// A whole response without a body of its own beyond `body`.
  public static func response(_ status: Int, _ reason: String, type: String = "text/plain; charset=utf-8", body: Data, isHead: Bool = false, extra: [String] = []) -> Data {
    var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
    head += "X-Content-Type-Options: nosniff\r\nConnection: close\r\n"
    for line in extra { head += line + "\r\n" }
    var data = Data((head + "\r\n").utf8)
    if !isHead { data.append(body) }
    return data
  }
}
