import Foundation
import RemoteKit
import ServerCore

/// A whole request to one of the interfaces: its head, read with ServerCore's limits, and its body, which the listener only
/// reads once the head allows it, up to the interface's limit.
public struct HTTPRequest: Sendable {
  public var head: HTTPRequestHead
  public var body: Data
  /// The address of whoever connected, from the socket. Only for limits and waits: it's never written anywhere.
  public var peer: String

  public init(head: HTTPRequestHead, body: Data = Data(), peer: String) {
    self.head = head
    self.body = body
    self.peer = peer
  }

  public var method: String { head.method }
  public var path: String { head.path }
  public func header(_ name: String) -> String? { head.headers[name.lowercased()] }

  /// The fields of the query and of a form in the body (`application/x-www-form-urlencoded` or `multipart/form-data`), the
  /// body's taking precedence, as qBittorrent reads them.
  public var fields: [String: String] {
    var result = head.query
    let type = header("content-type")?.lowercased() ?? ""
    if type.hasPrefix("application/x-www-form-urlencoded") {
      for (key, value) in Form.decode(body) { result[key] = value }
    } else if type.hasPrefix("multipart/form-data"), let parts = Multipart.parse(body, type: header("content-type") ?? "") {
      for part in parts where part.filename == nil { result[part.name] = String(decoding: part.data, as: UTF8.self) }
    }
    return result
  }

  /// The files of a `multipart/form-data` body, with the name of their field.
  public var files: [Multipart.Part] {
    guard let type = header("content-type"), type.lowercased().hasPrefix("multipart/form-data"), let parts = Multipart.parse(body, type: type) else { return [] }
    return parts.filter { $0.filename != nil }
  }

  /// The cookies the request came with, by name.
  public var cookies: [String: String] {
    var result: [String: String] = [:]
    for pair in (header("cookie") ?? "").split(separator: ";").prefix(32) {
      let halves = pair.split(separator: "=", maxSplits: 1)
      guard halves.count == 2 else { continue }
      result[halves[0].trimmingCharacters(in: .whitespaces)] = halves[1].trimmingCharacters(in: .whitespaces)
    }
    return result
  }
}

/// An answer, written out by the listener.
public struct HTTPResponse: Sendable, Equatable {
  public var status: Int
  public var headers: [Header]
  public var body: Data

  public struct Header: Sendable, Equatable {
    public var name: String
    public var value: String
    public init(_ name: String, _ value: String) {
      self.name = name
      self.value = value
    }
  }

  public init(status: Int, headers: [Header] = [], body: Data = Data()) {
    self.status = status
    self.headers = headers
    self.body = body
  }

  public static func text(_ status: Int, _ text: String, type: String = "text/plain; charset=UTF-8") -> HTTPResponse {
    HTTPResponse(status: status, headers: [Header("Content-Type", type)], body: Data(text.utf8))
  }

  public static func json(_ value: JSONValue, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, headers: [Header("Content-Type", "application/json")], body: value.serialized)
  }

  public func header(_ name: String) -> String? { headers.first { $0.name.lowercased() == name.lowercased() }?.value }

  public mutating func add(_ name: String, _ value: String) { headers.append(Header(name, value)) }

  public static func reason(_ status: Int) -> String {
    switch status {
    case 100: "Continue"
    case 200: "OK"
    case 204: "No Content"
    case 400: "Bad Request"
    case 401: "Unauthorized"
    case 403: "Forbidden"
    case 404: "Not Found"
    case 405: "Method Not Allowed"
    case 409: "Conflict"
    case 411: "Length Required"
    case 413: "Payload Too Large"
    case 415: "Unsupported Media Type"
    case 421: "Misdirected Request"
    case 429: "Too Many Requests"
    case 431: "Request Header Fields Too Large"
    case 500: "Internal Server Error"
    case 501: "Not Implemented"
    case 503: "Service Unavailable"
    case 505: "HTTP Version Not Supported"
    default: "Error"
    }
  }

  /// The bytes on the connection. Headers that a program sets itself go before the ones every answer has.
  public func serialized(isHead: Bool = false, keepsOpen: Bool = false) -> Data {
    var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    for header in headers where !header.value.contains("\r") && !header.value.contains("\n") { text += "\(header.name): \(header.value)\r\n" }
    text += "Content-Length: \(body.count)\r\n"
    if header("Cache-Control") == nil { text += "Cache-Control: no-store\r\n" }
    text += "X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n"
    text += "Content-Security-Policy: default-src 'none'; frame-ancestors 'none'\r\n"
    text += keepsOpen ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
    var data = Data(text.utf8)
    if !isHead { data.append(body) }
    return data
  }
}

