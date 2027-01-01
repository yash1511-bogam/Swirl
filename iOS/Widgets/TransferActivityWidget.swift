#if WIDGETS || DEBUG  // The app draws them in its developer's gallery.
import ActivityKit
import SwiftUI
import WidgetKit

/// Transfers on the Lock Screen, in StandBy and in the Dynamic Island. The icon fills from bottom to top.
struct TransferActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: TransferActivityAttributes.self) { context in
      LockScreenActivity(state: context.state, isStale: context.isStale)
        .activitySystemActionForegroundColor(.white)
        .widgetURL(URL(string: "swirl://overview"))
    } dynamicIsland: { context in
      let state = context.state
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          FillingAppIcon(progress: state.progress, size: 46).padding(.leading, 4).padding(.top, 2)
        }
        DynamicIslandExpandedRegion(.trailing) {
          PauseButton(isPaused: state.isPaused, server: state.server, size: 46).padding(.trailing, 4).padding(.top, 2)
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
    // Medium says that there's a layout of its own for StandBy.
    .supplementalActivityFamilies([.small, .medium])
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
  /// The paired server it follows, where its buttons act.
  var server: TransferActivityAttributes.ContentState.Server?
  var size: CGFloat = 44
  var ground = 0.18

  var body: some View {
    // A server that only lets this device look, or that isn't followed any more, gets nothing that would change it.
    if let server, !server.mayControl || server.isLost {
      EmptyView()
    } else {
      Group {
        if isPaused {
          Button(intent: ResumeAllFromActivityIntent(server: server?.id)) { label("Resume All", "play.fill") }
        } else {
          Button(intent: PauseAllFromActivityIntent(server: server?.id)) { label("Pause All", "pause.fill") }
        }
      }
      .buttonStyle(.plain)
    }
  }

  private func label(_ title: LocalizedStringKey, _ symbol: String) -> some View {
    Label(title, systemImage: symbol)
      .labelStyle(.iconOnly)
      .font(.system(size: size * 0.4, weight: .semibold))
      .frame(width: size, height: size)
      .background(.white.opacity(ground), in: .circle)
      .contentTransition(.symbolEffect(.replace))
  }
}

struct LockScreenActivity: View {
  let state: TransferActivityAttributes.ContentState
  let isStale: Bool
  @Environment(\.activityFamily) private var family
  /// Opened in StandBy, where its background goes on to the edges of the display.
  @Environment(\.isActivityFullscreen) private var isFullscreen

  var body: some View {
    if family == .small {
      small.activityBackgroundTint(.black.opacity(0.55))
    } else if isFullscreen {
      // The system's own background goes on to the edges of the display, and it makes everything larger.
      StandByActivity(state: state, isStale: isStale)
    } else if UIDevice.current.userInterfaceIdiom == .pad {
      usual
    } else {
      // On a phone that folds, StandBy has it on one side of the fold, which doesn't count as full screen. There it's wider than on any
      // Lock Screen, where the widest phone has 412 points.
      ViewThatFits(in: .horizontal) {
        // It lies on a grey surface of the system's there, whatever its own colour is. So it has none, and no edges on that surface.
        StandByActivity(state: state, isStale: isStale).frame(minWidth: 430).activityBackgroundTint(.clear)
        usual
      }
    }
  }

  /// The Watch and CarPlay.
  private var small: some View {
    HStack(spacing: 8) {
      FillingAppIcon(progress: state.progress, size: 34)
      VStack(alignment: .leading, spacing: 2) {
        Text(state.title).font(.headline).lineLimit(1)
        Text(ActivityWords.subtitle(state, isStale: isStale)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .padding(12)
  }

  private var usual: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        FillingAppIcon(progress: state.progress, size: 48)
        VStack(alignment: .leading, spacing: 2) {
          Text(state.title).font(.headline).lineLimit(1).truncationMode(.middle)
          Text(ActivityWords.subtitle(state, isStale: isStale)).font(.subheadline).foregroundStyle(.white.opacity(0.65)).monospacedDigit().lineLimit(1)
        }
        Spacer(minLength: 0)
        PauseButton(isPaused: state.isPaused, server: state.server)
      }
      ActivityBody(state: state)
    }
    .foregroundStyle(.white)
    .padding(16)
    .activityBackgroundTint(.black.opacity(0.55))
  }
}

