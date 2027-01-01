import Foundation
import Network
import NetworkRoute
import Synchronization

@testable import DownloadKit

/// Web servers inside the test, on this Mac only. URLSession reaches them as its proxy, so that one listener can be any
/// number of sites, each at an address of the documentation range 203.0.113.0/24, which counts as the public internet. Names
/// are looked up in a table of the test's own. Nothing goes to the real network.
final class TestServer: Sendable {
  struct Request: Sendable {
    var method: String
    var host: String
    /// With its query.
    var path: String
    /// Names in lower case.
    var headers: [String: String]

    subscript(_ name: String) -> String? { headers[name.lowercased()] }

    /// `Range: bytes=first-last`, with the last left out for "to the end".
    var range: (first: Int64, last: Int64?)? {
      guard let value = self["range"], value.hasPrefix("bytes="), !value.contains(",") else { return nil }
      let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
      guard parts.count == 2, let first = Int64(parts[0]) else { return nil }
      return (first, parts[1].isEmpty ? nil : Int64(parts[1]))
    }
  }

  enum Body: Sendable {
    case data(Data)
    /// The bytes of a file that's never stored: `byte` makes each from its place in the file.
    case generated(Range<Int64>, @Sendable (Int64) -> UInt8)

    var count: Int64 {
      switch self {
      case .data(let data): Int64(data.count)
      case .generated(let range, _): range.upperBound - range.lowerBound
      }
    }

    func bytes(_ range: Range<Int64>) -> Data {
      switch self {
      case .data(let data): Data(data[Int(range.lowerBound)..<Int(range.upperBound)])
      case .generated(let file, let byte): Data((range.lowerBound..<range.upperBound).map { byte(file.lowerBound + $0) })
      }
    }
  }

  struct Response: Sendable {
    var status = 200
    var headers: [String: String] = [:]
    var body = Body.data(Data())
    /// Whether `Content-Length` is sent. Without it, the body ends where the connection does.
    var sendsLength = true
    var chunk = 64 << 10
    /// A pause before each chunk.
    var delay: Duration = .zero
    /// The connection is closed after this many bytes of the body, whatever it said.
    var cutAfter: Int64?
    /// After this many bytes of the body nothing more comes, as from a connection that went quiet. It's closed a minute later.
    var stallAfter: Int64?

    init(status: Int = 200, headers: [String: String] = [:], body: Body = .data(Data())) {
      self.status = status
      self.headers = headers
      self.body = body
    }
  }

  typealias Handler = @Sendable (Request) -> Response

  private let listener: NWListener
  private let queue = DispatchQueue(label: "TestServer", attributes: .concurrent)
  private let routes = Mutex<[String: Handler]>([:])
  private let log = Mutex<[Request]>([])
  private let served = Mutex<[String: Int64]>([:])
  let port: UInt16

  private init(listener: NWListener, port: UInt16) {
    self.listener = listener
    self.port = port
  }

  static func start() async throws -> TestServer {
    #if canImport(Darwin)
    let (listener, port, holder) = try await listen()
    #else
    await Turns.shared.take()
    let listener: NWListener, port: UInt16, holder: Holder
    do { (listener, port, holder) = try await common.value } catch {
      await Turns.shared.give()
      throw error
    }
    #endif
    let server = TestServer(listener: listener, port: port)
    holder.server.withLock { $0 = server }
    return server
  }

  private static func listen() async throws -> (NWListener, UInt16, Holder) {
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
    return (listener, port, holder)
  }

  #if !canImport(Darwin)
  /// `URLSession` has one proxy there for the whole process, from its environment, which mustn't change while others read it. So
  /// there's one listener for all tests, and they take turns with it.
  private static let common = Task {
    let made = try await listen()
    setenv("http_proxy", "http://127.0.0.1:\(made.1)", 1)
    return made
  }

  private actor Turns {
    static let shared = Turns()
    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
      guard isTaken else { return isTaken = true }
      await withCheckedContinuation { waiting.append($0) }
    }

