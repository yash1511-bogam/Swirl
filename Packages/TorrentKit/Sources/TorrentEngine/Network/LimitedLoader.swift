import Foundation
import Synchronization

/// Loads small files from servers that could send anything: trackers, feeds and torrent files. No more than a limit is ever
/// kept in memory, also when a few bytes unpack to a lot.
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
  private let loads = Mutex<[Int: Load]>([:])

  private static let delegate = LimitedLoader()
  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 120
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpAdditionalHeaders = ["User-Agent": "Swirl/1.0", "Accept-Encoding": "gzip"]
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }()

  /// - Parameter check: Looks at the response before anything of it is loaded, and throws to stop there.
  public static func load(_ url: URL, limit: Int, timeout: TimeInterval = 120, check: @escaping @Sendable (URLResponse) throws -> Void = { _ in })
    async throws -> (Data, URLResponse)
  {
    var request = URLRequest(url: url)
    request.timeoutInterval = min(timeout, 30)
    let task = session.dataTask(with: request)
    let deadline = Task {
      guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
      delegate.fail(task, URLError(.timedOut))
    }
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        delegate.loads.withLock { $0[task.taskIdentifier] = Load(limit: limit, check: check, continuation: continuation) }
        task.resume()
        // Cancelled before it was noted, it may already be over, and then nobody would ever answer.
        if Task.isCancelled, let load = delegate.loads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) {
          task.cancel()
          load.continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      task.cancel()
    }
  }

  private func fail(_ task: URLSessionTask, _ error: any Error) {
    loads.withLock { if $0[task.taskIdentifier]?.failure == nil { $0[task.taskIdentifier]?.failure = error } }
    task.cancel()
  }

  public func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let load = loads.withLock { $0[dataTask.taskIdentifier] }
    do {
      guard let load else { return completionHandler(.cancel) }
      if response.expectedContentLength > Int64(load.limit) { throw Problem.tooLarge }
      try load.check(response)
      loads.withLock { $0[dataTask.taskIdentifier]?.response = response }
      completionHandler(.allow)
    } catch {
      fail(dataTask, error)
      completionHandler(.cancel)
    }
  }

  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let isTooLarge = loads.withLock { loads in
      guard let load = loads[dataTask.taskIdentifier], load.failure == nil else { return false }
      guard load.data.count + data.count <= load.limit else { return true }
      loads[dataTask.taskIdentifier]!.data.append(data)
      return false
    }
    if isTooLarge { fail(dataTask, Problem.tooLarge) }
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    guard let load = loads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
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
    completionHandler(isAllowed ? request : nil)
  }
}
