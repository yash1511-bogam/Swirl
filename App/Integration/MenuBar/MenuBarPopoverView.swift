import SwiftUI
import TorrentEngine

/// The menu bar popover: speeds, overall progress, active transfers and quick actions.
struct MenuBarPopoverView: View {
  @Environment(TorrentStore.self) private var store
  @Environment(AppSettings.self) private var settings
  @Environment(MediaStore.self) private var media
  let router: WindowRouter
  /// Covers it like the windows while Swirl is locked.
  let lock: AppLock
  let close: () -> Void

  private var active: [TorrentSnapshot] {
    store.torrentsHere.filter { $0.activity == .downloading || $0.activity == .fetchingMetadata || $0.uploadRate >= 1 }
      .sorted { $0.downloadRate + $0.uploadRate > $1.downloadRate + $1.uploadRate }
  }

  private var recent: [TorrentSnapshot] {
    store.torrentsHere.filter { $0.completedDate != nil }
      .sorted { ($0.completedDate ?? .distantPast) > ($1.completedDate ?? .distantPast) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      SpeedSummary(download: store.downloadRateHere, upload: store.statisticsHere.uploadRate)

      if let progress = store.downloadProgressHere {
        VStack(alignment: .leading, spacing: 6) {
          ProgressBar(value: progress, tint: .download, height: 6)
          HStack {
            Text("\(store.countHere(.downloading)) downloading · \(store.countHere(.active)) active")
            Spacer()
            Text(Format.percent(progress))
              .monospacedDigit()
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
      } else {
        Text(store.torrentsHere.isEmpty ? "No transfers" : "\(store.countHere(.active)) active · \(store.countHere(.completed)) completed")
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      let videos = media.items.filter(\.isRunning).prefix(3)
      if !active.isEmpty || !videos.isEmpty {
        VStack(spacing: 10) {
          ForEach(videos) { MiniMediaRow(item: $0) }
          ForEach(active.prefix(5 - videos.count)) { torrent in
            MiniTransferRow(torrent: torrent)
          }
        }
      }

      GlassEffectContainer(spacing: 8) {
        HStack(spacing: 8) {
          Button("Pause All", systemImage: "pause.fill") { store.pauseAllHere() }
            .disabled(!store.canPauseAnyHere)
            .help("Pause all transfers")
          Button("Resume All", systemImage: "play.fill") { store.resumeAllHere() }
            .disabled(!store.canResumeAnyHere)
            .help("Resume all transfers")
          Toggle(isOn: Binding(get: { settings.alternativeSpeedsEnabled }, set: { settings.alternativeSpeedsEnabled = $0 })) {
            Label("Alternative Speeds", systemImage: "tortoise")
          }
          .toggleStyle(.button)
          .help("Alternative speed limits")
          Spacer()
          Button("Add Magnet Link…", systemImage: "link.badge.plus") {
            router.showMainWindow()
            store.isAddingMagnet = true
            close()
          }
          .help("Add a magnet link")
          Button("Download Video or Audio…", systemImage: "play.rectangle.on.rectangle") {
            router.showMainWindow()
            store.downloadMedia()
            close()
          }
          .help("Download video or audio from a link")
          Button("Settings…", systemImage: "gear") {
            router.showSettings()
            close()
          }
          .help("Open Settings")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .controlSize(.large)
      }

      if !recent.isEmpty {
        Menu("Recent Transfers") {
          ForEach(recent.prefix(8)) { torrent in
            Button(torrent.name) {
              // It's this Mac's, so the window shows this Mac's transfers for it.
              if store.remote != nil { store.servers?.show(nil) }
              store.select(torrent.id)
              router.showMainWindow()
              close()
            }
          }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
      }

      Divider()

      HStack {
        Button("Open Swirl") {
          router.showMainWindow()
          close()
        }
        .keyboardShortcut(.defaultAction)
        Spacer()
        Button("Quit") { NSApp.terminate(nil) }
          .keyboardShortcut("q")
      }
      .buttonStyle(.borderless)
    }
    .padding(16)
    .frame(width: 320)
    // Inside the body, so that it follows the lock: the popover is made once, outside of any scene.
    .lockable(lock)
  }
}

extension TorrentStore {
  // What the menu bar shows: this Mac's own transfers, also while the store's lists are a paired server's.

  var torrentsHere: [TorrentSnapshot] { remote == nil ? torrents : localUpdate?.torrents ?? [] }
  var statisticsHere: SessionStatistics { remote == nil ? statistics : localUpdate?.statistics ?? SessionStatistics() }
  /// Torrents, video and audio, and web downloads together.
  var downloadRateHere: Double { statisticsHere.downloadRate + (media?.downloadRate ?? 0) + (web?.downloadRate ?? 0) }
  var canPauseAnyHere: Bool { torrentsHere.contains(where: \.canPause) || media?.canPauseAny == true || web?.canPauseAny == true }
  var canResumeAnyHere: Bool { torrentsHere.contains(where: \.canResume) || media?.canResumeAny == true || web?.canResumeAny == true }

  func countHere(_ filter: TransferFilter) -> Int { remote == nil ? filterCounts[filter] ?? 0 : torrentsHere.filter(filter.matches).count }

  /// Combined progress of everything this Mac downloads.
  var downloadProgressHere: Double? {
    guard remote != nil else { return overallDownloadProgress }
    let downloading = torrentsHere.filter { $0.activity == .downloading && $0.hasMetadata }
    let wanted = downloading.reduce(Int64(0)) { $0 + $1.wantedSize }
    guard wanted > 0 else { return nil }
    return Double(downloading.reduce(Int64(0)) { $0 + $1.completedSize }) / Double(wanted)
  }
}

/// Large download and upload speeds with their direction symbols.
struct SpeedSummary: View {
  let download: Double
  let upload: Double

  var body: some View {
    HStack(spacing: 18) {
      SpeedFigure(direction: .download, rate: download)
      SpeedFigure(direction: .upload, rate: upload)
    }
    .accessibilityElement(children: .combine)
  }
}

struct SpeedFigure: View {
  enum Direction { case download, upload }
  let direction: Direction
  let rate: Double

  var body: some View {
    Label {
      Text(Format.rate(rate, idle: Format.zeroRate))
        .font(.title3.weight(.semibold))
        .monospacedDigit()
        .contentTransition(.numericText())
    } icon: {
      Image(systemName: direction == .download ? "arrow.down" : "arrow.up")
        .font(.body.weight(.bold))
        .foregroundStyle(direction == .download ? Color.accentColor : Color.upload)
    }
    .accessibilityLabel(direction == .download ? "Download speed" : "Upload speed")
    .accessibilityValue(Format.rate(rate, idle: "zero"))
  }
}

/// A compact transfer row for the menu bar and the floating panel.
struct MiniTransferRow: View {
  let torrent: TorrentSnapshot

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(torrent.name)
          .lineLimit(1)
          .truncationMode(.middle)
        Spacer(minLength: 8)
        Text(torrent.activity == .seeding ? Format.rate(torrent.uploadRate) : Format.rate(torrent.downloadRate))
          .font(.caption)
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }
      .font(.callout)
      ProgressBar(value: torrent.progress, tint: TransferStatusText.tint(torrent.activity), height: 4)
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue("\(Format.percent(torrent.progress)), \(TransferStatusText.describe(torrent))")
  }
}
