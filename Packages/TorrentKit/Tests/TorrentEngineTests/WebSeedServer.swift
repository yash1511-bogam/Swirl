import DownloadKit
import Foundation
import Network
import NetworkRoute
import Synchronization

/// Web servers for web seeds inside the test, on this Mac only, as DownloadKit's tests have them. URLSession reaches them as
/// its proxy, so that one listener can be any number of sites at addresses of the documentation range, which counts as the
/// public internet. Nothing goes to the real network.
final class WebSeedServer: Sendable {
  struct Request: Sendable {
    var method: String
    var host: String
    /// Percent-encoded, with its query.
    var path: String
    /// Names in lower case.
    var headers: [String: String]

    subscript(_ name: String) -> String? { headers[name.lowercased()] }

    /// `Range: bytes=first-last`.
    var range: (first: Int64, last: Int64?)? {
      guard let value = self["range"], value.hasPrefix("bytes="), !value.contains(",") else { return nil }
      let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
      guard parts.count == 2, let first = Int64(parts[0]) else { return nil }
      return (first, parts[1].isEmpty ? nil : Int64(parts[1]))
    }

    /// The path without its query, decoded.
    var name: String { String(path.split(separator: "?", maxSplits: 1).first ?? "").removingPercentEncoding ?? path }

    /// The query's values, each decoded to its bytes.
    var query: [String: Data] {
      guard let text = path.split(separator: "?", maxSplits: 1).dropFirst().first else { return [:] }
      var values: [String: Data] = [:]
      for pair in text.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { continue }
        let utf8 = Array(parts[1].utf8)
        var bytes = [UInt8](), index = 0
        while index < utf8.count {
          if utf8[index] == UInt8(ascii: "%"), index + 2 < utf8.count,
            let value = UInt8(String(decoding: utf8[(index + 1)...(index + 2)], as: UTF8.self), radix: 16)
          {
            bytes.append(value)
            index += 3
          } else {
            bytes.append(utf8[index])
            index += 1
          }
        }
        values[String(parts[0])] = Data(bytes)
      }
      return values
    }
  }

  struct Response: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var chunk = 64 << 10
    /// A pause before each chunk.
    var delay: Duration = .zero
    /// After this many bytes of the body nothing more comes, and it's closed a minute later.
    var stallAfter: Int?

    init(status: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
      self.status = status
      self.headers = headers
      self.body = body
    }
  }

  typealias Handler = @Sendable (Request) -> Response

  private let listener: NWListener
  private let queue = DispatchQueue(label: "WebSeedServer", attributes: .concurrent)
  private let routes = Mutex<[String: Handler]>([:])
  private let log = Mutex<[Request]>([])
  let port: UInt16

  private init(listener: NWListener, port: UInt16) {
    self.listener = listener
    self.port = port
  }

  static func start() async throws -> WebSeedServer {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let (ready, continuation) = AsyncStream<UInt16>.makeStream()
    listener.stateUpdateHandler = { [weak listener] state in
      if case .ready = state, let port = listener?.port { continuation.yield(port.rawValue) }
      if case .failed = state { continuation.finish() }
    }
    let holder = Holder()
    listener.newConnectionHandler = { connection in
      guard let server = holder.server.withLock({ $0 }) else { return connection.cancel() }
      server.serve(connection)
    }
    listener.start(queue: .global())
    guard let port = await ready.first(where: { _ in true }) else { throw URLError(.cannotConnectToHost) }
    let server = WebSeedServer(listener: listener, port: port)
    holder.server.withLock { $0 = server }
    return server
  }

  private final class Holder: Sendable {
    let server = Mutex<WebSeedServer?>(nil)
  }

  func stop() { listener.cancel() }

  func route(_ host: String, _ handler: @escaping Handler) { routes.withLock { $0[host] = handler } }

  func requests(to host: String) -> [Request] { log.withLock { $0.filter { $0.host == host } } }

  /// A network for the range loader that goes through this server, and looks names up in `names`.
  func network(names: [String: [String]] = [:]) -> SeedTestNetwork { SeedTestNetwork(port: port, names: names) }

  /// A file of the torrent, sent in parts when they're asked for, with a strong ETag (RFC 9110).
  static func file(_ request: Request, _ data: Data, etag: String = "\"v1\"") -> Response {
    let size = data.count
    var headers = ["ETag": etag, "Accept-Ranges": "bytes"]
    if let range = request.range, request["if-range"].map({ $0 == etag }) ?? true {
      let last = min(Int(range.last ?? Int64(size - 1)), size - 1)
      guard Int(range.first) < size, Int(range.first) <= last else { return Response(status: 416, headers: ["Content-Range": "bytes */\(size)"]) }
      headers["Content-Range"] = "bytes \(range.first)-\(last)/\(size)"
      return Response(status: 206, headers: headers, body: Data(data[Int(range.first)...last]))
    }
    return Response(status: 200, headers: headers, body: data)
  }

  // MARK: Serving

  private func serve(_ connection: NWConnection) {
    connection.start(queue: queue)
    readHead(connection, Data())
  }

  private func readHead(_ connection: NWConnection, _ buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
      var buffer = buffer
      if let data { buffer.append(data) }
      if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
        guard let request = Self.parse(String(decoding: buffer[..<end.lowerBound], as: UTF8.self)) else { return connection.cancel() }
        log.withLock { $0.append(request) }
        let handler = routes.withLock { $0[request.host] }
        send(handler?(request) ?? Response(status: 404), for: request, on: connection)
      } else if isComplete || error != nil || buffer.count > 65_536 {
        connection.cancel()
      } else {
        readHead(connection, buffer)
      }
    }
  }

  static func parse(_ head: String) -> Request? {
    let lines = head.components(separatedBy: "\r\n")
    let first = lines[0].split(separator: " ")
    guard first.count >= 2 else { return nil }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let target = String(first[1])
    var host = headers["host"] ?? "", path = target
    // A proxy is asked with the whole address.
    if let url = URL(string: target), let name = url.host() {
      host = name
      path = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
    }
    host = host.split(separator: ":").first.map(String.init) ?? host
    return Request(method: String(first[0]), host: host, path: path, headers: headers)
  }

  private func send(_ response: Response, for request: Request, on connection: NWConnection) {
    var head = "HTTP/1.1 \(response.status) Status\r\nConnection: close\r\nContent-Length: \(response.body.count)\r\n"
    for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
    head += "\r\n"
    let body = request.method == "HEAD" ? Data() : response.body
    connection.send(content: Data(head.utf8), completion: .contentProcessed { [self] error in
      guard error == nil else { return connection.cancel() }
      sendBody(response, body, sent: 0, on: connection)
    })
  }

  private func sendBody(_ response: Response, _ body: Data, sent: Int, on connection: NWConnection) {
    if let stall = response.stallAfter, sent >= stall, sent < body.count {
      queue.asyncAfter(deadline: .now() + 60) { connection.cancel() }
      return
    }
    guard sent < body.count else {
      connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
      return
    }
    // A constant, so that the closures below may take it along.
    let count = min(response.chunk, body.count - sent, (response.stallAfter ?? .max) - sent)
    let bytes = Data(body[sent..<sent + count])
    let next: @Sendable () -> Void = { [self] in
      connection.send(content: bytes, completion: .contentProcessed { [self] error in
        guard error == nil else { return connection.cancel() }
        sendBody(response, body, sent: sent + count, on: connection)
      })
    }
    if response.delay > .zero {
      let parts = response.delay.components
      queue.asyncAfter(deadline: .now() + Double(parts.seconds) + Double(parts.attoseconds) / 1e18, execute: next)
    } else {
      next()
    }
  }
}