    func give() { if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() } }
  }

  private let isStopped = Mutex(false)
  #endif

  /// Connections can only be taken once the server knows its port, which the listener only says once it runs.
  private final class Holder: Sendable {
    let server = Mutex<TestServer?>(nil)
  }

  func stop() {
    #if canImport(Darwin)
    listener.cancel()
    #else
    let isFirst = isStopped.withLock { stopped in
      defer { stopped = true }
      return !stopped
    }
    if isFirst { Task { await Turns.shared.give() } }
    #endif
  }

  /// What a site at `host` answers.
  func route(_ host: String, _ handler: @escaping Handler) { routes.withLock { $0[host] = handler } }

  func requests(to host: String) -> [Request] { log.withLock { $0.filter { $0.host == host } } }

  /// The bytes of bodies a site has sent.
  func bytesServed(by host: String) -> Int64 { served.withLock { $0[host] ?? 0 } }

  /// A network for DownloadKit that goes through this server, and looks names up in `names`.
  func network(names: [String: [String]] = [:]) -> TestNetwork { TestNetwork(port: port, names: names) }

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
    let total = request.method == "HEAD" ? 0 : response.body.count
    var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\nConnection: close\r\n"
    if response.sendsLength { head += "Content-Length: \(response.body.count)\r\n" }
    for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) where name.lowercased() != "content-length" { head += "\(name): \(value)\r\n" }
    head += "\r\n"
    connection.send(content: Data(head.utf8), completion: .contentProcessed { [self] error in
      guard error == nil else { return connection.cancel() }
      sendBody(response, host: request.host, sent: 0, total: total, on: connection)
    })
  }

  private func sendBody(_ response: Response, host: String, sent: Int64, total: Int64, on connection: NWConnection) {
    if let cut = response.cutAfter, sent >= cut { return connection.cancel() }
    if let stall = response.stallAfter, sent >= stall, sent < total {
      queue.asyncAfter(deadline: .now() + 60) { connection.cancel() }
      return
    }
    guard sent < total else {
      connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
      return
    }
    var most = min(Int64(response.chunk), total - sent)
    if let cut = response.cutAfter { most = min(most, cut - sent) }
    if let stall = response.stallAfter { most = min(most, stall - sent) }
    // A constant, since the closures below are @Sendable and may not capture a var.
    let count = most
    let bytes = response.body.bytes(sent..<sent + count)
    let next: @Sendable () -> Void = { [self] in
      connection.send(content: bytes, completion: .contentProcessed { [self] error in
        guard error == nil else { return connection.cancel() }
        served.withLock { $0[host, default: 0] += count }
        sendBody(response, host: host, sent: sent + count, total: total, on: connection)
      })
    }
    if response.delay > .zero { queue.asyncAfter(deadline: .now() + response.delay.inSeconds, execute: next) } else { next() }
  }

  private static func reason(_ status: Int) -> String {
    switch status {
    case 200: "OK"
    case 206: "Partial Content"
    case 301: "Moved Permanently"
    case 302: "Found"
    case 403: "Forbidden"
    case 404: "Not Found"
    case 416: "Range Not Satisfiable"
    case 503: "Service Unavailable"
    default: "Status"
    }
  }

  // MARK: Files

  /// The bytes of the test files: different at every place, and the same every time.
  static func byte(_ offset: Int64) -> UInt8 { UInt8(truncatingIfNeeded: (offset &* 2_654_435_761) >> 13 ^ offset) }

  static func content(_ size: Int, _ byte: @Sendable (Int64) -> UInt8 = byte) -> Data { Data((0..<Int64(size)).map(byte)) }

  /// A file that's sent in parts when they're asked for, with a strong ETag, as RFC 9110 says: `If-Range` with another
  /// validator gets the whole file.
  static func file(
    _ request: Request, size: Int64, etag: String? = "\"v1\"", headers extra: [String: String] = [:], byte: @escaping @Sendable (Int64) -> UInt8 = byte
  ) -> Response {
    var headers = extra
    if let etag { headers["ETag"] = etag }
    headers["Accept-Ranges"] = "bytes"
    if let range = request.range, request["if-range"].map({ $0 == etag }) ?? true {
      let last = min(range.last ?? size - 1, size - 1)
      guard range.first < size, range.first <= last else { return Response(status: 416, headers: ["Content-Range": "bytes */\(size)"]) }
      headers["Content-Range"] = "bytes \(range.first)-\(last)/\(size)"
      return Response(status: 206, headers: headers, body: .generated(range.first..<last + 1, byte))
    }
    return Response(status: 200, headers: headers, body: .generated(0..<size, byte))
  }
}

