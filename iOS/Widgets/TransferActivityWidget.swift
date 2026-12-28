#if WIDGETS || DEBUG  // The app draws them in its developer's gallery.
import ActivityKit
import SwiftUI
import WidgetKit

/// Transfers on the Lock Screen, in StandBy and in the Dynamic Island. The icon fills from bottom to top.
struct TransferActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: TransferActivityAttributes.self) { context in
      LockScreenActivity(state: context.state, isStale: context.isStale)
        .activityBackgroundTint(.black.opacity(0.55))
        .activitySystemActionForegroundColor(.white)
        .widgetURL(URL(string: "swirl://overview"))
    } dynamicIsland: { context in
      let state = context.state
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          FillingAppIcon(progress: state.progress, size: 46).padding(.leading, 4).padding(.top, 2)
        }
        DynamicIslandExpandedRegion(.trailing) {
          PauseButton(isPaused: state.isPaused, size: 46).padding(.trailing, 4).padding(.top, 2)
        }
        DynamicIslandExpandedRegion(.center) {
          VStack(spacing: 2) {
            Text(state.title).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(ActivityWords.subtitle(state, isStale: context.isStale)).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
          }
        }
        DynamicIslandExpandedRegion(.bottom) {
          ActivityBody(state: state, most: 2).padding(.horizontal, 4).padding(.top, 4)
        }
      } compactLeading: {
        ActivityIcon(progress: state.progress)
      } compactTrailing: {
        if #available(iOS 27.0, *) { FittingStatus(state: state) } else { CompactStatus(state: state) }
      } minimal: {
        ActivityIcon(progress: state.progress)
      }
      .keylineTint(ArrowArtwork.layers[4].top.color)
      .widgetURL(URL(string: "swirl://overview"))
    }
    .supplementalActivityFamilies([.small])
  }
}

/// Small enough for the island, and still a level rather than a number.
private struct ActivityIcon: View {
  let progress: Double?

  var body: some View {
    FillingAppIcon(progress: progress, size: 24)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Swirl transfer progress")
      .accessibilityValue(progress.map { Format.percent($0) } ?? String(localized: "Preparing"))
  }
}

private struct CompactStatus: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    Group {
      if state.isPaused {
        Image(systemName: "pause.fill").foregroundStyle(.secondary)
      } else if let progress = state.progress, !state.isUploading {
        Text(Format.percent(progress)).foregroundStyle(ArrowArtwork.layers[5].top.color)
      } else {
        Text((state.isUploading ? "↑" : "↓") + Format.compactRate(state.isUploading ? state.uploadRate : state.downloadRate))
          .foregroundStyle(state.isUploading ? .green : .white)
      }
    }
    .font(.system(size: 14, weight: .semibold, design: .rounded))
    .monospacedDigit()
    .contentTransition(.numericText())
  }
}

/// The same as a circle where the island can't get wider: on its side, and on a phone that folds.
@available(iOS 27.0, *)
private struct FittingStatus: View {
  let state: TransferActivityAttributes.ContentState
  @Environment(\.isDynamicIslandLimitedInWidth) private var isLimited

  var body: some View {
    if isLimited { RoundStatus(state: state) } else { CompactStatus(state: state) }
  }
}

struct RoundStatus: View {
  let state: TransferActivityAttributes.ContentState

  var body: some View {
    let tint: Color = state.isPaused ? .secondary : state.isUploading ? .green : ArrowArtwork.layers[5].top.color
    let progress = state.isUploading ? 1 : min(max(state.progress ?? 0, 0), 1)
    ZStack {
      Circle().inset(by: 1.5).stroke(tint.opacity(0.28), lineWidth: 3)
      Circle().inset(by: 1.5).trim(from: 0, to: progress).stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
      Image(systemName: state.isPaused ? "pause.fill" : state.isUploading ? "arrow.up" : "arrow.down").font(.system(size: 10, weight: .bold)).foregroundStyle(tint)
    }
    .frame(width: 24, height: 24)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(state.isPaused ? "Paused" : state.isUploading ? "Uploading" : "Downloading")
    .accessibilityValue(state.isUploading ? "" : state.progress.map { Format.percent($0) } ?? "")
  }
}

private struct PauseButton: View {
  let isPaused: Bool
  var size: CGFloat = 44

  var body: some View {
    Group {
      if isPaused {
        Button(intent: ResumeAllFromActivityIntent()) { label("Resume All", "play.fill") }
      } else {
        Button(intent: PauseAllFromActivityIntent()) { label("Pause All", "pause.fill") }
      }
    }
    .buttonStyle(.plain)
  }

