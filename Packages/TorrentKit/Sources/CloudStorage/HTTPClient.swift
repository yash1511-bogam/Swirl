import Foundation
import Synchronization

/// Requests to cloud services, tried again when the network or the service has a bad moment.
struct HTTPClient: Sendable {
  typealias Response = (data: Data, http: HTTPURLResponse)

  /// Only tests replace it, with services that are simulated.
  nonisolated(unsafe) static var session = makeSession()

  static func makeSession(simulating services: [AnyClass] = []) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 60
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 8
    #if !os(Android)  // There, 1.2 is the least it accepts anyway.
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    #endif
    if !services.isEmpty { configuration.protocolClasses = services }
    return URLSession(configuration: configuration, delegate: Loader(), delegateQueue: nil)
  }

  /// More than any list or answer needs. Parts of files have their own limit: see `readPart`.
  static let answerLimit = 32 << 20

  /// - Parameters:
  ///   - attempts: How often to try. Uploading a part of a large file is worth more patience.
  ///   - limit: How many bytes the answer may have. A larger one is stopped, and never kept in memory.
  ///   - problem: What a response means if it isn't a success. Nil lets it through.
  ///   - request: Makes the request. It's asked again each time, because signatures and tokens expire.
  static func send(
    attempts: Int = 3, body: Data? = nil, limit: Int = answerLimit, progress: (@Sendable (Int64) -> Void)? = nil,
    problem: @Sendable (Response) async -> CloudError?, request: @Sendable () async throws -> URLRequest
  ) async throws -> Response {
    var attempt = 1
    while true {
      try Task.checkCancellation()
      let failure: any Error
      var delay = Double(1 << min(attempt - 1, 4))
      do {
        var request = try await request()
        // Set by hand because URLSession would otherwise claim it's a web form, which breaks signatures.
        if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
          request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let session = session
        guard let loader = session.delegate as? Loader else { throw CloudError.busy }
        let (data, response) = try await loader.load(request, body, limit: limit, progress: progress, in: session)
        guard let http = response as? HTTPURLResponse else { throw CloudError.busy }
        let result = Response(data, http)
        if [408, 429, 500, 502, 503, 504].contains(http.statusCode) {
          failure = CloudError.busy
          if let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) { delay = min(max(wait, delay), 60) }
        } else if let problem = await problem(result) {
          throw problem
        } else {
          return result
        }
      } catch {
        let known = CloudError.from(error)
        guard let known = known as? CloudError, known.isTemporary else { throw known }
        failure = known
      }
      progress?(0)
      guard attempt < attempts else { throw failure }
      attempt += 1
      try await Task.sleep(for: .seconds(delay * Double.random(in: 0.8...1.2)))
    }
  }

  /// Reads part of a file. Some services ignore which part was asked for and send the whole file. A small one is cut to size, and a
  /// large one is stopped, because it could fill the memory.
  static func readPart(
    _ range: Range<Int64>, problem: @Sendable (Response) async -> CloudError?, request: @Sendable () async throws -> URLRequest
  ) async throws -> Data {
    let answer = try await send(limit: range.count + (1 << 20), problem: problem, request: request)
    guard answer.http.statusCode != 206 else { return answer.data }
    // A copy, because a slice would keep all of it in memory.
    return Data(answer.data.dropFirst(Int(range.lowerBound)).prefix(range.count))
  }

  /// Runs the requests of a session, and stops answers that are too large while they arrive.
  private final class Loader: NSObject, URLSessionDataDelegate, Sendable {
    private struct Load {
      var limit: Int
      var progress: (@Sendable (Int64) -> Void)?
      var data = Data()
      var response: URLResponse?
      var isTooLarge = false
      var continuation: CheckedContinuation<(Data, URLResponse), any Error>
    }
    private let loads = Mutex<[Int: Load]>([:])

    func load(
      _ request: URLRequest, _ body: Data?, limit: Int, progress: (@Sendable (Int64) -> Void)?, in session: URLSession
    ) async throws -> (Data, URLResponse) {
      let task = if let body { session.uploadTask(with: request, from: body) } else { session.dataTask(with: request) }
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          loads.withLock { $0[task.taskIdentifier] = Load(limit: limit, progress: progress, continuation: continuation) }
          task.resume()
          // Cancelled before it was noted, it may already be over, and then nobody would ever answer.
          if Task.isCancelled, let load = loads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) {
            task.cancel()
            load.continuation.resume(throwing: CancellationError())
          }
        }
      } onCancel: {
        task.cancel()
      }
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      let isFine = loads.withLock { loads in
        guard let limit = loads[dataTask.taskIdentifier]?.limit else { return false }
        loads[dataTask.taskIdentifier]?.response = response
        // It's -1 if the service doesn't say.
        guard response.expectedContentLength > Int64(limit) else { return true }
        loads[dataTask.taskIdentifier]?.isTooLarge = true
        return false
      }
      completionHandler(isFine ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      let isFine = loads.withLock { loads in
        guard let load = loads[dataTask.taskIdentifier], !load.isTooLarge else { return false }
        guard load.data.count + data.count <= load.limit else {
          loads[dataTask.taskIdentifier]?.isTooLarge = true
          loads[dataTask.taskIdentifier]?.data = Data()
          return false
        }
        loads[dataTask.taskIdentifier]?.data.append(data)
        return true
      }
      if !isFine { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
      guard let load = loads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
      if load.isTooLarge {
        load.continuation.resume(throwing: CloudError.server(String(localized: "The server sent much more than expected.")))
      } else if let error {
        load.continuation.resume(throwing: error)
      } else if let response = load.response ?? task.response {
        load.continuation.resume(returning: (load.data, response))
      } else {
        load.continuation.resume(throwing: CloudError.busy)
      }
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
      loads.withLock { $0[task.taskIdentifier]?.progress }?(totalBytesSent)
    }

    /// Redirects are left to the caller: following one by itself would hand the keys in the request to another server.
    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}

