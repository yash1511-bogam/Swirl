#if DEBUG
import SwiftUI
import TorrentEngine
import WidgetKit

/// Every widget at the size iOS gives it, drawn inside the app: `-screen widgets -page 1…4`.
struct WidgetGallery: View {
  /// The app's samples, made into what the widgets read the same way as real transfers: 34.1 and 4.1 MB/s.
  private static let samples: (update: SessionUpdate, active: ActiveTransfers) = {
    let torrents = TorrentSnapshot.samples.filter { $0.activity != .error }
    var statistics = SessionStatistics()
    statistics.downloadRate = torrents.reduce(0) { $0 + $1.downloadRate }
    statistics.uploadRate = torrents.reduce(0) { $0 + $1.uploadRate }
    let video = ActiveTransfers.Item(
      id: "video", name: "Big Buck Bunny – 60 fps 4K", direction: .download, progress: 0.58, rate: 9_400_000, goal: 312_976_000)
    let song = ActiveTransfers.Item(id: "song", name: "Sprite Fright – Soundtrack", direction: .download, progress: 1, rate: 0, goal: 8_100_000)
    return (SessionUpdate(torrents: torrents, statistics: statistics), ActiveTransfers(torrents, others: [video, song]))
  }()
  private let state = SharedTransferState(Self.samples.update, media: [], active: Self.samples.active, alternativeSpeeds: false, includeCompleted: true)
  private var entry: TransfersEntry { TransfersEntry(date: .now, state: state) }

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        switch Demo.value("-page") {
        case "2":
          widget(.systemExtraLarge, 748, 356)
        case "4":
          ForEach([false, true], id: \.self) { isStandBy in
            HStack(spacing: 16) {
              small(SpeedsView(state: state, showsStandBy: isStandBy), isStandBy)
              small(RemainingView(state: state, showsStandBy: isStandBy), isStandBy)
            }
          }
          small(StandByWidget(state: state, family: .systemSmall), true)
          if let tall = WidgetFamily.tall.first {
            HStack(spacing: 16) {
              StandByWidget(state: state, family: tall).padding(16).frame(width: 300, height: 420).background(.black)
              widget(tall, 300, 420)
            }
          }
        case "3":
          accessories(.vibrant).environment(\.colorScheme, .dark)
          tinted
          activity
        default:
          HStack(spacing: 16) {
            widget(.systemSmall, 170, 170)
            widget(.systemSmall, 170, 170, idle: true)
          }
          widget(.systemMedium, 364, 170)
          widget(.systemLarge, 364, 382)
        }
      }
      .padding(.vertical, 16)
      .frame(maxWidth: .infinity)
    }
    .background(LinearGradient(colors: [.teal, .indigo], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
  }

  private func small(_ view: some View, _ isStandBy: Bool) -> some View {
    view.padding(16).frame(width: 170, height: 170)
      .background { if isStandBy { Color.black } else { WidgetGround() } }
      .clipShape(.rect(cornerRadius: 24, style: .continuous))
  }

  private func widget(_ family: WidgetFamily, _ width: CGFloat, _ height: CGFloat, idle: Bool = false) -> some View {
    var quiet = state
    quiet.stop()
    quiet.overallProgress = nil
    return TransfersWidgetView(entry: TransfersEntry(date: .now, state: idle ? quiet : state), shownFamily: family)
      .padding(16)
      .frame(width: width, height: height)
      .background { WidgetGround() }
      .clipShape(.rect(cornerRadius: 24, style: .continuous))
  }

  /// As on the Lock Screen, where the system makes everything one colour.
  private func accessories(_ mode: WidgetRenderingMode) -> some View {
    VStack(spacing: 16) {
      AccessoryView(state: state, shownFamily: .accessoryInline).font(.headline)
      HStack(spacing: 16) {
        AccessoryView(state: state, shownFamily: .accessoryCircular).frame(width: 76, height: 76)
        AccessoryView(state: state, shownFamily: .accessoryRectangular).frame(width: 172, height: 76)
      }
      AccessoryView(state: nil, shownFamily: .accessoryRectangular).frame(width: 172, height: 76)
    }
    .foregroundStyle(.white)
    .environment(\.widgetRenderingMode, mode)
  }

  /// The Home Screen's tinted and clear styles.
  private var tinted: some View {
    TransfersWidgetView(entry: entry, shownFamily: .systemMedium)
      .padding(16)
      .frame(width: 364, height: 170)
      .background(.white.opacity(0.14), in: .rect(cornerRadius: 24, style: .continuous))
      .environment(\.widgetRenderingMode, .accented)
      .environment(\.colorScheme, .dark)
  }

  private var activity: some View {
    let one = TransferActivityAttributes.ContentState(
      title: "Ubuntu 26.04 LTS Desktop (arm64)", isUploading: false, progress: 0.72,
      items: [.init(name: "Ubuntu 26.04 LTS Desktop (arm64)", isUpload: false, progress: 0.72, rate: 18_400_000)], count: 1, downloadRate: 18_400_000,
      uploadRate: 1_240_000, eta: 96)
    let all = Self.samples.active
    var several = one
    several.title = "\(all.items.count) transfers"
    several.count = all.items.count
    several.progress = all.progress
    several.items = all.items.prefix(3).map { .init(name: $0.name, isUpload: $0.direction == .upload, progress: $0.progress, rate: $0.rate) }
    several.downloadRate = all.downloadRate
    several.uploadRate = state.uploadRate
    several.eta = all.eta
    var paused = one, sharing = one
    paused.isPaused = true
    sharing.isUploading = true
    return VStack(spacing: 12) {
      // What's in the island where it can't get wider.
      HStack(spacing: 12) {
        ForEach([one, paused, sharing], id: \.self) { RoundStatus(state: $0).padding(6).background(.black, in: .circle) }
      }
      LockScreenActivity(state: one, isStale: false).background(.black.opacity(0.55), in: .rect(cornerRadius: 24))
      LockScreenActivity(state: several, isStale: false).background(.black.opacity(0.55), in: .rect(cornerRadius: 24))
    }
    .frame(width: 370)
  }
}
#endif
