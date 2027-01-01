import Foundation
import NetworkRoute
import Synchronization

/// Loads small files from servers that could send anything: trackers, feeds and torrent files. No more than a limit is ever
/// kept in memory, also when a few bytes unpack to a lot.
///
/// Every load goes the way the route says for its kind of traffic, through a `RoutedURLSession`: straight there, or
/// through Swirl's relay, which binds to the VPN or goes through the proxy. While the way isn't ready, it waits.
public final class LimitedLoader: NSObject, URLSessionDataDelegate, Sendable {
  public enum Problem: Error, LocalizedError {
    case tooLarge
    public var errorDescription: String? { String(localized: "The server sent much more than expected.") }
  }

  /// What's enough for any real one.
  public static let trackerLimit = 2 << 20, feedLimit = 16 << 20, torrentLimit = 64 << 20

  private struct Load {
    var limit: Int
    var check: @Sendable (URLResponse) throws -> Void
    var data = Data()
    var response: URLResponse?
    var failure: (any Error)?
    var continuation: CheckedContinuation<(Data, URLResponse), any Error>
  }
  /// By task, which is the same object in every session, while task numbers only count within one.
  private let loads = Mutex<[ObjectIdentifier: Load]>([:])

  private static let delegate = LimitedLoader()

  private struct SessionKey: Hashable {
    let router: ObjectIdentifier
    let kind: TrafficKind
  }

  private struct Sessions {
    /// One for each router and kind of traffic.
    var made: [SessionKey: RoutedURLSession] = [:]
    /// Swirl's relay for each router other than the shared one. It keeps its router, so a key never stands for another one.
    var relays: [ObjectIdentifier: LocalRelay] = [:]
  }

  private static let sessions = Mutex(Sessions())

  private static func configuration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 120
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpAdditionalHeaders = ["User-Agent": "Swirl/1.0", "Accept-Encoding": "gzip"]
    configuration.httpMaximumConnectionsPerHost = 4
    return configuration
  }

  /// The session for `kind` the way `router` says, with Swirl's relay for that router.
  private static func session(for kind: TrafficKind, router: NetworkRouter) -> RoutedURLSession {
    sessions.withLock { sessions in
      let key = SessionKey(router: ObjectIdentifier(router), kind: kind)
      if let existing = sessions.made[key] { return existing }
      let relay: LocalRelay
      if router === NetworkRouter.shared {
        relay = .shared
      } else if let known = sessions.relays[key.router] {
        relay = known
      } else {
        relay = LocalRelay(router: router)
        sessions.relays[key.router] = relay
      }
      let made = RoutedURLSession(kind, router: router, relay: relay, configuration: { Self.configuration() }, delegate: delegate)
      sessions.made[key] = made
      return made
    }
  }

  /// - Parameters:
  ///   - kind: Which way it goes: feeds and links are `.web`, trackers `.trackers`, preview pictures `.thumbnails`.
  ///   - router: The route to follow, the one the apps configure unless a session was handed another.
  ///   - check: Looks at the response before anything of it is loaded, and throws to stop there.
  public static func load(
    _ url: URL, limit: Int, timeout: TimeInterval = 120, kind: TrafficKind = .web, router: NetworkRouter = .shared,
    check: @escaping @Sendable (URLResponse) throws -> Void = { _ in }
  ) async throws -> (Data, URLResponse) {
    try await load(URLRequest(url: url), limit: limit, timeout: timeout, kind: kind, router: router, check: check)
  }

  /// The same with headers of its own, such as a feed's login, or what makes a server answer only with what changed.
  public static func load(
    _ request: URLRequest, limit: Int, timeout: TimeInterval = 120, kind: TrafficKind = .web, router: NetworkRouter = .shared,
    check: @escaping @Sendable (URLResponse) throws -> Void = { _ in }
  ) async throws -> (Data, URLResponse) {
    var request = request
    request.timeoutInterval = min(timeout, 30)
    let prepared = request
    // Waits while the route isn't ready, and throws when this kind of traffic may not go at all.
    let task = try await session(for: kind, router: router).task(for: prepared.url) { $0.dataTask(with: prepared) }
    let key = ObjectIdentifier(task)
    let deadline = Task {
      guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
      delegate.fail(task, URLError(.timedOut))
    }
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.loads.withLock { $0[key] = Load(limit: limit, check: check, continuation: continuation) }
        task.resume()
        // Cancelled before it was noted, it may already be over, and then nobody would ever answer.
        if Task.isCancelled, let load = delegate.loads.withLock({ $0.removeValue(forKey: key) }) {
          task.cancel()
          load.continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  private func fail(_ task: URLSessionTask, _ error: any Error) {
    let key = ObjectIdentifier(task)
    loads.withLock { if $0[key]?.failure == nil { $0[key]?.failure = error } }
    task.cancel()
  }

  public func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let load = loads.withLock { $0[ObjectIdentifier(dataTask)] }
    do {
      guard let load else { return completionHandler(.cancel) }
      if response.expectedContentLength > Int64(load.limit) { throw Problem.tooLarge }
      try load.check(response)
      loads.withLock { $0[ObjectIdentifier(dataTask)]?.response = response }
      completionHandler(.allow)
    } catch {
      fail(dataTask, error)
      completionHandler(.cancel)
    }
  }

  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let key = ObjectIdentifier(dataTask)
    let isTooLarge = loads.withLock { loads in
      guard let load = loads[key], load.failure == nil else { return false }
      guard load.data.count + data.count <= load.limit else { return true }
      loads[key]!.data.append(data)
      return false
    }
    if isTooLarge { fail(dataTask, Problem.tooLarge) }
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    guard let load = loads.withLock({ $0.removeValue(forKey: ObjectIdentifier(task)) }) else { return }
    if let failure = load.failure ?? error { return load.continuation.resume(throwing: failure) }
    guard let response = load.response else { return load.continuation.resume(throwing: URLError(.badServerResponse)) }
    load.continuation.resume(returning: (load.data, response))
  }

  /// A server out there can't send this device on to itself or to something else in the same home.
  public func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    let isAllowed = request.url.map { TrackerURL.isPublic($0.absoluteString) || !TrackerURL.isPublic(response.url?.absoluteString ?? "") } ?? false
    if !isAllowed { fail(task, URLError(.redirectToNonExistentLocation)) }
    completionHandler(isAllowed ? Self.withoutLogin(request, unlessLike: task.originalRequest) : nil)
  }

  /// A login is only for the server it was given for, and never leaves HTTPS.
  static func withoutLogin(_ request: URLRequest, unlessLike original: URLRequest?) -> URLRequest {
    guard let original, original.value(forHTTPHeaderField: "Authorization") != nil || original.value(forHTTPHeaderField: "Cookie") != nil else { return request }
    let isSameServer =
      request.url?.host?.lowercased() == original.url?.host?.lowercased()
      && (request.url?.scheme?.lowercased() == original.url?.scheme?.lowercased() || request.url?.scheme?.lowercased() == "https")
    guard !isSameServer else { return request }
    var stripped = request
    stripped.setValue(nil, forHTTPHeaderField: "Authorization")
    stripped.setValue(nil, forHTTPHeaderField: "Cookie")
    return stripped
  }
}
