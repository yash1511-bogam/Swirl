import Foundation
import MediaKit
import TorrentEngine

extension SharedTransferState {
  /// What widgets, controls and Shortcuts show, with the same numbers as the app's overview. Videos and music count as much as torrents do.
  /// - Parameter active: What's moving. Its speed has every download once, so the engine's own total isn't added to it.
  init(_ update: SessionUpdate, media: [MediaItem], active: ActiveTransfers, alternativeSpeeds: Bool, includeCompleted: Bool) {
    self.init()
    let torrents = update.torrents, running = media.filter { $0.state == .downloading || $0.state == .converting }
    downloadRate = active.downloadRate
    uploadRate = update.statistics.uploadRate
    activeCount = torrents.count { $0.activity.isActive } + running.count
    downloadingCount = torrents.count { $0.activity == .downloading || $0.activity == .fetchingMetadata } + running.count
    seedingCount = torrents.count { $0.activity == .seeding }
    queuedCount = torrents.count { $0.activity.isQueued } + media.count { $0.state == .waiting }
    pausedCount = torrents.count { $0.activity == .paused || $0.activity == .stopped } + media.count { $0.state == .paused }
    completedCount = torrents.count(where: \.isComplete) + media.count { $0.state == .finished }
    totalCount = torrents.count + media.count
    overallProgress = active.isDownloading ? active.progress : nil
    self.alternativeSpeeds = alternativeSpeeds
    sessionDownloaded = update.statistics.sessionDownloaded
    sessionUploaded = update.statistics.sessionUploaded
    appIsRunning = true

    let ofTorrents = torrents.filter { !$0.isComplete || $0.activity.isActive }.map { torrent in
      (rank: torrent.activity == .downloading ? 0 : torrent.activity.isActive ? 1 : 2, transfer: Transfer(torrent))
    }
    let ofMedia = media.filter { $0.state != .finished }.map { item in
      (rank: item.state == .downloading || item.state == .converting ? 0 : 2, transfer: Transfer(item))
    }
    // Those that are equally fast stay in the order they have in the app.
    transfers = (ofTorrents + ofMedia).enumerated().sorted {
      let (a, b) = ($0.element, $1.element)
      if a.rank != b.rank { return a.rank < b.rank }
      let (first, second) = (a.transfer.downloadRate + a.transfer.uploadRate, b.transfer.downloadRate + b.transfer.uploadRate)
      return first != second ? first > second : $0.offset < $1.offset
    }.prefix(10).map(\.element.transfer)
    if includeCompleted {
      recentlyCompleted = torrents.filter { $0.completedDate != nil }
        .sorted { ($0.completedDate ?? .distantPast) > ($1.completedDate ?? .distantPast) }.prefix(4).map(Transfer.init)
    }
  }
}

extension SharedTransferState.Transfer {
  init(_ torrent: TorrentSnapshot) {
    self.init(
      id: torrent.id.rawValue, name: torrent.name, progress: torrent.progress, downloadRate: torrent.downloadRate, uploadRate: torrent.uploadRate, eta: torrent.eta,
      activity: torrent.activity.rawValue, isPaused: torrent.activity == .paused || torrent.activity == .stopped, isComplete: torrent.isComplete)
  }

  init(_ item: MediaItem) {
    let isConverting = item.state == .converting
    self.init(
      id: item.id, name: item.title, progress: isConverting ? 1 : item.fraction ?? 0, downloadRate: item.bytesPerSecond, uploadRate: 0, eta: isConverting ? nil : item.eta,
      activity: item.state.rawValue, isPaused: item.state == .paused || item.state == .failed, isComplete: false, isMedia: true)
  }
}

/// Decides when widgets have to hear from the app. The system only lets them be drawn anew so many times a day, and between two times they carry on by
/// themselves (`SharedTransferState.timeline`). So it's right away when something starts, stops or finishes, and otherwise once they'd show something else
/// than what's true.
@MainActor
final class WidgetPace {
  private var signature = ""
  private var shown: SharedTransferState?
  private var lastWrite = Date.distantPast
  private let server: String?

  /// - Parameter server: For a paired server's widgets, which read a file of their own (SharedServers.swift).
  init(server: String? = nil) { self.server = server }

  private func write(_ state: SharedTransferState) {
    if let server { state.write(server: server) } else { state.write() }
  }

  /// - Parameter pause: The shortest time between two corrections, in seconds.
  /// - Returns: Whether the widgets have to be drawn anew. What they read is written here.
  func publish(_ state: SharedTransferState, pause: TimeInterval) -> Bool {
    let now = Date.now
    let new = state.transfers.map { "\($0.id):\($0.activity):\($0.isPaused):\($0.isComplete)" }.joined(separator: ",")
      + "|\(state.completedCount)|\(state.totalCount)|\(state.recentlyCompleted.map(\.id))|\(state.alternativeSpeeds)|\(state.downloadRate >= 1)|\(state.uploadRate >= 1)"
      + "|\(state.appIsRunning)|\(state.asOf?.timeIntervalSince1970 ?? 0)"
    let isNews = new != signature
    if isNews || now.timeIntervalSince(lastWrite) > 10 {
      write(state)
      lastWrite = now
    }
    if !isNews {
      guard let shown, state.downloadRate >= 1 || state.uploadRate >= 1 || state.activeCount > 0 else { return false }
      let age = now.timeIntervalSince(shown.updated)
      guard age > 5 * 60 || age > pause && state.isFar(from: shown.advanced(by: age)) else { return false }
      write(state)
      lastWrite = now
    }
    signature = new
    shown = state
    return true
  }

  /// The next one is drawn in any case.
  func forget() { signature = "" }
}
