import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPResponse: Sendable {
  public var status: Int
  /// Header names in lower case.
  public var headers: [String: String]
  public var body: Data

  public func header(_ name: String) -> String? { headers[name.lowercased()] }
}

/// Requests to the clients' interfaces. They're in containers of the harness, but what they answer still gets a size and a
/// time limit, like anything else that comes from outside.
public struct HTTPClient: Sendable {
  public static let maximumBody = 64 << 20
  let session: URLSession
  let timeout: TimeInterval

  public init(timeout: TimeInterval = 30) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = timeout
    configuration.timeoutIntervalForResource = timeout * 4
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCache = nil
    // Nothing of the harness goes through a proxy that the computer may have set up.
    configuration.connectionProxyDictionary = [:]
    session = URLSession(configuration: configuration)
    self.timeout = timeout
  }

  public func send(
    _ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil, limit: Int = HTTPClient.maximumBody
  ) async throws -> HTTPResponse {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = method
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    request.httpBody = body
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw InteropError.client("\(url.absoluteString) didn't answer with HTTP") }
    guard data.count <= limit else { throw InteropError.client("\(url.absoluteString) answered with \(data.count) bytes") }
    var fields: [String: String] = [:]
    for (name, value) in http.allHeaderFields {
      if let name = name as? String, let value = value as? String { fields[name.lowercased()] = value }
    }
    return HTTPResponse(status: http.statusCode, headers: fields, body: data)
  }
}

/// A `multipart/form-data` body.
public struct MultipartForm: Sendable {
  public let boundary = "interop-\(UUID().uuidString)"
  private var parts = Data()

  public init() {}

  public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

  public mutating func add(_ name: String, _ value: String) {
    parts.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
  }

  public mutating func add(_ name: String, file: Data, filename: String, type: String = "application/x-bittorrent") {
    parts.append(
      Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".utf8))
    parts.append(file)
    parts.append(Data("\r\n".utf8))
  }

  public var body: Data { parts + Data("--\(boundary)--\r\n".utf8) }
}

/// `application/x-www-form-urlencoded`.
public func formEncoded(_ fields: [(String, String)]) -> Data {
  // Only unreserved ASCII stays as it is; everything else, letters of other scripts too, is percent-encoded.
  let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
  let text = fields.map { name, value in
    "\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
  }
  return Data(text.joined(separator: "&").utf8)
}

/// The value of one cookie from `Set-Cookie`.
func cookie(named name: String, in response: HTTPResponse) -> String? {
  guard let header = response.header("set-cookie") else { return nil }
  // Several cookies may come joined with commas; the one asked for is found by its name either way.
  for part in header.split(whereSeparator: { $0 == ";" || $0 == "," }) {
    let pair = part.trimmingCharacters(in: .whitespaces)
    if pair.hasPrefix(name + "=") { return String(pair.dropFirst(name.count + 1)) }
  }
  return nil
}
