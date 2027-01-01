import BackgroundTasks
import OSLog
import TorrentEngine
import UIKit

/// Keeps downloads going when the person leaves the app.
///
/// iOS stops apps that aren't in front. A continued task, which has to be asked for while the app is still in
/// front, lets a download that the person started carry on, for as long as it makes progress and iOS can spare
/// the power. iOS shows its own small progress for it and may end it. The refresh task then looks in from time
/// to time, for feeds and to pick up a download for half a minute.
@MainActor
final class BackgroundTransfers {
  private static let logger = Logger(subsystem: "Swirl", category: "Background")
  private static let prefix = (Bundle.main.bundleIdentifier ?? "") + ".transfer."
  private static let refresh = (Bundle.main.bundleIdentifier ?? "") + ".refresh"

  /// Called when iOS ends the time it gave.
  var onExpire: (() -> Void)?
  /// Called for a refresh. Returns once it's done.
  var onRefresh: (() async -> Void)?

  private var running: BGContinuedProcessingTask?
  private var requested: String?
  /// After iOS said no, or the person ended it, there's no point in asking again right away.
  private var asksAgain = Date.distantPast
  private static let patience: TimeInterval = 5 * 60
  private var grace = UIBackgroundTaskIdentifier.invalid

  /// Whether transfers keep moving with the app in the background.
  var isRunning: Bool { running != nil }

  /// Has to be called before the app finishes launching.
  func register() {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refresh, using: .main) { [weak self] task in
      MainActor.assumeIsolated { self?.runRefresh(task) }
    }
  }

  // MARK: Continued

  /// Asks for time to finish. Nothing happens if there's some already.
  func begin(_ active: ActiveTransfers) {
    guard running == nil, requested == nil, !active.isEmpty, .now >= asksAgain, UIApplication.shared.applicationState != .background else { return }
    let identifier = Self.prefix + UUID().uuidString
    BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
      MainActor.assumeIsolated { self?.started(task) }
    }
    let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: Self.title(active), subtitle: Self.subtitle(active))
    request.strategy = .queue
    do {
      try BGTaskScheduler.shared.submit(request)
      requested = identifier
    } catch {
      asksAgain = .now + Self.patience
      Self.logger.info("No time in the background: \(error.kindForLog, privacy: .public)")
    }
  }

  private func started(_ task: BGTask) {
    guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
    running = task
    task.progress.totalUnitCount = 10_000
    task.expirationHandler = { [weak self] in
      Task { @MainActor in
        self?.end(success: false)
        self?.asksAgain = .now + Self.patience
        self?.onExpire?()
      }
    }
  }

  func update(_ active: ActiveTransfers) {
    guard let running else { return }
    if active.isEmpty { return end(success: true) }
    // Going back would look like something was lost, as when another download starts.
    let done = Int64((active.progress ?? 0) * 10_000)
    running.progress.completedUnitCount = max(min(done, 9_999), 1)
    running.updateTitle(Self.title(active), subtitle: Self.subtitle(active))
  }

  private func end(success: Bool) {
    if success { running?.progress.completedUnitCount = 10_000 }
    running?.setTaskCompleted(success: success)
    running = nil
    requested = nil
  }

  /// There's nothing left that needs the time.
  func cancel() {
    if let requested, running == nil { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: requested) }
    end(success: true)
  }

  private static func title(_ active: ActiveTransfers) -> String {
    active.items.count == 1 ? active.items[0].name : String(localized: "\(active.items.count) transfers")
  }

  private static func subtitle(_ active: ActiveTransfers) -> String {
    var parts = [Format.rate(active.isDownloading ? active.downloadRate : active.items.reduce(0) { $0 + $1.rate }, idle: Format.zeroRate)]
    if let eta = active.eta { parts.append(String(localized: "\(Format.eta(eta)) remaining")) }
    return parts.joined(separator: " · ")
  }

  // MARK: Refresh

  func scheduleRefresh() {
    let request = BGAppRefreshTaskRequest(identifier: Self.refresh)
    request.earliestBeginDate = .now + 30 * 60
    try? BGTaskScheduler.shared.submit(request)
  }

  private func runRefresh(_ task: BGTask) {
    scheduleRefresh()
    let work = Task {
      await onRefresh?()
      task.setTaskCompleted(success: !Task.isCancelled)
    }
    task.expirationHandler = { work.cancel() }
  }

  // MARK: Leaving

  /// The few seconds every app gets to finish what it's doing, used to save.
  func finish(_ work: @escaping @MainActor () async -> Void) {
    guard grace == .invalid else { return }
    grace = UIApplication.shared.beginBackgroundTask(withName: "Save") { [weak self] in self?.endGrace() }
    Task {
      await work()
      endGrace()
    }
  }

  private func endGrace() {
    guard grace != .invalid else { return }
    UIApplication.shared.endBackgroundTask(grace)
    grace = .invalid
  }
}