extension HTTPURLResponse {
  var isSuccess: Bool { (200..<300).contains(statusCode) }
}

/// What's been sent of each part, added up.
final class PartProgress: Sendable {
  private let before: Int64
  private let sent = Mutex<[Int: Int64]>([:])

  init(before: Int64) { self.before = before }

  func update(_ index: Int, _ bytes: Int64) -> Int64 {
    sent.withLock {
      $0[index] = bytes
      return $0.values.reduce(before, +)
    }
  }
}

/// Runs work on many things, a few at a time.
func forEachConcurrently<Element: Sendable>(
  _ elements: [Element], atOnce: Int = 8, _ work: @escaping @Sendable (Element) async throws -> Void
) async throws {
  try await withThrowingTaskGroup(of: Void.self) { group in
    var iterator = elements.makeIterator()
    for _ in 0..<atOnce { if let element = iterator.next() { group.addTask { try await work(element) } } }
    while try await group.next() != nil {
      if let element = iterator.next() { group.addTask { try await work(element) } }
    }
  }
}

/// Just enough XML for what S3 and Azure answer.
final class XMLElement {
  let name: String
  fileprivate(set) var text = ""
  fileprivate(set) var children: [XMLElement] = []
  init(name: String) { self.name = name }

  subscript(name: String) -> XMLElement? { children.first { $0.name == name } }
  func all(_ name: String) -> [XMLElement] { children.filter { $0.name == name } }
  /// The text of an element inside this one, such as "Properties/Content-Length".
  func text(_ path: String) -> String? {
    path.split(separator: "/").reduce(self as XMLElement?) { $0?[String($1)] }?.text.trimmingCharacters(in: .newlines)
  }

  static func parse(_ data: Data) -> XMLElement? {
    let delegate = Delegate()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.delegate = delegate
    return parser.parse() ? delegate.root.children.first : nil
  }

  private final class Delegate: NSObject, XMLParserDelegate {
    let root = XMLElement(name: "")
    private lazy var stack = [root]

    func parser(
      _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
    ) {
      let element = XMLElement(name: name)
      stack.last?.children.append(element)
      stack.append(element)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
  }
}
