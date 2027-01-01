import Foundation
import NetworkRoute
import Synchronization

/// Requests to cloud services, tried again when the network or the service has a bad moment. They go the way the route says
/// for `.cloud`: straight there, or through the relay, which takes the VPN or the proxy and looks names up that way.
/// While that way isn't there they wait, and they never go another way meanwhile.
struct HTTPClient: Sendable {
  typealias Response = (data: Data, http: HTTPURLResponse)

  /// The sessions of cloud traffic, which are made anew when the route changes, and the router that decides their way.
  struct Way: Sendable {
    let sessions: RoutedURLSession
    let router: NetworkRouter
    /// For what libcurl sends on Android (`PinnedHTTP`).
    let relay: LocalRelay
  }

  /// Only tests replace it, with services that are simulated.
  nonisolated(unsafe) static var way = makeWay()
  /// The way of one task's requests, so that a test of the route doesn't change it for others that run meanwhile.
  @TaskLocal static var taskWay: Way?

  /// - Parameter adjust: Changes the configuration of every session, such as to simulate the services in tests.
  static func makeWay(
    router: NetworkRouter = .shared, relay: LocalRelay = .shared, adjust: @escaping @Sendable (URLSessionConfiguration) -> Void = { _ in }
  ) -> Way {
    let sessions = RoutedURLSession(
      .cloud, router: router, relay: relay,
      configuration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 8
        #if canImport(Darwin)  // There, 1.2 is the least it accepts anyway.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        adjust(configuration)
        return configuration
      }, delegate: Loader())
    return Way(sessions: sessions, router: router, relay: relay)
  }

  /// More than any list or answer needs. Parts of files have their own limit: see `readPart`.
  static let answerLimit = 32 << 20

  /// - Parameters:
  ///   - attempts: How often to try. Uploading a part of a large file is worth more patience.
  ///   - limit: How many bytes the answer may have. A larger one is stopped, and never kept in memory.
  ///   - problem: What a response means if it isn't a success. Nil lets it through.
  ///   - request: Makes the request. It's asked again each time, because signatures expire.
  static func send(
    attempts: Int = 3, body: Data? = nil, limit: Int = answerLimit, progress: (@Sendable (Int64) -> Void)? = nil,
    problem: @Sendable (Response) async -> CloudError?, request: @Sendable () async throws -> URLRequest
  ) async throws -> Response {
    let route = taskWay ?? way
    var attempt = 1
    while true {
      try Task.checkCancellation()
      let failure: any Error
      var delay = Double(1 << min(attempt - 1, 4))
      var host = ""
      do {
        var request = try await request()
        host = request.url?.host() ?? ""
        // Set by hand because URLSession would otherwise claim it's a web form, which breaks signatures.
        if body != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
          request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        #if os(Android) || os(Linux)
        // Foundation there can't be told about a certificate the person trusted, so those requests go through libcurl.
        let pinned = try await PinnedHTTP.key(for: request.url, trust: ServerTrust.current, router: route.router, relay: route.relay)
        #else
        let pinned: String? = nil
        #endif
        let (data, response): (Data, URLResponse)
        if let pinned, let trust = ServerTrust.current {
          (data, response) = try await PinnedHTTP.load(
            request, body: body, limit: limit, progress: progress, key: pinned, trust: trust, router: route.router, relay: route.relay)
        } else {
          // Made in the session for the way cloud traffic goes now. It waits while that way isn't there.
          var made: Loader?
          let task = try await route.sessions.task(for: request.url) { (session: URLSession) -> URLSessionTask in
            made = session.delegate as? Loader
            return if let body { session.uploadTask(with: request, from: body) } else { session.dataTask(with: request) }
          }
          guard let loader = made else {
            task.cancel()
            throw CloudError.busy
          }
          do {
            (data, response) = try await loader.load(task, limit: limit, progress: progress, trust: ServerTrust.current)
          } catch {
            #if os(Android) || os(Linux)
            // Foundation doesn't say which certificate it refused. libcurl looks, so that the person can say yes to it.
            if error is URLError, CloudError.from(error) as? CloudError == .untrustedCertificate {
              await PinnedHTTP.noteRefusal(at: request.url, trust: ServerTrust.current, router: route.router, relay: route.relay)
            }
            #endif
            throw error
          }
        }
        guard let http = response as? HTTPURLResponse else { throw CloudError.busy }
        let result = Response(data, http)
        if [408, 429, 500, 502, 503, 504].contains(http.statusCode) {
          failure = CloudError.busy
          // Too many at once for the service: fewer of its parts go from now on.
          if [408, 429, 503, 504].contains(http.statusCode) { PartPace.current?.busy() }
          // Only a number of seconds that's finite: "nan" or "inf" there would make a wait that can't be slept.
          if let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init), wait.isFinite { delay = min(max(wait, delay), 60) }
        } else if let problem = await problem(result) {
          throw problem
        } else {
          return result
        }
      } catch {
        var known = CloudError.from(error, host: host)
        if error is URLError {
          // A session ends with what it loads when the route changes. That isn't the person stopping it: it goes again, the new way.
          if (error as? URLError)?.code == .cancelled, !Task.isCancelled { known = CloudError.offline }
          // Through the relay the system only says that the connection failed. When the route was why, it says so.
          if !(known is CancellationError), let refusal = route.router.refusal(.cloud, to: host) { known = refusal }
        }
        guard let known = known as? CloudError, known.isTemporary else { throw known }
        if known == .timedOut { PartPace.current?.busy() }
        failure = known
      }
      progress?(0)
      guard attempt < attempts else { throw failure }
      attempt += 1
      try await Task.sleep(for: .seconds(delay * Double.random(in: 0.8...1.2)))
    }
  }

  /// Reads part of a file, with the version the answer says it's from. Some services ignore which part was asked for and send
  /// the whole file. A small one is cut to size, and a large one is stopped, because it could fill the memory.
  static func readPart(
    _ range: Range<Int64>, problem: @Sendable (Response) async -> CloudError?, request: @Sendable () async throws -> URLRequest
  ) async throws -> CloudBytes {
    let answer = try await send(limit: range.count + (1 << 20), problem: problem, request: request)
    let stated = CloudVersion(answer.http)
    // A part that's longer than what was asked is cut to it, since what reads it counts on the length.
    guard answer.http.statusCode != 206 else { return CloudBytes(data: Data(answer.data.prefix(range.count)), version: stated) }
    // A copy, because a slice would keep all of it in memory.
    return CloudBytes(data: Data(answer.data.dropFirst(Int(range.lowerBound)).prefix(range.count)), version: stated)
  }

  /// Runs the requests of the sessions it's the delegate of, and stops answers that are too large while they arrive. Several
  /// sessions can be busy at once while the route changes, so a load is known by its task, not by the task's number.
  private final class Loader: NSObject, URLSessionDataDelegate, Sendable {
    private struct Load {
      var limit: Int
      var progress: (@Sendable (Int64) -> Void)?
      /// Which certificate the server may show besides those the system trusts.
      var trust: ServerTrust?
      var data = Data()
      var response: URLResponse?
      var isTooLarge = false
      var continuation: CheckedContinuation<(Data, URLResponse), any Error>
    }
    private let loads = Mutex<[ObjectIdentifier: Load]>([:])

    /// Starts a task that was made but not resumed, and waits for its answer.
    func load(
      _ task: URLSessionTask, limit: Int, progress: (@Sendable (Int64) -> Void)?, trust: ServerTrust? = nil
    ) async throws -> (Data, URLResponse) {
      let key = ObjectIdentifier(task)
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          loads.withLock { $0[key] = Load(limit: limit, progress: progress, trust: trust, continuation: continuation) }
          task.resume()
          // Cancelled before it was noted, it may already be over, and then nobody would ever answer.
          if Task.isCancelled, let load = loads.withLock({ $0.removeValue(forKey: key) }) {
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
      let key = ObjectIdentifier(dataTask)
      let isFine = loads.withLock { loads in
        guard let limit = loads[key]?.limit else { return false }
        loads[key]?.response = response
        // It's -1 if the service doesn't say. The answer to HEAD says how large the file is, but has nothing in it.
        guard response.expectedContentLength > Int64(limit), dataTask.originalRequest?.httpMethod != "HEAD" else { return true }
        loads[key]?.isTooLarge = true
        return false
      }
      completionHandler(isFine ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      let key = ObjectIdentifier(dataTask)
      let isFine = loads.withLock { loads in
        guard let load = loads[key], !load.isTooLarge else { return false }
        guard load.data.count + data.count <= load.limit else {
          loads[key]?.isTooLarge = true
          loads[key]?.data = Data()
          return false
        }
        loads[key]?.data.append(data)
        return true
      }
      if !isFine { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
      guard let load = loads.withLock({ $0.removeValue(forKey: ObjectIdentifier(task)) }) else { return }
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
      loads.withLock { $0[ObjectIdentifier(task)]?.progress }?(totalBytesSent)
    }

    /// A certificate that the system doesn't trust can still be the one the person said yes to (`ServerTrust`).
    func urlSession(
      _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
      completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      guard let trust = loads.withLock({ $0[ObjectIdentifier(task)]?.trust }) else { return completionHandler(.performDefaultHandling, nil) }
      let (disposition, credential) = trust.evaluate(challenge)
      completionHandler(disposition, credential)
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

extension Data {
  /// What services answer in JSON, read loosely: what isn't an object reads as nil.
  var json: [String: Any]? { try? JSONSerialization.jsonObject(with: self) as? [String: Any] }
}