/// Through the test's server, as its proxy, with names from a table: nothing reaches the real network.
struct SeedTestNetwork: DownloadNetwork {
  let port: UInt16
  var names: [String: [String]]

  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    let settings = configuration()
    #if canImport(Darwin)
    settings.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port)]
    return FixedDownloadSession(URLSession(configuration: settings, delegate: delegate, delegateQueue: nil))
    #else
    return StraightSession(session: URLSession(configuration: settings, delegate: delegate, delegateQueue: HoldingQueue.forSession(of: delegate)), port: port)
    #endif
  }

  #if !canImport(Darwin)
  /// A session can't have a proxy of its own there, so requests go straight to the test's server, which reads their site in `Host`.
  private struct StraightSession: DownloadSession {
    let session: URLSession
    let port: UInt16

    func task(for request: URLRequest) async throws -> URLSessionDataTask {
      var request = request
      guard let url = request.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw URLError(.badURL) }
      request.setValue(url.host(), forHTTPHeaderField: "Host")
      parts.host = "127.0.0.1"
      parts.port = Int(port)
      request.url = parts.url
      return session.dataTask(with: request)
    }

    func close() { session.invalidateAndCancel() }
  }
  #endif

  func addresses(of host: String) async throws -> [String]? { names[host] ?? ["203.0.113.250"] }

  /// The other end is the proxy, so its address says nothing about the server.
  var connectsDirectly: Bool { false }

  func deviceAddresses() -> [String] { ["198.51.100.77"] }
}
