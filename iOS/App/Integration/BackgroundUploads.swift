import CloudStorage
import Foundation
import NetworkRoute
import OSLog
import Synchronization
import UIKit

/// Hands the parts of uploads to iOS's background transfers, which send them while Swirl is in the background,
/// suspended, or not running at all, and wake Swirl once they're done.
///
/// - Each part goes in a file of its own, which iOS protects until the device is first unlocked, so that it can read it while
///   the phone is locked. Swirl's own encryption can't be used there, because the system reads the file. The file is removed
///   as soon as the service confirmed the part.
/// - The writer prepares the request (`CloudHandOver`): presigned for S3, and with a shared access signature for Azure. It
///   gets a new one if it has to go again.
/// - Files on this device go this way whenever they can. A transfer's files only once Swirl is about to be suspended, because
///   they need their peers: while iOS gives Swirl time in the background, it sends them itself.
/// - Only while the route for cloud traffic goes direct. The system sends by itself, which can't go through Swirl's relay or
///   a proxy, or keep to one interface. When the route changes, what's on its way is taken back and goes Swirl's own way.
/// - Over mobile data only while the conditions allow it without a limit: Swirl can't count what the system sends.
/// - Closing Swirl from the app switcher makes iOS cancel all of it, and iOS doesn't wake Swirl for it then. The next launch
///   goes on from what had arrived.
final class BackgroundUploads: NSObject, PartTransport, URLSessionDataDelegate, Sendable {
  static let identifier = (Bundle.main.bundleIdentifier ?? "Swirl") + ".uploads"
  private static let logger = Logger(subsystem: "Swirl", category: "Background uploads")
  /// The most room that parts take on this device, and never more than a quarter of what's free beyond what stays free.
  private static let mostRoom: Int64 = 2 << 30
  private static let keepsFree: Int64 = 1 << 30
  /// More than any service answers to a part.
  private static let answerLimit = 256 << 10
  /// How long Swirl stays awake after iOS woke it, for putting together what arrived, before it tells iOS it's done.
  private static let wakeTime: Duration = .seconds(20)

  private struct State {
    /// Whether a transfer's parts go to the system too, which they do once Swirl is about to be suspended.
    var handsStreams = false
    var allowsMobileData = false
    /// Whether the device is on mobile data now, which iOS may not use for Swirl when `allowsMobileData` is false.
    var isOnMobileData = false
    /// The task that sends each part now, and the size of each part's file.
    var tasks: [String: URLSessionTask] = [:]
    var sizes: [String: Int64] = [:]
    /// What the services answered so far, by task.
    var answers: [Int: Data] = [:]
    /// Tasks that were stopped here, whose end nobody needs to hear of.
    var quiet: Set<Int> = []
  }

  private let state = Mutex(State())
  private let made = Mutex<URLSession?>(nil)
  private let folder: URL
  /// What iOS wants called once Swirl took in what its background transfers did.
  @MainActor private static var completions: [() -> Void] = []

  /// - Parameter folder: Where the parts wait for the system, in the app's own space.
  init(folder: URL) {
    self.folder = folder
    super.init()
  }