/// Through the test's server, as its proxy, with names from a table: nothing reaches the real network.
struct TestNetwork: DownloadNetwork {
  let port: UInt16
  var names: [String: [String]]

  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    let settings = configuration()
    #if canImport(Darwin)
    settings.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port)]
    #endif
    return FixedDownloadSession(URLSession(configuration: settings, delegate: delegate, delegateQueue: HoldingQueue.forSession(of: delegate)))
  }

  func addresses(of host: String) async throws -> [String]? { names[host] ?? ["203.0.113.250"] }

  /// The other end is the proxy, so its address says nothing about the server.
  var connectsDirectly: Bool { false }

  func deviceAddresses() -> [String] { ["198.51.100.77"] }
}

/// A clock for tests that don't wait long: everything happens in milliseconds.
extension DownloadEngine.Timing {
  static var quick: DownloadEngine.Timing {
    var timing = DownloadEngine.Timing()
    timing.tick = .milliseconds(40)
    timing.stall = .seconds(4)
    timing.firstRetry = .milliseconds(20)
    timing.longestRetry = .milliseconds(200)
    timing.longestServerWait = .seconds(5)
    timing.offlineWait = .milliseconds(100)
    timing.settle = .milliseconds(120)
    timing.save = .milliseconds(50)
    return timing
  }
}

struct TimedOut: Error {}

/// A number that the test's handlers count with, since they run on the server's threads.
final class Count: Sendable {
  private let value = Mutex(0)

  /// Counts one more, and says which it is.
  @discardableResult
  func next() -> Int {
    value.withLock { value in
      value += 1
      return value
    }
  }

  var current: Int { value.withLock { $0 } }
}

/// A folder of its own for a test, removed afterwards.
struct Scratch {
  let root = FileManager.default.temporaryDirectory.appending(path: "DownloadKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  var downloads: URL { root.appending(path: "Downloads", directoryHint: .isDirectory) }
  var state: URL { root.appending(path: "State", directoryHint: .isDirectory) }

  init() throws {
    try FileManager.default.createDirectory(at: root.appending(path: "Downloads"), withIntermediateDirectories: true)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

extension DownloadEngine {
  /// The download once it's done or failed.
  func finished(_ id: DownloadID, within limit: Duration = .seconds(60)) async throws -> DownloadStatus {
    let stream = updates()
    return try await withThrowingTaskGroup(of: DownloadStatus?.self) { group in
      group.addTask {
        for await event in stream {
          if case .changed(let status) = event, status.id == id, status.state == .done || status.state == .failed { return status }
        }
        return nil
      }
      group.addTask {
        try await Task.sleep(for: limit)
        return nil
      }
      defer { group.cancelAll() }
      guard let first = try await group.next(), let status = first else { throw TimedOut() }
      return status
    }
  }

  /// Waits until `condition` holds for the download.
  func waitFor(_ id: DownloadID, within limit: Duration = .seconds(30), _ condition: @escaping @Sendable (DownloadStatus) -> Bool) async throws {
    let stream = updates()
    try await withThrowingTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await event in stream {
          if case .changed(let status) = event, status.id == id, condition(status) { return true }
        }
        return false
      }
      group.addTask {
        try await Task.sleep(for: limit)
        return false
      }
      defer { group.cancelAll() }
      guard try await group.next() == true else { throw TimedOut() }
    }
  }
}