/// StandBy, read from across the room: how much is there, when the rest will be, and how fast it's arriving. No list, and no card around it.
/// It's often beside a bed. So everything is in dim, warm colours, without the blue and green that keep people awake, and nothing is as bright as
/// white. It gets darker still when the system lowers the display's brightness, and at night that draws all of it in red.
struct StandByActivity: View {
  let state: TransferActivityAttributes.ContentState
  let isStale: Bool
  @Environment(\.isLuminanceReduced) private var isDark

  private var bright: Color { Night.words.opacity(isDark ? 0.62 : 0.9) }
  private var quiet: Color { Night.words.opacity(isDark ? 0.38 : 0.55) }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack(spacing: 18) {
        ZStack {
          LayeredArrow(size: 86).opacity(0.22)
          LayeredArrow(size: 86, level: state.isUploading ? 1 : state.progress.map { max(CGFloat($0), 0.06) } ?? 0.06)
        }
        .frame(width: 78, height: 86)
        .modifier(Night.Glow())
        .opacity(isDark ? 0.55 : 0.9)
        .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 0) {
          Text(headline)
            .font(.system(size: 60, weight: .bold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .contentTransition(.numericText())
          Text(caption).font(.title3.weight(.medium)).foregroundStyle(quiet).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        }
        Spacer(minLength: 0)
        PauseButton(isPaused: state.isPaused, server: state.server, size: 60, ground: isDark ? 0.08 : 0.13)
      }
      LevelLine(value: state.isUploading ? 1 : state.progress ?? 0, isUpload: state.isUploading, height: 11, tint: Night.glow).opacity(isDark ? 0.55 : 0.9)
      HStack(spacing: 18) {
        speed("arrow.down", state.downloadRate)
        speed("arrow.up", state.uploadRate)
        Spacer(minLength: 0)
        Text(state.title).foregroundStyle(quiet).lineLimit(1).truncationMode(.middle)
      }
      .font(.headline)
      // The system rounds the corners off, by up to 59 points.
      .padding(.horizontal, 10)
    }
    .foregroundStyle(bright)
    .padding(.horizontal, 24)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity)
  }

  private var headline: String {
    if state.isUploading { return Format.rate(state.uploadRate, idle: Format.zeroRate) }
    return state.progress.map { Format.percent($0) } ?? Format.rate(state.downloadRate, idle: Format.zeroRate)
  }

  /// The percentage is above it already.
  private var caption: String {
    if !state.isPaused, !isStale, !state.isUploading, state.progress != nil, state.progress != 1, let eta = state.eta { return String(localized: "\(Format.eta(eta)) remaining") }
    return ActivityWords.subtitle(state, isStale: isStale)
  }

  private func speed(_ symbol: String, _ rate: Double) -> some View {
    HStack(spacing: 5) {
      Image(systemName: symbol).font(.subheadline.weight(.heavy)).foregroundStyle(Night.glow.opacity(isDark ? 0.55 : 0.9))
      Text(Format.rate(rate, idle: Format.zeroRate)).monospacedDigit().contentTransition(.numericText())
    }
    .lineLimit(1)
    .fixedSize()
  }
}

/// Colours for a dark room.
enum Night {
  /// Amber, like the system's own symbols in StandBy.
  static let glow = Color(red: 1, green: 0.68, blue: 0.26)
  static let words = Color(red: 1, green: 0.93, blue: 0.83)

  /// Pictures in shades of that one colour.
  struct Glow: ViewModifier {
    func body(content: Content) -> some View { content.saturation(0).brightness(0.12).colorMultiply(glow) }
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
  var height: CGFloat = 8
  /// Instead of the arrow's colours.
  var tint: Color?

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.16))
        Capsule()
          .fill(
            tint.map { AnyShapeStyle($0) } ?? (isUpload
              ? AnyShapeStyle(Color.green.gradient)
              : AnyShapeStyle(LinearGradient(colors: ArrowArtwork.layers.map(\.top.color), startPoint: .leading, endPoint: .trailing)))
          )
          .frame(width: max(geometry.size.width * min(max(value, 0), 1), 8))
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}

private enum ActivityWords {
  /// With the server's name while they're a server's transfers, and only that it isn't followed any more once the app can't.
  static func subtitle(_ state: TransferActivityAttributes.ContentState, isStale: Bool) -> String {
    guard let server = state.server else { return words(state, isStale: isStale) }
    if server.isLost { return String(localized: "Open Swirl to follow “\(server.name)” again") }
    return "\(server.name) · \(words(state, isStale: isStale))"
  }

  private static func words(_ state: TransferActivityAttributes.ContentState, isStale: Bool) -> String {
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
