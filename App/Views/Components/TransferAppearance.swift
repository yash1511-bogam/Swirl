import SwiftUI
import TorrentEngine

/// Wording, symbols and tints for transfer states, shared by every surface.
enum TransferStatusText {
  static func title(_ activity: TorrentActivity) -> String {
    switch activity {
    case .checking: String(localized: "Checking")
    case .fetchingMetadata: String(localized: "Fetching Metadata")
    case .downloading: String(localized: "Downloading")
    case .seeding: String(localized: "Seeding")
    case .paused: String(localized: "Paused")
    case .stopped: String(localized: "Stopped")
    case .queuedForDownload: String(localized: "Queued")
    case .queuedForSeeding: String(localized: "Queued to Seed")
    case .error: String(localized: "Error")
    }
  }

  /// A one-line description including the most useful number for the state.
  static func describe(_ t: TorrentSnapshot) -> String {
    switch t.activity {
    // A regular check goes on while it seeds, also while it's paused or stopped. `.checking` always counts, so it has a line of its own.
    case .checking,
      .seeding where t.check != nil, .paused where t.check != nil, .stopped where t.check != nil, .queuedForSeeding where t.check != nil:
      t.check.map { checking($0, t.activity) } ?? String(localized: "Checking \(Format.percent(t.checkProgress ?? 0))")
    // Why it waits in the queue, for seeds too: its places, a time plan or a condition (WaitReason).
    case .downloading where t.notice != nil, .queuedForDownload where t.notice != nil, .queuedForSeeding where t.notice != nil:
      String(localized: "Waiting: \(t.notice ?? "")")
    case .downloading where t.destination != nil && t.progress >= 0.999: String(localized: "Finishing the upload")
    case .downloading where t.isStalled: String(localized: "Stalled")
    case .stopped where t.isComplete && t.destination != nil: String(localized: "Saved to the cloud")
    case .downloading:
      t.eta.map { String(localized: "\(Format.eta($0)) remaining") } ?? String(localized: "Downloading")
    case .seeding where t.cloudSeeding?.isOn == true: CloudSeedingLine.seeding(t)
    case .seeding: String(localized: "Seeding to \(t.connectedPeers) peers")
    case .error: t.errorMessage ?? String(localized: "Error")
    default: title(t.activity)
    }
  }

  /// How far a check of local data got and how long the rest takes, or why it waits.
  static func checking(_ check: CheckStatus, _ activity: TorrentActivity) -> String {
    let percent = Format.percent(check.progress)
    if check.isPaused { return String(localized: "Check paused at \(percent)") }
    if check.isWaiting { return String(localized: "Waiting to check") }
    if activity == .seeding { return String(localized: "Seeding, checking \(percent)") }
    if let remaining = check.remaining { return String(localized: "Checking \(percent), \(Format.eta(remaining)) remaining") }
    return String(localized: "Checking \(percent)")
  }

  static func symbol(_ activity: TorrentActivity) -> String {
    switch activity {
    case .checking: "arrow.trianglehead.2.clockwise.rotate.90"
    case .fetchingMetadata: "magnifyingglass"
    case .downloading: "arrow.down.circle.fill"
    case .seeding: "arrow.up.circle.fill"
    case .paused, .stopped: "pause.circle.fill"
    case .queuedForDownload, .queuedForSeeding: "clock.fill"
    case .error: "exclamationmark.triangle.fill"
    }
  }

  static func tint(_ activity: TorrentActivity) -> Color {
    switch activity {
    case .downloading, .fetchingMetadata: .accentColor
    case .seeding: Color.upload
    case .checking: .checking
    case .error: Color(nsColor: .systemRed)
    case .paused, .stopped, .queuedForDownload, .queuedForSeeding: .secondary
    }
  }
}

/// A slim progress bar with its percentage, used in the transfer list.
struct ProgressCell: View {
  let torrent: TorrentSnapshot
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let value = torrent.activity == .checking ? (torrent.checkProgress ?? 0) : torrent.progress
    VStack(alignment: .leading, spacing: 3) {
      HStack(spacing: 8) {
        ProgressBar(value: value, tint: TransferStatusText.tint(torrent.activity))
          .animation(reduceMotion ? nil : .smooth(duration: 0.6), value: value)
        Text(Format.percent(value, precise: true))
          .font(.callout)
          .monospacedDigit()
          .foregroundStyle(.secondary)
          .frame(minWidth: 42, alignment: .trailing)
      }
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Progress")
      .accessibilityValue(Format.percent(value, precise: true))
      // The upload half of a transfer to the cloud, under the download's.
      if let sending = torrent.sending { SendingLine(sending: sending, isCompact: true).padding(.trailing, 50) }
      // Why it shares less than it could from the cloud.
      if let seeding = torrent.cloudSeeding, seeding.notice != nil { CloudSeedingLine(status: seeding).padding(.trailing, 50) }
    }
  }
}

/// The state symbol beside a transfer's name.
struct StateSymbol: View {
  let activity: TorrentActivity
  @Environment(\.backgroundProminence) private var background

  var body: some View {
    Image(systemName: TransferStatusText.symbol(activity))
      .symbolRenderingMode(.hierarchical)
      .foregroundStyle(background == .increased ? .white : TransferStatusText.tint(activity))
      .contentTransition(.symbolEffect(.replace))
      .accessibilityLabel(TransferStatusText.title(activity))
  }
}

/// A slim, state-coloured progress bar that keeps its colour in every appearance.
struct ProgressBar: View {
  let value: Double
  let tint: Color
  var height: CGFloat = 5
  @Environment(\.backgroundProminence) private var background

  var body: some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(.quaternary)
        Capsule()
          // On a selected row, which has the accent colour itself, it would be hard to see.
          .fill(background == .increased ? .white : tint)
          .frame(width: max(proxy.size.width * min(max(value, 0), 1), value > 0 ? height : 0))
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}