  /// Makes the session, which has to be there from the start so that iOS can tell what it did meanwhile.
  func start() {
    guard made.withLock({ $0 == nil }) else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var place = folder
    try? place.setResourceValues(excluded)
    let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    configuration.sessionSendsLaunchEvents = true
    configuration.isDiscretionary = false
    configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 6
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    made.withLock { $0 = session }
    // What iOS still sends from an earlier launch. The files of all other parts are let go: their writers are gone.
    session.getAllTasks { [self] tasks in
      let keep = state.withLock { state -> Set<String> in
        for task in tasks { if let key = task.taskDescription, state.tasks[key] == nil { state.tasks[key] = task } }
        return Set(state.tasks.keys).union(state.sizes.keys)
      }
      let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      for name in files where !keep.contains(name) { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
      CloudHandOver.stillSending(Set(tasks.compactMap(\.taskDescription)))
    }
  }

  /// What Swirl is doing now: whether a transfer's parts may go to the system, and whether mobile data may be used.
  func update(handsStreams: Bool, allowsMobileData: Bool, isOnMobileData: Bool) {
    state.withLock { state in
      state.handsStreams = handsStreams
      state.allowsMobileData = allowsMobileData
      state.isOnMobileData = isOnMobileData
    }
    guard isRouteDirect else { return takeBack(because: "the route changed") { _ in true } }
    // What may use mobile data stops once it may not any more, also what an earlier launch handed over.
    if !allowsMobileData { takeBack(because: "mobile data isn't allowed") { $0.originalRequest?.allowsCellularAccess == true } }
  }

  /// Whether the system can send by itself now: only while the route for cloud traffic goes direct.
  var isRouteDirect: Bool { NetworkRouter.shared.decide(for: .cloud) == .direct }

  /// Stops what the system sends, which then goes Swirl's own way.
  private func takeBack(because reason: String, where isTaken: (URLSessionTask) -> Bool) {
    let taken = state.withLock { state -> [(String, URLSessionTask)] in
      let chosen = state.tasks.filter { isTaken($0.value) }.map { ($0.key, $0.value) }
      for (key, task) in chosen {
        state.quiet.insert(task.taskIdentifier)
        state.tasks[key] = nil
      }
      return chosen
    }
    guard !taken.isEmpty else { return }
    Self.logger.info("\(taken.count, privacy: .public) parts go Swirl's own way: \(reason, privacy: .public)")
    for (key, task) in taken {
      task.cancel()
      CloudHandOver.failed(key, CloudHandOver.TakenBack())
    }
  }

  // MARK: PartTransport

  func takes(_ source: CloudHandOver.Source) -> Bool {
    guard made.withLock({ $0 != nil }), isRouteDirect else { return false }
    return state.withLock { state in
      // On mobile data that iOS may not use, Swirl sends files itself while it's open, as far as a monthly limit allows:
      // iOS would only wait for Wi-Fi. Once Swirl is about to be suspended, iOS is the only way on.
      if state.isOnMobileData, !state.allowsMobileData, !state.handsStreams { return false }
      return source == .file || state.handsStreams
    }
  }

  var room: Int64 {
    let used = state.withLock { $0.sizes.values.reduce(0, +) }
    let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    let allowed = min(Self.mostRoom, max(free + used - Self.keepsFree, 0) / 4)
    return max(allowed - used, 0)
  }

  func send(_ request: PreparedRequest, body: Data, key: String) async throws {
    let file = try place(of: key)
    // Counted before the file is there, so that tidying up never takes it for one that's left over.
    state.withLock { $0.sizes[key] = Int64(body.count) }
    do {
      try body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } catch {
      state.withLock { $0.sizes[key] = nil }
      try? FileManager.default.removeItem(at: file)
      throw error
    }
    try begin(request, key: key, file: file)
  }

  func resend(_ request: PreparedRequest, key: String) async throws {
    let file = try place(of: key)
    guard FileManager.default.fileExists(atPath: file.path) else { throw CloudError.busy }
    try begin(request, key: key, file: file)
  }

  func discard(_ key: String) {
    let task = state.withLock { state -> URLSessionTask? in
      state.sizes[key] = nil
      guard let task = state.tasks.removeValue(forKey: key) else { return nil }
      state.quiet.insert(task.taskIdentifier)
      return task
    }
    task?.cancel()
    if let file = try? place(of: key) { try? FileManager.default.removeItem(at: file) }
  }

  /// Keys are hexadecimal, so they're safe as names. Anything else isn't written anywhere.
  private func place(of key: String) throws -> URL {
    guard !key.isEmpty, key.count <= 64, key.allSatisfy(\.isHexDigit) else { throw CloudError.invalidName }
    return folder.appending(path: key)
  }

  private func begin(_ prepared: PreparedRequest, key: String, file: URL) throws {
    guard let session = made.withLock({ $0 }) else { throw CloudError.busy }
    var request = prepared.urlRequest
    let mobile = state.withLock { $0.allowsMobileData }
    request.allowsCellularAccess = mobile
    request.allowsExpensiveNetworkAccess = mobile
    request.allowsConstrainedNetworkAccess = mobile
    let task = session.uploadTask(with: request, fromFile: file)
    task.taskDescription = key
    task.countOfBytesClientExpectsToSend = state.withLock { $0.sizes[key] } ?? NSURLSessionTransferSizeUnknown
    task.countOfBytesClientExpectsToReceive = 16 << 10
    let replaced = state.withLock { state -> URLSessionTask? in
      let old = state.tasks[key]
      if let old { state.quiet.insert(old.taskIdentifier) }
      state.tasks[key] = task
      return old
    }
    replaced?.cancel()
    task.resume()
  }

  // MARK: What the system tells

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    state.withLock { state in
      let id = dataTask.taskIdentifier
      // A stranger's answer is only kept up to a limit. What's cut can't be taken for a good answer.
      guard (state.answers[id]?.count ?? 0) + data.count <= Self.answerLimit else { return }
      state.answers[id, default: Data()].append(data)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    if let key = task.taskDescription { CloudHandOver.progressed(key, totalBytesSent) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let id = task.taskIdentifier
    let (body, isQuiet) = state.withLock { state -> (Data, Bool) in
      let body = state.answers.removeValue(forKey: id) ?? Data()
      let isQuiet = state.quiet.remove(id) != nil
      if let key = task.taskDescription, state.tasks[key]?.taskIdentifier == id { state.tasks[key] = nil }
      return (body, isQuiet)
    }
    guard let key = task.taskDescription, !isQuiet else { return }
    if let error {
      CloudHandOver.failed(key, error)
    } else if let response = task.response as? HTTPURLResponse {
      CloudHandOver.answered(key, with: PreparedAnswer(response, body: body))
    } else {
      CloudHandOver.failed(key, URLError(.badServerResponse))
    }
  }

  /// Only Swirl's own sessions are asked: iOS follows redirects of background transfers by itself. None of the services that
  /// take prepared parts sends one for them.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    Task { @MainActor in self.settle() }
  }

  // MARK: Being woken

  /// iOS woke Swirl, or started it, for what its background transfers did. Its completion handler goes back once the answers
  /// were taken in and what was complete was put together at the service, or after a while.
  /// - Parameter isBusy: Whether uploads are still being finished in this process.
  @MainActor
  func handleEvents(for identifier: String, isBusy: @escaping @MainActor () -> Bool, _ completion: @escaping () -> Void) {
    guard identifier == Self.identifier else { return completion() }
    start()
    Self.completions.append(completion)
    Self.isBusy = isBusy
    // The session may have told everything before iOS called here, and then nothing would hand the completion back.
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      self.settle()
    }
  }

  @MainActor private static var isBusy: (@MainActor () -> Bool)?
  @MainActor private static var awake = UIBackgroundTaskIdentifier.invalid

  @MainActor
  private func settle() {
    guard !Self.completions.isEmpty, Self.awake == .invalid else { return }
    Self.awake = UIApplication.shared.beginBackgroundTask(withName: "Uploads") { Self.finishEvents() }
    Task { @MainActor in
      let until = ContinuousClock.now + Self.wakeTime
      // A moment for the writers to take the answers in. Then, while nothing waits for the system, what's complete is put
      // together and checked at the service.
      try? await Task.sleep(for: .seconds(1))
      while ContinuousClock.now < until, Self.isBusy?() == true, CloudHandOver.waiting == 0 { try? await Task.sleep(for: .milliseconds(500)) }
      Self.finishEvents()
    }
  }

  @MainActor
  private static func finishEvents() {
    let all = completions
    completions = []
    for completion in all { completion() }
    if awake != .invalid { UIApplication.shared.endBackgroundTask(awake) }
    awake = .invalid
  }
}