/// `application/x-www-form-urlencoded`, with limits.
public enum Form {
  public static func decode(_ body: Data) -> [String: String] { decode(String(decoding: body.prefix(4 << 20), as: UTF8.self)) }

  public static func decode(_ text: String) -> [String: String] {
    var result: [String: String] = [:]
    for pair in text.split(separator: "&").prefix(256) {
      let halves = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard let key = String(halves[0]).replacing("+", with: " ").removingPercentEncoding, !key.isEmpty else { continue }
      let value = halves.count == 2 ? String(halves[1]).replacing("+", with: " ").removingPercentEncoding ?? "" : ""
      result[key] = value
    }
    return result
  }

  public static func encode(_ fields: [(String, String)]) -> String {
    // ASCII only: `alphanumerics` has every letter of Unicode, which would go out unencoded.
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return fields.map { key, value in
      (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }.joined(separator: "&")
  }
}

/// `multipart/form-data` (RFC 7578), as qBittorrent's `torrents/add` takes torrent files: at most 64 parts, each with a head of
/// at most 2 KB.
public enum Multipart {
  public struct Part: Sendable, Equatable {
    public var name: String
    public var filename: String?
    public var data: Data
  }

  public static func boundary(of type: String) -> String? {
    for parameter in type.split(separator: ";").dropFirst() {
      let halves = parameter.split(separator: "=", maxSplits: 1)
      guard halves.count == 2, halves[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else { continue }
      var value = halves[1].trimmingCharacters(in: .whitespaces)
      if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
      // RFC 2046 allows 1 to 70 characters.
      return (1...70).contains(value.utf8.count) ? value : nil
    }
    return nil
  }

  public static func parse(_ body: Data, type: String) -> [Part]? {
    guard let boundary = boundary(of: type) else { return nil }
    let bytes = [UInt8](body)
    let delimiter = Array(("--" + boundary).utf8)
    var parts: [Part] = []
    guard var position = find(delimiter, in: bytes, from: 0) else { return nil }
    while parts.count < 64 {
      position += delimiter.count
      // "--" after a delimiter ends the body.
      if position + 1 < bytes.count, bytes[position] == 0x2D, bytes[position + 1] == 0x2D { return parts }
      guard position + 1 < bytes.count, bytes[position] == 0x0D, bytes[position + 1] == 0x0A else { return nil }
      position += 2
      guard let headEnd = find([0x0D, 0x0A, 0x0D, 0x0A], in: bytes, from: position), headEnd - position <= 2048 else { return nil }
      let head = String(decoding: bytes[position..<headEnd], as: UTF8.self)
      let start = headEnd + 4
      guard let next = find([0x0D, 0x0A] + delimiter, in: bytes, from: start) else { return nil }
      var name: String?
      var filename: String?
      for line in head.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("content-disposition:") {
        name = parameter("name", in: line)
        filename = parameter("filename", in: line)
      }
      guard let name else { return nil }
      parts.append(Part(name: name, filename: filename, data: Data(bytes[start..<next])))
      position = next + 2
    }
    return parts
  }

  static func parameter(_ key: String, in line: String) -> String? {
    for piece in line.split(separator: ";").dropFirst() {
      let halves = piece.split(separator: "=", maxSplits: 1)
      guard halves.count == 2, halves[0].trimmingCharacters(in: .whitespaces).lowercased() == key else { continue }
      var value = halves[1].trimmingCharacters(in: .whitespaces)
      if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
      return String(value.prefix(1024))
    }
    return nil
  }

  static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
    guard !needle.isEmpty, haystack.count >= needle.count, start <= haystack.count - needle.count else { return nil }
    let first = needle[0]
    var index = start
    while index <= haystack.count - needle.count {
      if haystack[index] == first, haystack[index..<index + needle.count].elementsEqual(needle) { return index }
      index += 1
    }
    return nil
  }

  /// A body with fields and files, for tests and for programs that send them.
  public static func make(boundary: String, fields: [(String, String)], files: [(name: String, filename: String, data: Data)]) -> Data {
    var data = Data()
    for (name, value) in fields {
      data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    for file in files {
      data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(file.name)\"; filename=\"\(file.filename)\"\r\n".utf8))
      data.append(Data("Content-Type: application/x-bittorrent\r\n\r\n".utf8))
      data.append(file.data)
      data.append(Data("\r\n".utf8))
    }
    data.append(Data("--\(boundary)--\r\n".utf8))
    return data
  }
}