  private func label(_ title: LocalizedStringKey, _ symbol: String) -> some View {
    Label(title, systemImage: symbol)
      .labelStyle(.iconOnly)
      .font(.system(size: size * 0.4, weight: .semibold))
      .frame(width: size, height: size)
      .background(.white.opacity(0.18), in: .circle)
      .contentTransition(.symbolEffect(.replace))
  }
}

struct LockScreenActivity: View {
  let state: TransferActivityAttributes.ContentState
  let isStale: Bool
  @Environment(\.activityFamily) private var family

  var body: some View {
    if family == .small {
      // The Watch and CarPlay.
      HStack(spacing: 8) {
        FillingAppIcon(progress: state.progress, size: 34)
        VStack(alignment: .leading, spacing: 2) {
          Text(state.title).font(.headline).lineLimit(1)
          Text(ActivityWords.subtitle(state, isStale: isStale)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(12)
    } else {
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 12) {
          FillingAppIcon(progress: state.progress, size: 48)
          VStack(alignment: .leading, spacing: 2) {
            Text(state.title).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(ActivityWords.subtitle(state, isStale: isStale)).font(.subheadline).foregroundStyle(.white.opacity(0.65)).monospacedDigit().lineLimit(1)
          }
          Spacer(minLength: 0)
          PauseButton(isPaused: state.isPaused)
        }
        ActivityBody(state: state)
      }
      .foregroundStyle(.white)
      .padding(16)
    }
  }
}

/// Rows for several transfers, or a wide line and the speeds for one.
private struct ActivityBody: View {
  let state: TransferActivityAttributes.ContentState
  /// The Dynamic Island has room for two, the Lock Screen for three.
  var most = 3

  var body: some View {
    if state.count > 1 {
      VStack(spacing: 8) {
        ForEach(state.items.indices.prefix(most), id: \.self) { row(state.items[$0]) }
      }
    } else {
      VStack(spacing: 8) {
        LevelLine(value: state.progress ?? 0, isUpload: state.isUploading)
        HStack(spacing: 12) {
          speed("arrow.down", state.downloadRate)
          speed("arrow.up", state.uploadRate)
          Spacer(minLength: 0)
          if let progress = state.progress, !state.isUploading { Text(Format.percent(progress)).contentTransition(.numericText()) }
        }
        .font(.subheadline.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.8))
      }
    }
  }

  private func row(_ item: TransferActivityAttributes.ContentState.Item) -> some View {
    HStack(spacing: 8) {
      FillingAppIcon(progress: item.progress, size: 20).accessibilityHidden(true)
      Text(item.name).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 4)
      speed(item.isUpload ? "arrow.up" : "arrow.down", item.rate).foregroundStyle(.white.opacity(0.65))
      // An upload has no end that a percentage could lead to. Its place stays free, so that the speeds are below each other.
      Text(item.isUpload ? "" : item.progress.map { Format.percent($0) } ?? "—").frame(minWidth: 38, alignment: .trailing)
    }
    .font(.footnote.weight(.medium))
    .monospacedDigit()
    .accessibilityElement(children: .combine)
  }

  private func speed(_ symbol: String, _ rate: Double) -> some View {
    HStack(spacing: 4) {
      Image(systemName: symbol).font(.caption2.weight(.bold))
      Text(Format.rate(rate, idle: Format.zeroRate)).contentTransition(.numericText())
    }
    .lineLimit(1)
  }
}

/// A line in the arrow's colours.
private struct LevelLine: View {
  let value: Double
  let isUpload: Bool

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.16))
        Capsule()
          .fill(
            isUpload
              ? AnyShapeStyle(Color.green.gradient)
              : AnyShapeStyle(LinearGradient(colors: ArrowArtwork.layers.map(\.top.color), startPoint: .leading, endPoint: .trailing))
          )
          .frame(width: max(geometry.size.width * min(max(value, 0), 1), 8))
      }
    }
    .frame(height: 8)
    .accessibilityHidden(true)
  }
}

private enum ActivityWords {
  static func subtitle(_ state: TransferActivityAttributes.ContentState, isStale: Bool) -> String {
    if state.isPaused { return String(localized: "Paused") }
    if isStale { return String(localized: "Open Swirl to update") }
    var parts: [String] = []
    if let progress = state.progress, state.count > 1, !state.isUploading { parts.append(Format.percent(progress)) }
    if state.isUploading {
      parts.append(String(localized: "Uploading"))
    } else if state.progress == nil {
      parts.append(String(localized: "Preparing…"))
    } else if state.progress == 1 {
      parts.append(String(localized: "Done"))
    } else if let eta = state.eta {
      parts.append(String(localized: "\(Format.eta(eta)) remaining"))
    } else {
      parts.append(String(localized: "Downloading"))
    }
    return parts.joined(separator: " · ")
  }
}
#endif
