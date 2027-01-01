import ActivityKit
import OSLog
import TorrentEngine
import UIKit

/// Shows transfers on the Lock Screen, in the Dynamic Island and in StandBy.
///
/// iOS only lets an app that's in front start an activity. Pausing from the activity keeps it there, so that
/// it can also be resumed from it.
@MainActor
final class LiveActivityController {
  private typealias TransferActivity = Activity<TransferActivityAttributes>
  private typealias State = TransferActivityAttributes.ContentState
  private static let logger = Logger(subsystem: "Swirl", category: "LiveActivity")
  private static let updateInterval: TimeInterval = 2
  /// If the app is stopped, the activity says that it's out of date.
  nonisolated private static let staleInterval: TimeInterval = 45
  /// Pictures of the sample are taken while the app isn't in front, and it doesn't go out of date.
  nonisolated private static var isSample: Bool {
    #if DEBUG
    ProcessInfo.processInfo.arguments.contains("-store")
    #else
    false
    #endif
  }
  /// How long a paused activity waits for the person to come back to it.
  private static let pausedInterval: Duration = .seconds(15 * 60)
  private static let visibleItems = 3
  /// How long one that can't follow its server any more stays, saying so.
  private static let lostTime: TimeInterval = 5 * 60

  private var activity: TransferActivity?
  /// It was started since the app was opened, and isn't one from before.
  private var isOwn = false
  private var lastState: State?
  private var lastUpdate = Date.distantPast
  /// Set when the person hides the activity, until these transfers end.
  private var isSuppressed = false
  private var goodbye: Task<Void, Never>?
  /// When to ask again after the system said no, which it also does for passing reasons.
  private var asksAgain = Date.distantPast

  init() {
    // One from before the app was stopped carries on rather than flicker.
    activity = TransferActivity.activities.first { $0.activityState == .active || $0.activityState == .stale }
    let spare = Set(TransferActivity.activities.map(\.id)).subtracting([activity?.id].compactMap(\.self))
    Task { await Self.end(spare, with: nil, after: .immediate) }
  }

  var isAllowed: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

  /// - Parameter server: The paired server that's shown. Its transfers take the place of this device's own while the app's
  ///   connection to it is current.
  func update(_ active: ActiveTransfers, uploadRate: Double, isEnabled: Bool, wasPaused: Bool, following server: ServerWidgets.Followed? = nil) {
    guard isEnabled else { return end() }
    if let server, server.isCurrent, !server.active.isEmpty {
      return show(server.active, uploadRate: server.uploadRate, server: State.Server(id: server.server, name: server.name, mayControl: server.mayControl))
    }
    if let followed = lastState?.server {
      let isSame = server?.server == followed.id
      // iOS ends the connection while Swirl isn't on screen, and a server may not be reachable. Then what it showed can't be
      // followed: it says so and goes, unless this device's own transfers take its place.
      if isSame, server?.isCurrent == false, active.isEmpty { return lost(followed) }
      if active.isEmpty { return isSame ? finish() : end() }
    }
    if active.isEmpty {
      if wasPaused { rest() } else { finish() }
      return
    }
    show(active, uploadRate: uploadRate, server: nil)
  }

  private func show(_ active: ActiveTransfers, uploadRate: Double, server: State.Server?) {
    goodbye?.cancel()
    goodbye = nil
    if let activity, activity.activityState == .dismissed || activity.activityState == .ended {
      self.activity = nil
      // The system ends them after some hours, and clears old ones when the phone restarts. Only one that's ours can have
      // been hidden by the person.
      isSuppressed = isOwn && activity.activityState == .dismissed
      isOwn = false
      lastState = nil
    }
    guard !isSuppressed else { return }

    var state = Self.state(for: active, uploadRate: uploadRate)
    state.server = server
    let isInFront = UIApplication.shared.applicationState == .active
    // The system can list one from before the app was stopped although it doesn't show it anymore. A new one takes its place as soon as
    // that's allowed, which is while the app is in front and nobody can see it change.
    if let activity, isOwn || !isInFront || !isAllowed || .now < asksAgain {
      guard state != lastState, Date.now.timeIntervalSince(lastUpdate) >= Self.updateInterval || lastState?.isPaused == true else { return }
      send(state, to: activity)
    } else if isInFront, isAllowed, .now >= asksAgain {
      let old = activity?.id
      do {
        let new = try TransferActivity.request(attributes: TransferActivityAttributes(), content: Self.content(state))
        activity = new
        isOwn = true
        if let old { Task { await Self.end([old], with: nil, after: .immediate) } }
        lastState = state
        lastUpdate = .now
        Self.logger.notice("Live Activity \(new.id, privacy: .public) started, \(String(describing: new.activityState), privacy: .public)")
      } catch {
        asksAgain = .now + 30
        Self.logger.error("Couldn’t start the Live Activity: \(error.kindForLog, privacy: .public)")
      }
    }
  }

