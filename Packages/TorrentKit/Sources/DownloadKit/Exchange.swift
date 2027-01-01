import Foundation
import NetworkRoute
import Synchronization

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One request and its answer, read as it arrives. URLSession hands the bytes over as fast as they come, so they wait here,
/// and the request is held while too many are waiting: then the server has to wait too, and nothing piles up in memory.
final class Exchange: Sendable {
  let task: URLSessionDataTask
  /// What holds the connection on Android and Linux, where holding the task would send the request again (HoldingQueue).
  private let queue: HoldingQueue

  private struct State {
    var facts: ResponseFacts?
    var responseWaiter: CheckedContinuation<ResponseFacts, any Error>?
    var chunks: [Data] = []
    var head = 0
    /// The bytes in `chunks` that haven't been taken.
    var waiting = 0
    var bodyWaiter: CheckedContinuation<Data?, any Error>?
    var isHeld = false
    var isOver = false
    var failure: (any Error)?
    var lastActivity = ContinuousClock.now
    var peer: String?
    var transport: String?
    var hasDetails = false
  }
  private let state = Mutex(State())
  /// Whether the task is held right now. Holding and letting go happen under this lock, always to what `isHeld` says at that
  /// moment, so that the last change wins whatever order the threads come in.
  private let flow = Mutex(false)

  /// How much may wait before the request is held, and how little before it goes on.
  static let holdAbove = 2 << 20, goOnBelow = 512 << 10

  init(task: URLSessionDataTask, queue: HoldingQueue) {
    self.task = task
    self.queue = queue
  }

  private func applyFlow() {
    flow.withLock { isSuspended in
      let wanted = state.withLock { $0.isHeld && !$0.isOver }
      guard wanted != isSuspended else { return }
      #if canImport(Darwin)
      if wanted { task.suspend() } else { task.resume() }
      #else
      queue.hold(wanted)
      #endif
      isSuspended = wanted
    }
  }

  // MARK: What the session says

  func received(_ response: URLResponse) {
    guard let http = response as? HTTPURLResponse else { return fail(DownloadError.wrongAnswer) }
    let facts = ResponseFacts(http)
    let waiter = state.withLock { state -> CheckedContinuation<ResponseFacts, any Error>? in
      guard state.facts == nil, !state.isOver else { return nil }
      state.facts = facts
      state.lastActivity = ContinuousClock.now
      defer { state.responseWaiter = nil }
      return state.responseWaiter
    }
    waiter?.resume(returning: facts)
  }

  func received(_ data: Data) {
    let (waiter, hold) = state.withLock { state -> (CheckedContinuation<Data?, any Error>?, Bool) in
      guard !state.isOver else { return (nil, false) }
      state.lastActivity = ContinuousClock.now
      if let waiter = state.bodyWaiter {
        state.bodyWaiter = nil
        return (waiter, false)
      }
      state.chunks.append(data)
      state.waiting += data.count
      guard state.waiting > Self.holdAbove, !state.isHeld else { return (nil, false) }
      state.isHeld = true
      return (nil, true)
    }
    waiter?.resume(returning: data)
    if hold { applyFlow() }
  }

  func completed(_ error: (any Error)?) {
    let (responseWaiter, bodyWaiter, failure) = state.withLock {
      state -> (CheckedContinuation<ResponseFacts, any Error>?, CheckedContinuation<Data?, any Error>?, (any Error)?) in
      if !state.isOver {
        state.isOver = true
        if let error { state.failure = error }
      }
      let waiters = (state.responseWaiter, state.bodyWaiter)
      state.responseWaiter = nil
      state.bodyWaiter = nil
      return (waiters.0, waiters.1, state.failure)
    }
    responseWaiter?.resume(throwing: failure ?? DownloadError.wrongAnswer)
    if let bodyWaiter {
      if let failure { bodyWaiter.resume(throwing: failure) } else { bodyWaiter.resume(returning: nil) }
    }
  }

  /// What the system found out about the connection once the request was over.
  func noted(peer: String?, transport: String?) {
    state.withLock { state in
      state.peer = peer
      state.transport = transport
      state.hasDetails = true
    }
  }

  // MARK: What the reader does

