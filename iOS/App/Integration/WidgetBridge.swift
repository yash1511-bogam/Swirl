import Foundation
import TorrentEngine
import WidgetKit

/// Publishes the shared transfer summary for widgets, controls and Shortcuts.
///
/// Respects WidgetKit's refresh budget: timelines reload at once for meaningful changes (a transfer added,
/// finished or paused) and at most once a minute for progress.
@MainActor
final class WidgetBridge {
  private var lastSignature = ""
  private var lastWrite = Date.distantPast
  private var lastReload = Date.distantPast

  func publish(_ update: SessionUpdate, alternativeSpeeds: Bool, includeCompleted: Bool) {
    let torrents = update.torrents
    func transfer(_ t: TorrentSnapshot) -> SharedTransferState.Transfer {
      SharedTransferState.Transfer(
        id: t.id.rawValue, name: t.name, progress: t.progress, downloadRate: t.downloadRate, uploadRate: t.uploadRate,
        eta: t.eta, activity: t.activity.rawValue, isPaused: t.activity == .paused || t.activity == .stopped, isComplete: t.isComplete)
    }
    func rank(_ t: TorrentSnapshot) -> Int { t.activity == .downloading ? 0 : t.activity.isActive ? 1 : 2 }
    let downloading = torrents.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata }
    let wanted = downloading.reduce(Int64(0)) { $0 + $1.wantedSize }
    let ordered = torrents.sorted {
      rank($0) != rank($1) ? rank($0) < rank($1) : $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate
    }
    var state = SharedTransferState()
    state.downloadRate = update.statistics.downloadRate
    state.uploadRate = update.statistics.uploadRate
    state.activeCount = torrents.count { $0.activity.isActive }
    state.downloadingCount = downloading.count
    state.seedingCount = torrents.count { $0.activity == .seeding }
    state.queuedCount = torrents.count { $0.activity.isQueued }
    state.pausedCount = torrents.count { $0.activity == .paused || $0.activity == .stopped }
    state.completedCount = torrents.count(where: \.isComplete)
    state.totalCount = torrents.count
    state.overallProgress = wanted > 0 ? Double(downloading.reduce(Int64(0)) { $0 + $1.completedSize }) / Double(wanted) : nil
    state.alternativeSpeeds = alternativeSpeeds
    state.sessionDownloaded = update.statistics.sessionDownloaded
    state.sessionUploaded = update.statistics.sessionUploaded
    state.appIsRunning = true
    state.transfers = ordered.filter { !$0.isComplete || $0.activity.isActive }.prefix(10).map(transfer)
    if includeCompleted {
      state.recentlyCompleted = torrents.filter { $0.completedDate != nil }
        .sorted { ($0.completedDate ?? .distantPast) > ($1.completedDate ?? .distantPast) }.prefix(4).map(transfer)
    }

    let signature = torrents.map { "\($0.id.rawValue):\($0.activity.rawValue):\($0.isComplete)" }.joined(separator: ",")
      + "|\(alternativeSpeeds)|\(includeCompleted)|\(state.downloadRate >= 1)|\(state.uploadRate >= 1)"
    let now = Date.now, isMeaningful = signature != lastSignature
    if isMeaningful || now.timeIntervalSince(lastWrite) > 10 {
      state.write()
      lastWrite = now
    }
    if isMeaningful || (state.activeCount > 0 && now.timeIntervalSince(lastReload) > 60) {
      lastSignature = signature
      lastReload = now
      reload()
    }
  }

  func reload() {
    WidgetCenter.shared.reloadAllTimelines()
    ControlCenter.shared.reloadAllControls()
  }

  /// iOS is about to stop the app. The widgets keep the progress, but not speeds that are no longer true.
  func appWillPause() {
    SharedTransferState.modify { $0.stop() }
    lastSignature = ""
    reload()
  }
}

/// Receives commands from widgets, controls, Live Activities and Shortcuts through a Darwin notification.
@MainActor
final class CommandObserver {
  private let handler: ([SharedCommand]) -> Void

  init(handler: @escaping ([SharedCommand]) -> Void) {
    self.handler = handler
    CFNotificationCenterAddObserver(
      CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
      { _, observer, _, _, _ in
        guard let observer else { return }
        let instance = Unmanaged<CommandObserver>.fromOpaque(observer).takeUnretainedValue()
        Task { @MainActor in instance.drain() }
      },
      SharedCommands.notificationName as CFString, nil, .deliverImmediately)
  }

  func drain() {
    let commands = SharedCommands.drain()
    if !commands.isEmpty { handler(commands) }
  }
}