  /// Everything was paused: stay, and offer to carry on.
  private func rest() {
    guard let activity else { return }
    // One from before the app was stopped has no state of ours yet.
    var state = lastState ?? activity.content.state
    guard !state.isPaused else { return }
    state.isPaused = true
    state.downloadRate = 0
    state.uploadRate = 0
    state.eta = nil
    for index in state.items.indices { state.items[index].rate = 0 }
    send(state, to: activity)
    goodbye = Task { [weak self] in
      try? await Task.sleep(for: Self.pausedInterval)
      if !Task.isCancelled { self?.end() }
    }
  }

  /// Everything arrived. The full arrow stays for a moment, so that it can be seen.
  private func finish() {
    isSuppressed = false
    goodbye?.cancel()
    guard let activity else { return end() }
    var state = lastState ?? activity.content.state
    if !state.isUploading { state.progress = 1 }
    state.downloadRate = 0
    state.eta = nil
    let id = activity.id, last = state
    self.activity = nil
    lastState = nil
    Task { await Self.end([id], with: last, after: .after(.now + (last.isUploading ? 2 : 20))) }
  }

  /// What it followed of a server can't be followed any more. It stays a while without numbers that nobody updates, and says so.
  private func lost(_ server: State.Server) {
    isSuppressed = false
    goodbye?.cancel()
    guard let activity else { return }
    var state = lastState ?? activity.content.state
    state.server = State.Server(id: server.id, name: server.name, mayControl: false, isLost: true)
    state.isPaused = false
    state.downloadRate = 0
    state.uploadRate = 0
    state.eta = nil
    for index in state.items.indices { state.items[index].rate = 0 }
    let id = activity.id, last = state
    self.activity = nil
    lastState = nil
    Task { await Self.end([id], with: last, after: .after(.now + Self.lostTime)) }
  }

  func end() {
    isSuppressed = false
    goodbye?.cancel()
    guard let activity else { return }
    self.activity = nil
    lastState = nil
    let id = activity.id
    Task { await Self.end([id], with: nil, after: .immediate) }
  }

  private func send(_ state: State, to activity: TransferActivity) {
    lastState = state
    lastUpdate = .now
    let id = activity.id
    Task { await Self.update(id, to: state) }
  }

  // `Activity` isn't Sendable, so asynchronous work looks activities up by their identifier.

  nonisolated private static func update(_ id: String, to state: State) async {
    for activity in TransferActivity.activities where activity.id == id { await activity.update(content(state)) }
  }

  nonisolated private static func end(_ ids: Set<String>, with state: State?, after policy: ActivityUIDismissalPolicy) async {
    for activity in TransferActivity.activities where ids.contains(activity.id) {
      await activity.end(state.map(content), dismissalPolicy: policy)
    }
  }

  nonisolated private static func content(_ state: State) -> ActivityContent<State> {
    ActivityContent(state: state, staleDate: state.isPaused || isSample ? nil : .now + staleInterval, relevanceScore: state.isPaused ? 20 : 100)
  }

  private static func state(for active: ActiveTransfers, uploadRate: Double) -> State {
    let count = active.items.count
    let title =
      if count == 1 { shortened(active.items[0].name, bytes: 240) }
      else if active.items.allSatisfy({ $0.direction == .download }) { String(localized: "\(count) downloads") }
      else { String(localized: "\(count) transfers") }
    return State(
      title: title, isUploading: !active.isDownloading, progress: active.progress,
      items: active.items.prefix(visibleItems).map {
        .init(name: shortened($0.name, bytes: 160), isUpload: $0.direction == .upload, progress: $0.progress, rate: $0.rate)
      },
      count: count, downloadRate: active.downloadRate, uploadRate: uploadRate, eta: active.eta)
  }

  /// Activity data is limited to 4 KB, so very long names are cut to a number of UTF-8 bytes.
  private static func shortened(_ name: String, bytes limit: Int) -> String {
    var used = 0
    return String(name.prefix { used += String($0).utf8.count; return used <= limit })
  }
}