  /// Waits for the answer's status and headers.
  func response() async throws -> ResponseFacts {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ResponseFacts, any Error>) in
        let ready = state.withLock { state -> Result<ResponseFacts, any Error>? in
          if let facts = state.facts { return .success(facts) }
          if state.isOver { return .failure(state.failure ?? DownloadError.wrongAnswer) }
          state.responseWaiter = continuation
          return nil
        }
        if let ready { continuation.resume(with: ready) }
      }
    } onCancel: {
      cancel()
    }
  }

  /// The next bytes of the body, or nil at its end. What arrived before the connection broke comes first, then the error.
  func next() async throws -> Data? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, any Error>) in
        let (ready, goOn) = state.withLock { state -> (Result<Data?, any Error>?, Bool) in
          if state.head < state.chunks.count {
            let chunk = state.chunks[state.head]
            state.head += 1
            if state.head == state.chunks.count {
              state.chunks.removeAll(keepingCapacity: true)
              state.head = 0
            }
            state.waiting -= chunk.count
            let goOn = state.isHeld && state.waiting < Self.goOnBelow
            if goOn { state.isHeld = false }
            return (.success(chunk), goOn)
          }
          if state.isOver {
            let end: Result<Data?, any Error> = state.failure.map { .failure($0) } ?? .success(nil)
            return (end, false)
          }
          state.bodyWaiter = continuation
          let goOn = state.isHeld
          state.isHeld = false
          return (nil, goOn)
        }
        if goOn { applyFlow() }
        if let ready { continuation.resume(with: ready) }
      }
    } onCancel: {
      cancel()
    }
  }

  /// Ends it with `error`, for whoever waits now or asks later. What was waiting is dropped.
  func fail(_ error: any Error) {
    let (responseWaiter, bodyWaiter) = state.withLock {
      state -> (CheckedContinuation<ResponseFacts, any Error>?, CheckedContinuation<Data?, any Error>?) in
      if !state.isOver {
        state.isOver = true
        state.failure = error
      }
      state.chunks = []
      state.head = 0
      state.waiting = 0
      state.isHeld = false
      let waiters = (state.responseWaiter, state.bodyWaiter)
      state.responseWaiter = nil
      state.bodyWaiter = nil
      return waiters
    }
    // A held task is let go first, so that cancelling it ends it.
    applyFlow()
    task.cancel()
    responseWaiter?.resume(throwing: error)
    bodyWaiter?.resume(throwing: error)
  }

  func cancel() { fail(CancellationError()) }

  /// Reads what's left of a short answer, so that its connection can be used again. A long one is broken off.
  func drain(upTo limit: Int = 64 << 10) async {
    var left = limit
    while left > 0 {
      guard let chunk = try? await next() else { return }
      left -= chunk.count
    }
    cancel()
  }

  /// How long nothing has arrived, while the reader waits for more. Zero while the request is held or bytes wait to be read.
  var idle: Duration {
    state.withLock { state in
      state.isHeld || state.waiting > 0 || state.isOver ? .zero : ContinuousClock.now - state.lastActivity
    }
  }

  /// The address the connection went to and its protocol ("h3", "h2", "http/1.1"), once the system has said.
  var details: (peer: String?, transport: String?, isKnown: Bool) { state.withLock { ($0.peer, $0.transport, $0.hasDetails) } }

  /// Waits a moment for `details`, which the system may only give once the answer has ended.
  func waitForDetails() async {
    #if canImport(Darwin)
    for _ in 0..<10 where !details.isKnown { try? await Task.sleep(for: .milliseconds(20)) }
    #endif
  }
}

/// A name and password, and the one origin they may go to.
struct SignInScope: Sendable {
  var origin: WebOrigin
  var user: String
  var password: String
}

/// Hands what URLSession says about a connection's requests to their exchanges.
final class ConnectionDelegate: NSObject, URLSessionDataDelegate, HoldingDelegate, Sendable {
  let holdingQueue = HoldingQueue()
  private let exchanges = Mutex<[ObjectIdentifier: Exchange]>([:])
  private let signIn = Mutex<SignInScope?>(nil)

  func start(_ exchange: Exchange, signIn scope: SignInScope?) {
    exchanges.withLock { $0[ObjectIdentifier(exchange.task)] = exchange }
    signIn.withLock { $0 = scope }
  }

  private func exchange(for task: URLSessionTask) -> Exchange? { exchanges.withLock { $0[ObjectIdentifier(task)] } }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    exchange(for: dataTask)?.received(response)
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    exchange(for: dataTask)?.received(data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let exchange = exchanges.withLock { $0.removeValue(forKey: ObjectIdentifier(task)) }
    exchange?.completed(error)
  }

  /// Redirects are followed by `WebClient`, which checks each new address first and keeps sign-ins where they belong.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  /// A name and password only go to the origin they're for, and are never kept by the system.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let space = challenge.protectionSpace
    let methods = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
    guard methods.contains(space.authenticationMethod), challenge.previousFailureCount == 0, let scope = signIn.withLock({ $0 }),
      scope.origin.matches(host: space.host, port: space.port, scheme: space.protocol)
    else { return completionHandler(.performDefaultHandling, nil) }
    completionHandler(.useCredential, URLCredential(user: scope.user, password: scope.password, persistence: .none))
  }

  #if canImport(Darwin)
  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    let last = metrics.transactionMetrics.last
    exchange(for: task)?.noted(peer: last?.remoteAddress, transport: HTTPVersion.name(last?.networkProtocolName))
  }
  #endif
}

/// A connection of its own: a URLSession, so that it gets its own TCP or QUIC connection even where HTTP/2 or 3 would put
/// every request to a server on one. That's what makes several connections faster. Requests on it go one after the other.
final class Connection: Sendable {
  private let session: any DownloadSession
  private let delegate: ConnectionDelegate

  init(network: any DownloadNetwork, userAgent: String, timeout: TimeInterval, perHost: Int = 1) {
    let delegate = ConnectionDelegate()
    self.delegate = delegate
    session = network.makeSession(
      configuration: { Connection.configuration(userAgent: userAgent, timeout: timeout, perHost: perHost) }, delegate: delegate)
  }

  deinit { close() }

  static func configuration(userAgent: String, timeout: TimeInterval, perHost: Int) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = timeout
    // Large files take long; stalls are noticed by the download itself.
    configuration.timeoutIntervalForResource = 7 * 24 * 3_600
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    configuration.httpMaximumConnectionsPerHost = perHost
    configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
    #if canImport(Darwin)  // There, 1.2 is the least it accepts anyway.
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    #endif
    return configuration
  }

  /// Waits while the route isn't ready, and throws while it doesn't let downloads go.
  func send(_ request: URLRequest, signIn: SignInScope?) async throws -> Exchange {
    let task = try await session.task(for: request)
    let exchange = Exchange(task: task, queue: delegate.holdingQueue)
    delegate.start(exchange, signIn: signIn)
    task.resume()
    return exchange
  }

  func close() {
    delegate.holdingQueue.end()
    session.close()
  }
}
