#if WIDGETS || DEBUG || os(macOS)  // The iPhone app draws them in its developer's gallery.
import SwiftUI
import WidgetKit

/// How fast things are arriving and leaving, and nothing else. Of this device, or of a paired server (ServerIntents.swift).
struct SpeedsWidget: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(kind: "SpeedsWidget", intent: TransfersSourceIntent.self, provider: TransfersProvider()) { entry in
      Group {
        if entry.isGone { GoneServerView() } else { SpeedsView(state: entry.state) }
      }
      .environment(\.widgetPlace, entry.place)
      .modifier(SmallWidgetGround(place: entry.place))
    }
    .configurationDisplayName("Speeds")
    .description("Download and upload, large enough to read from afar.")
    .supportedFamilies([.systemSmall])
  }
}

/// How long until everything has arrived.
struct RemainingWidget: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(kind: "RemainingWidget", intent: TransfersSourceIntent.self, provider: TransfersProvider()) { entry in
      Group {
        if entry.isGone { GoneServerView() } else { RemainingView(state: entry.state) }
      }
      .environment(\.widgetPlace, entry.place)
      .modifier(SmallWidgetGround(place: entry.place))
    }
    .configurationDisplayName("Time Remaining")
    .description("When your downloads will be done.")
    .supportedFamilies([.systemSmall])
  }
}

/// What's behind a small widget, and what it opens: on the Mac the same as its other widgets, on a phone the overview.
private struct SmallWidgetGround: ViewModifier {
  let place: WidgetPlace

  func body(content: Content) -> some View {
    #if os(macOS)
    content.containerBackground(.background, for: .widget).widgetURL(place.url("swirl://open"))
    #else
    content.containerBackground(for: .widget) { WidgetGround() }.widgetURL(place.url("swirl://overview"))
    #endif
  }
}

/// The colours of a small widget: Swirl's own on the Home Screen, and in StandBy, where it has no background, warm and dim ones for the night.
private struct Paint {
  let isStandBy: Bool
  let isDark: Bool

  #if os(macOS)
  // A Mac has no StandBy. On its desktop, the system draws a widget without its background in one colour by itself.
  var down: Color { .accentColor }
  var up: Color { .green }
  var words: AnyShapeStyle { AnyShapeStyle(.primary) }
  #else
  var down: Color { isStandBy ? Night.glow : .accentColor }
  var up: Color { isStandBy ? Night.glow.opacity(0.7) : .green }
  var words: AnyShapeStyle { isStandBy ? AnyShapeStyle(Night.words) : AnyShapeStyle(.primary) }
  #endif
  var opacity: Double {
    #if os(macOS)
    1
    #else
    isStandBy ? (isDark ? 0.6 : 0.9) : 1
    #endif
  }
}

struct SpeedsView: View {
  let state: SharedTransferState?
  /// For the gallery in the app.
  var showsStandBy: Bool?
  @Environment(\.showsWidgetContainerBackground) private var hasGround
  @Environment(\.isLuminanceReduced) private var isDark

  var body: some View {
    let paint = Paint(isStandBy: showsStandBy ?? !hasGround, isDark: isDark)
    VStack(alignment: .leading, spacing: 0) {
      speed("arrow.down", "Download", state?.downloadRate ?? 0, paint.down)
      Spacer(minLength: 0)
      Capsule().fill(.quaternary).frame(height: 1)
      Spacer(minLength: 0)
      speed("arrow.up", "Upload", state?.uploadRate ?? 0, paint.up)
      PlaceLine(state: state).padding(.top, 4)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .foregroundStyle(paint.words)
    .opacity(paint.opacity)
  }

  private func speed(_ symbol: String, _ title: LocalizedStringKey, _ rate: Double, _ tint: Color) -> some View {
    let parts = Format.rate(rate, idle: Format.zeroRate).split(separator: " ", maxSplits: 1).map(String.init)
    return HStack(alignment: .center, spacing: 8) {
      Image(systemName: symbol).font(.system(size: 22, weight: .heavy)).foregroundStyle(tint).widgetAccentable().frame(width: 26)
      VStack(alignment: .leading, spacing: -2) {
        Text(parts.first ?? "0").font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
        Text(parts.count > 1 ? parts[1] : "").font(.footnote.weight(.semibold)).opacity(0.6)
      }
      .lineLimit(1)
      .minimumScaleFactor(0.6)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
    .accessibilityValue(Format.rate(rate, idle: Format.zeroRate))
  }
}

struct RemainingView: View {
  let state: SharedTransferState?
  /// For the gallery in the app.
  var showsStandBy: Bool?
  @Environment(\.showsWidgetContainerBackground) private var hasGround
  @Environment(\.isLuminanceReduced) private var isDark
  @Environment(\.widgetPlace) private var place

  var body: some View {
    let paint = Paint(isStandBy: showsStandBy ?? !hasGround, isDark: isDark)
    let isRunning = state?.appIsRunning == true
    let moving = (state?.transfers ?? []).filter { isRunning && !$0.isComplete && !$0.isPaused && $0.eta != nil }
    let last = moving.max { ($0.eta ?? 0) < ($1.eta ?? 0) }, progress = min(max(state?.overallProgress ?? 0, 0), 1)
    // What was reached before iOS put the app to sleep. A server goes on by itself meanwhile: what's known of it is only old.
    let isOld = !isRunning && state?.overallProgress != nil
    let isAsleep = isOld && place.server == nil
    let title = last?.eta.map { Format.eta($0) } ?? (isOld ? Format.percent(progress) : "—")
    let detail = last?.name ?? (isAsleep ? String(localized: "Paused") : isOld ? "" : String(localized: "Nothing downloading"))
    VStack(spacing: 2) {
      ring(paint, last: last, progress: progress, title: title, detail: detail, isAsleep: isAsleep, isOld: isOld)
      PlaceLine(state: state)
    }
  }

  private func ring(
    _ paint: Paint, last: SharedTransferState.Transfer?, progress: Double, title: String, detail: String, isAsleep: Bool, isOld: Bool
  ) -> some View {
    ZStack {
      Circle().inset(by: 5).stroke(paint.down.opacity(0.2), lineWidth: 9)
      Circle().inset(by: 5).trim(from: 0, to: progress).stroke(paint.down, style: StrokeStyle(lineWidth: 9, lineCap: .round)).rotationEffect(.degrees(-90)).widgetAccentable()
      VStack(spacing: 1) {
        Image(systemName: last != nil ? "arrow.down" : isAsleep ? "pause.fill" : isOld ? "clock" : "checkmark").font(.system(size: 15, weight: .heavy)).foregroundStyle(paint.down).widgetAccentable()
        Text(title)
          .font(.system(size: 25, weight: .bold, design: .rounded)).monospacedDigit().multilineTextAlignment(.center).contentTransition(.numericText())
        Text(detail).font(.caption2.weight(.medium)).opacity(0.6).multilineTextAlignment(.center)
      }
      .lineLimit(1)
      .minimumScaleFactor(0.6)
      .padding(.horizontal, 18)
    }
    .aspectRatio(1, contentMode: .fit)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .foregroundStyle(paint.words)
    .opacity(paint.opacity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Time Remaining")
    .accessibilityValue(last == nil && !detail.isEmpty ? detail : title)
  }
}
#endif
