import DownloadKit
import Foundation
import OSLog
import Synchronization
import TorrentCore
import UIKit

/// Lends the missing parts of web downloads to iOS's background downloads, which load them while Swirl is suspended
/// or not running at all, and takes back what they loaded.
///
/// - Swirl lends them as it leaves the screen, while it's still in front: what an app in the background asks for, iOS starts
///   only when it suits iOS. Only a download Swirl began, of a known size, without a sign-in, in a folder on this device, from
///   a server that proves the file is the same (`If-Range`), is lent, and only what's missing of it (`DownloadEngine.handOff`).
/// - Each part is one request for a stretch of the file. Once iOS has it, it's checked and written into the unfinished file
///   (`takeBack`): the stretch that was asked for, of the same file, from an address that may be visited. The whole file is
///   checked as always once every part is in it.
/// - Back in front, what iOS hasn't begun comes back to Swirl's own connections, which are faster. What it's loading goes on
///   and is taken back when it's there, so that nothing is loaded twice.
/// - Only while the route for web downloads goes direct: iOS goes to the server by itself, past Swirl's relay to a proxy or a
///   VPN, and can't keep to one interface. When the route changes, what iOS has comes back.
/// - Over mobile data only while the conditions allow it without a limit, because Swirl can't count what iOS loads.
/// - Closing Swirl from the app switcher makes iOS cancel all of it, and iOS doesn't wake Swirl for it then. The next launch
///   gives what wasn't there back to Swirl's own connections.
/// - iOS follows redirects of background downloads by itself. So parts are asked of the address the download's own
///   connections were last answered at, after the redirects they checked, and a part that iOS was led to an address that
///   may not be visited is thrown away.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, Sendable {
  static let identifier = (Bundle.main.bundleIdentifier ?? "Swirl") + ".downloads"
  private static let logger = Logger(subsystem: "Swirl", category: "Background downloads")
  /// How long Swirl stays awake after iOS woke it, for taking in what arrived, before it tells iOS it's done.
  private static let wakeTime: Duration = .seconds(20)
  /// A part that iOS hasn't moved on for this long while Swirl is in front is better loaded by Swirl itself.
  private static let patience: TimeInterval = 120

  /// One stretch of a download, lent to iOS.
  private struct Part: Codable, Sendable {
    var download: String
    var range: Range<Int64>
    var url: URL
    var headers: [String: String]
    /// Whether it may use mobile data, as the conditions allowed when it was lent.
    var usesMobileData: Bool
  }

  /// What iOS answered for a part whose file arrived, until it's taken in.
  private struct Arrival: Codable, Sendable {
    var status: Int
    var headers: [String: String]
    var address: URL?
  }

  /// What's written down, so that a launch after the system ended Swirl knows what iOS loads.
  private struct Record: Codable, Sendable {
    var parts: [String: Part] = [:]
    var arrived: [String: Arrival] = [:]
  }

  private struct State {
    var record = Record()
    var tasks: [String: URLSessionDownloadTask] = [:]
    /// Tasks that were stopped here, whose end nobody needs to hear of.
    var quiet: Set<Int> = []
    /// What each part had, and when it last grew, while Swirl is in front.
    var progress: [String: (bytes: Int64, at: Date)] = [:]
    var allowsMobileData = false
    /// When the session said what it still has from earlier launches.
    var listed: Date?
  }

  private let state = Mutex(State())
  private let made = Mutex<URLSession?>(nil)
  private let folder: URL
  private let web: WebDownloadStore
  /// What iOS wants called once Swirl took in what its background downloads did.
  @MainActor private static var completions: [() -> Void] = []
  @MainActor private static var awake = UIBackgroundTaskIdentifier.invalid
  /// Parts being taken in now, so that none is offered twice at once.
  @MainActor private static var takingIn: Set<String> = []
  /// While downloads are being lent, what's lent may not have its parts yet.
  @MainActor static var lending = 0
  /// Looks for parts that stopped moving on, while Swirl is in front.
  @MainActor private static var watch: Task<Void, Never>?

  /// - Parameter folder: Where the parts wait until they're joined, in the app's own space.
  init(folder: URL, web: WebDownloadStore) {
    self.folder = folder
    self.web = web
    super.init()
  }

  private var recordURL: URL { folder.appending(path: "Parts.json", directoryHint: .notDirectory) }

  /// Makes the session, which has to be there from the start so that iOS can tell what it did meanwhile.
  @MainActor
  func start() {
    guard made.withLock({ $0 == nil }) else { return }
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // Readable after the first unlock, so that what arrives while the device is locked can be taken in.
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    var place = folder
    try? place.setResourceValues(excluded)
    if let data = try? Data(contentsOf: recordURL), data.count <= 16 << 20, let record = try? JSONDecoder().decode(Record.self, from: data) {
      state.withLock { $0.record = record }
    }
    let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    configuration.sessionSendsLaunchEvents = true
    configuration.isDiscretionary = false
    // No part takes a day. One that does is given back, also one whose server keeps sending without saying how much.
    configuration.timeoutIntervalForResource = 24 * 60 * 60
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpCookieAcceptPolicy = .never
    configuration.urlCredentialStorage = nil
    configuration.httpMaximumConnectionsPerHost = 4
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    made.withLock { $0 = session }
    // What iOS still loads from an earlier launch. Files of parts that nothing knows of any more are let go.
    session.getAllTasks { [self] tasks in
      let keep = state.withLock { state -> Set<String> in
        for task in tasks {
          guard let key = task.taskDescription, let download = task as? URLSessionDownloadTask else { continue }
          if state.record.parts[key] == nil {
            state.quiet.insert(task.taskIdentifier)
            task.cancel()
          } else if state.tasks[key] == nil {
            state.tasks[key] = download
          }
        }
        state.listed = .now
        return Set(state.record.arrived.keys)
      }
      let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      for name in files where name != "Parts.json" && !keep.contains(name) { try? FileManager.default.removeItem(at: folder.appending(path: name)) }
    }
    NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [self] _ in
      MainActor.assumeIsolated { takeInAll() }
    }
  }

  /// Whether mobile data may be used for what's lent from now on. What used it is stopped once it may not any more, also what
  /// an earlier launch lent while it was allowed.
  @MainActor
  func update(allowsMobileData: Bool) {
    state.withLock { $0.allowsMobileData = allowsMobileData }
    guard !allowsMobileData else { return }
    let keys = state.withLock { state in state.record.parts.filter { $0.value.usesMobileData && state.record.arrived[$0.key] == nil }.map(\.key) }
    for key in keys { cancel(key) }
  }

  // MARK: SystemDownloads

  @MainActor
  func load(_ handOff: DownloadHandOff) {
    guard let session = made.withLock({ $0 }) else {
      // Nothing can load it, so it's given back at once.
      Task { for part in handOff.parts { await web.giveBack(handOff.id.rawValue, range: part.range) } }
      return
    }
    let mobile = state.withLock { $0.allowsMobileData }
    var tasks: [(String, URLSessionDownloadTask)] = []
    for lent in handOff.parts {
      let key = UUID().uuidString.replacingOccurrences(of: "-", with: "")
      var request = URLRequest(url: lent.url)
      request.httpMethod = "GET"
      for (name, value) in lent.headers { request.setValue(value, forHTTPHeaderField: name) }
      request.allowsCellularAccess = mobile
      request.allowsExpensiveNetworkAccess = mobile
      request.allowsConstrainedNetworkAccess = mobile
      request.httpShouldHandleCookies = false
      let task = session.downloadTask(with: request)
      task.taskDescription = key
      task.countOfBytesClientExpectsToSend = 1 << 10
      task.countOfBytesClientExpectsToReceive = lent.range.upperBound - lent.range.lowerBound
      tasks.append((key, task))
      state.withLock { state in
        state.record.parts[key] = Part(download: handOff.id.rawValue, range: lent.range, url: lent.url, headers: lent.headers, usesMobileData: mobile)
        state.tasks[key] = task
      }
    }
    // Written down before iOS has any of it, so that a launch after the system ended Swirl knows what's lent.
    saveRecord()
    for (_, task) in tasks { task.resume() }
    Self.logger.info("Lent \(tasks.count, privacy: .public) parts of a web download to iOS")
  }

  @MainActor
  func loaded() {
    takeInAll()
    // What a launch after a forced quit finds lent without a part goes back to the download's own connections, once the
    // session had time to tell what ended meanwhile.
    Task {
      try? await Task.sleep(for: .seconds(12))
      await tidy()
    }
  }

  @MainActor
  func stop(_ id: String) {
    let keys = state.withLock { state in state.record.parts.filter { $0.value.download == id }.map { $0.key } }
    for key in keys { cancel(key) }
  }

  // MARK: Coming and going

  /// Swirl is in front again: what iOS hasn't begun, or hasn't moved on for a while, comes back to Swirl's own connections,
  /// what arrived is taken in, and what nobody loads any more is given back.
  @MainActor
  func cameBack() {
    takeBackIdle()
    takeInAll()
    Task { await tidy() }
    // iOS's progress only says something while Swirl runs, so a part that stops moving on is looked for while it stays in front.
    guard Self.watch == nil else { return }
    Self.watch = Task {
      while true {
        try? await Task.sleep(for: .seconds(30))
        guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { break }
        takeBackIdle()
      }
      Self.watch = nil
    }
  }

  /// What iOS hasn't begun, or hasn't moved on for a while, comes back to Swirl's own connections.
  @MainActor
  private func takeBackIdle() {
    let now = Date.now
    let idle = state.withLock { state -> [String] in
      var keys: [String] = []
      for (key, task) in state.tasks where state.record.arrived[key] == nil {
        let bytes = task.countOfBytesReceived
        if bytes == 0 {
          keys.append(key)
          continue
        }
        if let last = state.progress[key], last.bytes == bytes {
          if now.timeIntervalSince(last.at) > Self.patience { keys.append(key) }
        } else {
          state.progress[key] = (bytes, now)
        }
      }
      return keys
    }
    for key in idle { cancel(key) }
  }

  /// Whether iOS may still load by itself: only while the route for web downloads goes direct. Otherwise what it has comes
  /// back, and the store says why web downloads wait for Swirl.
  @MainActor
  func followRoute() {
    let isDirect = WebDownloadStore.systemCanLoad()
    web.noteSystemRoute(isDirect: isDirect)
    guard !isDirect else { return }
    let keys = state.withLock { state in state.record.parts.keys.filter { state.record.arrived[$0] == nil } }
    guard !keys.isEmpty else { return }
    Self.logger.info("The route changed, so \(keys.count, privacy: .public) parts of web downloads go Swirl's own way")
    for key in keys { cancel(key) }
  }

  /// Stops a part, forgets it, and gives its stretch back to the download.
  @MainActor
  private func cancel(_ key: String) {
    let (part, task) = state.withLock { state -> (Part?, URLSessionDownloadTask?) in
      let task = state.tasks.removeValue(forKey: key)
      if let task { state.quiet.insert(task.taskIdentifier) }
      state.progress[key] = nil
      // A part that's there already is taken in instead.
      guard state.record.arrived[key] == nil else { return (nil, task) }
      return (state.record.parts.removeValue(forKey: key), task)
    }
    task?.cancel()
    guard let part else { return }
    saveRecord()
    Task {
      await web.giveBack(part.download, range: part.range)
      finishedIfEmpty(part.download)
    }
  }

  /// Gives back what's lent of every download but no part has, such as after the system ended Swirl between the two, or
  /// after a forced quit. Only once the session said what it still has, and had time to tell what ended meanwhile.
  @MainActor
  private func tidy() async {
    // Until the list is open, the downloads aren't known, and what's given back to them would be lost.
    guard Self.lending == 0, web.hasLoaded, let listed = state.withLock({ $0.listed }), Date.now.timeIntervalSince(listed) > 10 else { return }
    let orphans = state.withLock { state -> [String] in
      state.record.parts.keys.filter { state.tasks[$0] == nil && state.record.arrived[$0] == nil }
    }
    for key in orphans {
      guard let part = state.withLock({ $0.record.parts.removeValue(forKey: key) }) else { continue }
      await web.giveBack(part.download, range: part.range)
    }
    if !orphans.isEmpty { saveRecord() }
    for download in web.downloads where download.state != .done {
      let lent = await web.lent(download.id)
      // What's being lent meanwhile has no parts yet.
      guard Self.lending == 0 else { return }
      guard !lent.isEmpty else {
        finishedIfEmpty(download.id)
        continue
      }
      let held = state.withLock { state in state.record.parts.values.filter { $0.download == download.id }.map(\.range) }
      var covered = ByteRanges(held)
      for range in lent where !covered.contains(range) {
        for gap in covered.gaps(in: range) { await web.giveBack(download.id, range: gap) }
        covered.insert(range)
      }
      finishedIfEmpty(download.id)
    }
  }

  @MainActor
  private func finishedIfEmpty(_ id: String) {
    let has = state.withLock { state in state.record.parts.values.contains { $0.download == id } }
    if !has { web.systemFinished(id) }
  }

  // MARK: Taking in

  /// Offers every part that arrived to its download, unless the device's files are locked.
  @MainActor
  private func takeInAll() {
    let keys = state.withLock { Array($0.record.arrived.keys) }
    for key in keys { takeIn(key) }
  }

  @MainActor
  private func takeIn(_ key: String) {
    // What's protected can't be read or written until the device was unlocked. It's tried again then.
    guard UIApplication.shared.isProtectedDataAvailable, !Self.takingIn.contains(key) else { return }
    let found = state.withLock { state -> (part: Part, arrival: Arrival)? in
      guard let part = state.record.parts[key], let arrival = state.record.arrived[key] else { return nil }
      return (part, arrival)
    }
    guard let found else { return }
    let part = found.part, arrival = found.arrival
    Self.takingIn.insert(key)
    let file = folder.appending(path: key, directoryHint: .notDirectory)
    Task {
      defer { Self.takingIn.remove(key) }
      let result = await web.takeBack(part.download, range: part.range, from: file, address: arrival.address, status: arrival.status, headers: arrival.headers)
      switch result {
      case .joined, .refused:
        if case .refused(let problem) = result { Self.logger.info("A part from iOS wasn't used: \(problem.kindForLog, privacy: .public)") }
        state.withLock { state in
          state.record.arrived[key] = nil
          state.record.parts[key] = nil
        }
        try? FileManager.default.removeItem(at: file)
        saveRecord()
        finishedIfEmpty(part.download)
      case .later:
        break
      }
    }
  }

  private func saveRecord() {
    state.withLock { state in
      guard let data = try? JSONEncoder().encode(state.record) else { return }
      try? data.write(to: recordURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
  }

  // MARK: What the system tells

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    guard let key = downloadTask.taskDescription, key.count == 32, key.allSatisfy(\.isHexDigit) else { return }
    let response = downloadTask.response as? HTTPURLResponse
    let part = state.withLock { $0.record.parts[key] }
    guard let part, let response else { return }
    // The file is only there until this returns. One that isn't the length of its stretch can't be it.
    let length = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64) ?? -1
    guard length == part.range.upperBound - part.range.lowerBound, response.statusCode == 206 else { return }
    let target = folder.appending(path: key, directoryHint: .notDirectory)
    try? FileManager.default.removeItem(at: target)
    do { try FileManager.default.moveItem(at: location, to: target) } catch { return }
    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      if let name = name as? String, let value = value as? String, headers.count < 64, value.utf8.count <= 8_192 { headers[name] = value }
    }
    state.withLock { state in
      state.record.arrived[key] = Arrival(status: response.statusCode, headers: headers, address: downloadTask.currentRequest?.url)
      state.tasks[key] = nil
    }
    saveRecord()
    Task { @MainActor in self.takeIn(key) }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) {
    guard let key = downloadTask.taskDescription else { return }
    let isWrong = state.withLock { state -> Bool in
      guard let part = state.record.parts[key] else { return false }
      let length = part.range.upperBound - part.range.lowerBound
      state.progress[key] = (totalBytesWritten, .now)
      // A stranger that sends more than the stretch, or says it will, isn't sending the stretch.
      return totalBytesWritten > length || totalBytesExpectedToWrite != NSURLSessionTransferSizeUnknown && totalBytesExpectedToWrite != length
    }
    guard isWrong else { return }
    Task { @MainActor in self.cancel(key) }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let id = task.taskIdentifier
    let (key, isQuiet, hasArrived) = state.withLock { state -> (String?, Bool, Bool) in
      let isQuiet = state.quiet.remove(id) != nil
      guard let key = task.taskDescription else { return (nil, isQuiet, false) }
      if state.tasks[key]?.taskIdentifier == id { state.tasks[key] = nil }
      return (key, isQuiet, state.record.arrived[key] != nil)
    }
    guard let key, !isQuiet, !hasArrived else { return }
    if let error { Self.logger.info("iOS ended a part of a web download: \(error.kindForLog, privacy: .public)") }
    // Broke off, was cancelled by a forced quit, or wasn't the stretch: the download's own connections load it.
    Task { @MainActor in self.release(key) }
  }

  @MainActor
  private func release(_ key: String) {
    guard let part = state.withLock({ $0.record.parts.removeValue(forKey: key) }) else { return }
    saveRecord()
    Task {
      await web.giveBack(part.download, range: part.range)
      finishedIfEmpty(part.download)
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    Task { @MainActor in self.settle() }
  }

  // MARK: Being woken

  /// iOS woke Swirl, or started it, for what its background downloads did. Its completion handler goes back once what arrived
  /// was taken in, or after a while.
  @MainActor
  func handleEvents(_ completion: @escaping () -> Void) {
    start()
    Self.completions.append(completion)
    // The session may have told everything before iOS called here, and then nothing would hand the completion back.
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      self.settle()
    }
  }

  @MainActor
  private func settle() {
    takeInAll()
    guard !Self.completions.isEmpty, Self.awake == .invalid else { return }
    Self.awake = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { Self.finishEvents() }
    Task { @MainActor in
      let until = ContinuousClock.now + Self.wakeTime
      // A moment for the parts to be written, and for a download whose parts are all there to be checked and finished.
      try? await Task.sleep(for: .seconds(1))
      while ContinuousClock.now < until {
        takeInAll()
        let waits = !web.hasLoaded && state.withLock { !$0.record.arrived.isEmpty }
        guard waits || !Self.takingIn.isEmpty || web.downloads.contains(where: { $0.state == .checking }) else { break }
        try? await Task.sleep(for: .milliseconds(500))
      }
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

// The store calls it on the main actor. Declared apart, so that the class itself isn't taken to be on the main actor.
extension BackgroundDownloads: SystemDownloads {}

/// When web downloads go to iOS, and when they come back.
extension AppModel {
  /// Swirl is about to leave the screen: what can be lent goes to iOS now, while iOS still starts it at once.
  func lendWebDownloads() {
    systemDownloads.update(allowsMobileData: settings.queue.conditions.mobileData == .allowed)
    systemDownloads.followRoute()
    BackgroundDownloads.lending += 1
    Task {
      await web.lendToSystem()
      BackgroundDownloads.lending -= 1
    }
  }

  /// Swirl is in front again, and its own connections take over.
  func webDownloadsCameBack() {
    systemDownloads.update(allowsMobileData: settings.queue.conditions.mobileData == .allowed)
    systemDownloads.followRoute()
    systemDownloads.cameBack()
  }
}
