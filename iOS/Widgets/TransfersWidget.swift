#if WIDGETS || DEBUG  // The app draws them in its developer's gallery.
import AppIntents
import SwiftUI
import WidgetKit

struct TransfersEntry: TimelineEntry {
  var date: Date
  var state: SharedTransferState?
  /// While something is on its way, a stack of widgets brings this one to the front, in StandBy as well.
  var relevance: TimelineEntryRelevance?
  /// This device, or the paired server it shows (ServerIntents.swift).
  var place = WidgetPlace()
  /// The server it was set to show isn't paired any more.
  var isGone = false
}

/// Reads the summary that the app shares: this device's, or a paired server's as the app last knew it. Widgets never run the
/// torrent engine, and never connect to a server.
struct TransfersProvider: AppIntentTimelineProvider {
  func placeholder(in context: Context) -> TransfersEntry { TransfersEntry(date: .now, state: .preview) }

  func snapshot(for configuration: TransfersSourceIntent, in context: Context) async -> TransfersEntry {
    let source = WidgetSource(configuration.source)
    let state = SharedTransferState.snapshot(of: source.state?.current(), isPreview: context.isPreview)
    return TransfersEntry(date: .now, state: state, place: source.place, isGone: source.isGone && !context.isPreview)
  }

  func timeline(for configuration: TransfersSourceIntent, in context: Context) async -> Timeline<TransfersEntry> {
    let source = WidgetSource(configuration.source)
    let states = source.state?.timeline() ?? []
    let state = states.first?.state
    // The app reloads timelines when transfers change; this is only for when it can't.
    let isActive = state.map { $0.appIsRunning && ($0.activeCount > 0 || $0.downloadRate >= 1) } ?? false
    let relevance = TimelineEntryRelevance(score: isActive ? 100 : 0, duration: isActive ? 10 * 60 : 0)
    let entries = states.map { TransfersEntry(date: $0.date, state: $0.state, relevance: relevance, place: source.place) }
    let empty = TransfersEntry(date: .now, place: source.place, isGone: source.isGone)
    return Timeline(entries: entries.isEmpty ? [empty] : entries, policy: .after(.now + (isActive ? 10 * 60 : 30 * 60)))
  }
}

struct TransfersWidget: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(kind: "TransfersWidget", intent: TransfersSourceIntent.self, provider: TransfersProvider()) { entry in
      TransfersWidgetView(entry: entry)
        .environment(\.widgetPlace, entry.place)
        .containerBackground(for: .widget) { WidgetGround() }
        .widgetURL(entry.place.url("swirl://open"))
    }
    .configurationDisplayName("Transfers")
    .description("Speeds, progress and quick controls for Swirl.")
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .accessoryRectangular] + WidgetFamily.tall)
  }
}

/// For the Lock Screen, where there's only room for one thing.
struct SpeedWidget: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(kind: "SpeedWidget", intent: TransfersSourceIntent.self, provider: TransfersProvider()) { entry in
      AccessoryView(state: entry.state)
        .environment(\.widgetPlace, entry.place)
        .containerBackground(.clear, for: .widget)
        .widgetURL(entry.place.url("swirl://overview"))
    }
    .configurationDisplayName("Progress")
    .description("How far everything is, at a glance.")
    .supportedFamilies([.accessoryCircular, .accessoryInline])
  }
}

struct WidgetGround: View {
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let isDark = colorScheme == .dark
    LinearGradient(
      colors: isDark
        ? [Color(red: 0.13, green: 0.13, blue: 0.16), Color(red: 0.06, green: 0.06, blue: 0.075)] : [.white, Color(red: 0.93, green: 0.945, blue: 0.97)],
      startPoint: .top, endPoint: .bottom)
  }
}

extension WidgetFamily {
  /// Half of an iPhone Duo's inner display in StandBy.
  static var tall: [WidgetFamily] { if #available(iOS 27, *) { [.systemExtraLargePortrait] } else { [] } }
  var isTall: Bool { Self.tall.contains(self) }
}

struct TransfersWidgetView: View {
  @Environment(\.widgetFamily) private var ownFamily
  let entry: TransfersEntry
  /// For the developer's gallery, which draws every size inside the app.
  var shownFamily: WidgetFamily?
  private var family: WidgetFamily { shownFamily ?? ownFamily }
  /// Without one it's in StandBy, directly on the black display.
  @Environment(\.showsWidgetContainerBackground) private var hasGround

  var body: some View {
    let isInStandBy = !hasGround && shownFamily == nil && family != .accessoryRectangular
    if entry.isGone, family != .accessoryRectangular {
      GoneServerView()
    } else if let state = entry.state, isInStandBy {
      StandByWidget(state: state, family: family)
    } else if let state = entry.state {
      switch family {
      case .systemSmall: SmallView(state: state)
      case .systemMedium: MediumView(state: state)
      case .systemExtraLarge: ExtraLargeView(state: state)
      case .accessoryRectangular: AccessoryView(state: state, shownFamily: family)
      default: LargeView(state: state, most: family.isTall ? 10 : 5)
      }
    } else if family == .accessoryRectangular {
      AccessoryView(state: nil, shownFamily: family)
    } else {
      VStack(spacing: 8) {
        LayeredArrow(size: 48).widgetAccentable()
        Text("Open Swirl to see your transfers.").font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

// MARK: - Pieces

private struct Speed: View {
  let isUpload: Bool
  let rate: Double
  var font: Font = .title3

  var body: some View {
    HStack(spacing: 4) {
      Image(systemName: isUpload ? "arrow.up" : "arrow.down")
        .font(.caption.weight(.heavy))
        .foregroundStyle(isUpload ? Color.green : .accentColor)
        .widgetAccentable()
      Text(Format.rate(rate, idle: Format.zeroRate))
        .font(font.weight(.bold))
        .monospacedDigit()
        .minimumScaleFactor(0.6)
        .lineLimit(1)
        .contentTransition(.numericText())
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(isUpload ? "Upload speed" : "Download speed")
    .accessibilityValue(Format.rate(rate, idle: Format.zeroRate))
  }
}

/// The filling icon in full colour, and only its arrow where the system colours widgets itself.
private struct Mark: View {
  let progress: Double?
  let size: CGFloat
  @Environment(\.widgetRenderingMode) private var mode

  var body: some View {
    if mode == .fullColor {
      FillingAppIcon(progress: progress, size: size)
    } else {
      ZStack {
        LayeredArrow(size: size * 0.9).opacity(0.3)
        LayeredArrow(size: size * 0.9, level: progress.map { max(CGFloat($0), 0.1) } ?? 1).widgetAccentable()
      }
      .frame(width: size, height: size)
    }
  }
}

private struct Line: View {
  let value: Double
  let isPaused: Bool
  var isUpload = false

  var body: some View {
    GeometryReader { geometry in
      ZStack(alignment: .leading) {
        Capsule().fill(.quaternary)
        Capsule()
          .fill(isPaused ? AnyShapeStyle(.secondary) : AnyShapeStyle(isUpload ? Color.green : .accentColor))
          .frame(width: max(geometry.size.width * min(max(value, 0), 1), value > 0 ? 6 : 0))
          .widgetAccentable()
      }
    }
    .frame(height: 5)
    .accessibilityHidden(true)
  }
}

private struct RoundButton<Action: AppIntent>: View {
  let title: LocalizedStringKey
  let symbol: String
  var size: CGFloat = 32
  var isOn = false
  let action: Action

  var body: some View {
    Button(intent: action) {
      Image(systemName: symbol)
        .font(.system(size: size * 0.42, weight: .bold))
        .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
        .frame(width: size, height: size)
        .background(isOn ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tint.opacity(0.16)), in: .circle)
        .contentTransition(.symbolEffect(.replace))
        // It can be touched up to halfway to its neighbour, without taking more room.
        .padding(4)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .padding(-4)
    .widgetAccentable()
    .accessibilityLabel(title)
    .accessibilityAddTraits(isOn ? .isSelected : [])
  }
}

private struct Row: View {
  let transfer: SharedTransferState.Transfer
  /// Beside the speeds there's only room for the name and one number.
  var isNarrow = false
  @Environment(\.widgetPlace) private var place

  var body: some View {
    HStack(spacing: 8) {
      Link(destination: transfer.link(on: place.server?.id)) {
        VStack(alignment: .leading, spacing: 4) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(transfer.name).font(.footnote.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
            Spacer(minLength: 2)
            Text(detail).font(.caption2.weight(.medium)).monospacedDigit().foregroundStyle(Color.secondary).lineLimit(1).fixedSize()
          }
          Line(value: transfer.progress, isPaused: transfer.isPaused, isUpload: transfer.isComplete)
        }
      }
      // A device that may only look at a server gets nothing that would change it.
      if !transfer.isComplete, place.mayControl {
        if transfer.isPaused {
          RoundButton(title: "Resume \(transfer.name)", symbol: "play.fill", size: 28, action: ResumeTransferIntent(transferID: transfer.id, source: place.entity))
        } else {
          RoundButton(title: "Pause \(transfer.name)", symbol: "pause.fill", size: 28, action: PauseTransferIntent(transferID: transfer.id, source: place.entity))
        }
      }
    }
  }

  private var detail: String {
    if transfer.isPaused { return String(localized: "Paused") }
    if transfer.isComplete { return transfer.uploadRate >= 1 ? "↑ \(Format.rate(transfer.uploadRate))" : String(localized: "Done") }
    if transfer.activity == "converting" { return String(localized: "Converting…") }
    // Nothing is known about it yet.
    if transfer.activity == "fetchingMetadata" || transfer.activity == "waiting" { return "—" }
    if let eta = transfer.eta, !isNarrow { return "\(Format.percent(transfer.progress)) · \(Format.eta(eta))" }
    return Format.percent(transfer.progress)
  }
}

private struct AllButtons: View {
  let state: SharedTransferState
  var size: CGFloat = 34
  @Environment(\.widgetPlace) private var place

  var body: some View {
    HStack(spacing: 8) {
      if place.mayControl {
        RoundButton(title: "Pause All", symbol: "pause.fill", size: size, action: PauseAllTransfersIntent(source: place.entity))
        RoundButton(title: "Resume All", symbol: "play.fill", size: size, action: ResumeAllTransfersIntent(source: place.entity))
      }
      // A server's speed limits are its settings.
      if place.mayManage {
        RoundButton(
          title: "Alternative Speeds", symbol: state.alternativeSpeeds ? "tortoise.fill" : "tortoise", size: size, isOn: state.alternativeSpeeds,
          action: SetAlternativeSpeedsIntent(value: !state.alternativeSpeeds, source: place.entity))
      }
    }
  }
}

// MARK: - StandBy

/// Only what matters, as large as it gets, and in warm, dim colours for a room where someone sleeps. See `StandByActivity`.
struct StandByWidget: View {
  let state: SharedTransferState
  let family: WidgetFamily
  @Environment(\.isLuminanceReduced) private var isDark
  @Environment(\.widgetPlace) private var place

  /// iOS puts the app to sleep after a while. What it had reached by then stays, and a touch of the button goes on with it. A server
  /// goes on by itself meanwhile, so what's known of it is only old, which `PlaceLine` says.
  private var isPaused: Bool {
    (!state.appIsRunning && !isIdle && place.server == nil) || (state.downloadingCount == 0 && state.downloadRate < 1 && state.uploadRate < 1 && state.pausedCount > 0)
  }
  private var isIdle: Bool { state.overallProgress == nil && state.downloadRate < 1 && state.uploadRate < 1 && state.pausedCount == 0 }
  private var headline: String { state.overallProgress.map { Format.percent($0) } ?? Format.rate(state.downloadRate, idle: Format.zeroRate) }
  private var remaining: String? {
    if isIdle { return nil }
    if isPaused { return String(localized: "Paused") }
    return state.transfers.filter { !$0.isComplete && !$0.isPaused }.compactMap(\.eta).max().map { String(localized: "\(Format.eta($0)) remaining") }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Group {
        switch family {
        case .systemSmall: small
        case .systemMedium: medium
        default: if family.isTall { tall } else { large }
        }
      }
      PlaceLine(state: state)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .foregroundStyle(Night.words)
    .tint(Night.glow)
    .opacity(isDark ? 0.6 : 0.9)
  }

  private var small: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top) {
        arrow(60)
        Spacer(minLength: 0)
        button(40)
      }
      Spacer(minLength: 0)
      number(50)
      if isPaused { Text("Paused").font(.headline).opacity(0.6) } else if !isIdle { speed("arrow.down", state.downloadRate).font(.headline) }
    }
  }

  private var medium: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 16) {
        arrow(76)
        VStack(alignment: .leading, spacing: 0) {
          number(50)
          if let remaining { Text(remaining).font(.headline).opacity(0.6).lineLimit(1).minimumScaleFactor(0.7) }
        }
        Spacer(minLength: 0)
        button(48)
      }
      if !isIdle { bar(10) }
    }
  }

  private var large: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top) {
        arrow(112)
        Spacer(minLength: 0)
        button(56)
      }
      Spacer(minLength: 8)
      number(92)
      if let remaining { Text(remaining).font(.title2.weight(.medium)).opacity(0.6).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7) }
      if !isIdle { bar(14).padding(.vertical, 16) }
      if !isPaused, !isIdle { speeds }
    }
  }

  private var tall: some View {
    let transfers = state.transfers.filter { !$0.isComplete && !$0.isPaused }
    return VStack(alignment: .leading, spacing: 0) {
      // iOS puts the Live Activity's symbol into the upper corner, over the widget.
      arrow(104)
      Spacer(minLength: 8)
      HStack(spacing: 12) {
        number(100)
        Spacer(minLength: 0)
        button(60)
      }
      if let remaining { Text(remaining).font(.title2.weight(.medium)).opacity(0.6).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7) }
      if !isIdle { bar(14).padding(.vertical, 16) }
      if !isPaused, !isIdle { speeds }
      if !transfers.isEmpty {
        Spacer(minLength: 20)
        ViewThatFits(in: .vertical) {
          rows(transfers.prefix(4))
          rows(transfers.prefix(3))
          rows(transfers.prefix(2))
          rows(transfers.prefix(1))
        }
      }
    }
  }

  private func rows(_ transfers: ArraySlice<SharedTransferState.Transfer>) -> some View {
    VStack(spacing: 14) {
      ForEach(transfers) { transfer in
        Link(destination: transfer.link(on: place.server?.id)) {
          VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
              Text(transfer.name).lineLimit(1)
              Spacer(minLength: 0)
              Text(transfer.activity == "fetchingMetadata" ? "—" : Format.percent(transfer.progress)).monospacedDigit().opacity(0.6)
            }
            .font(.subheadline.weight(.semibold))
            bar(4, transfer.progress)
          }
        }
      }
    }
  }

  private func arrow(_ size: CGFloat) -> some View {
    ZStack {
      LayeredArrow(size: size).opacity(0.25)
      LayeredArrow(size: size, level: state.overallProgress.map { max(CGFloat($0), 0.08) } ?? 1).widgetAccentable()
    }
    .modifier(Night.Glow())
    .frame(width: size * 0.9, height: size)
    .accessibilityHidden(true)
  }

  @ViewBuilder private func number(_ size: CGFloat) -> some View {
    if isIdle {
      Text("Nothing downloading").font(.system(size: size * 0.42, weight: .semibold, design: .rounded)).opacity(0.7).lineLimit(2).minimumScaleFactor(0.6)
    } else {
      percentage(size)
    }
  }

  private func percentage(_ size: CGFloat) -> some View {
    Text(headline).font(.system(size: size, weight: .bold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.5).contentTransition(.numericText())
  }

  private func bar(_ height: CGFloat, _ value: Double? = nil) -> some View {
    GeometryReader { place in
      ZStack(alignment: .leading) {
        Capsule().fill(Night.words.opacity(0.16))
        Capsule().fill(Night.glow).frame(width: max(place.size.width * min(max(value ?? state.overallProgress ?? 0, 0), 1), height)).widgetAccentable()
      }
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }

  private var speeds: some View {
    HStack(spacing: 20) {
      speed("arrow.down", state.downloadRate)
      speed("arrow.up", state.uploadRate)
    }
    .font(.title3.weight(.semibold))
  }

  private func speed(_ symbol: String, _ rate: Double) -> some View {
    HStack(spacing: 5) {
      Image(systemName: symbol).fontWeight(.heavy).foregroundStyle(Night.glow).widgetAccentable()
      Text(Format.rate(rate, idle: Format.zeroRate)).monospacedDigit().contentTransition(.numericText())
    }
    .lineLimit(1)
    .minimumScaleFactor(0.7)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(symbol == "arrow.up" ? "Upload speed" : "Download speed")
    .accessibilityValue(Format.rate(rate, idle: Format.zeroRate))
  }

  @ViewBuilder private func button(_ size: CGFloat) -> some View {
    if isIdle || !place.mayControl {
      EmptyView()
    } else if isPaused {
      RoundButton(title: "Resume All", symbol: "play.fill", size: size, action: ResumeAllTransfersIntent(source: place.entity))
    } else {
      RoundButton(title: "Pause All", symbol: "pause.fill", size: size, action: PauseAllTransfersIntent(source: place.entity))
    }
  }
}

// MARK: - Sizes

private struct SmallView: View {
  let state: SharedTransferState
  @Environment(\.widgetPlace) private var place

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(alignment: .top) {
        Mark(progress: state.overallProgress, size: 44)
        Spacer(minLength: 0)
        // A video that's being downloaded isn't in the count.
        if !place.mayControl {
          EmptyView()
        } else if state.downloadingCount > 0 || state.downloadRate >= 1 || state.pausedCount == 0 {
          RoundButton(title: "Pause All", symbol: "pause.fill", action: PauseAllTransfersIntent(source: place.entity))
        } else {
          RoundButton(title: "Resume All", symbol: "play.fill", action: ResumeAllTransfersIntent(source: place.entity))
        }
      }
      Spacer(minLength: 4)
      if let progress = state.overallProgress, state.appIsRunning {
        Text(Format.percent(progress)).font(.title.weight(.bold)).fontDesign(.rounded).monospacedDigit().contentTransition(.numericText())
        Speed(isUpload: false, rate: state.downloadRate, font: .footnote)
        Speed(isUpload: true, rate: state.uploadRate, font: .footnote)
      } else {
        Speed(isUpload: false, rate: state.downloadRate)
        Speed(isUpload: true, rate: state.uploadRate, font: .subheadline)
        if place.server == nil {
          Text("\(state.activeCount) active · \(state.completedCount) done").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
        }
      }
      PlaceLine(state: state).padding(.top, 2)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
  }
}

private struct MediumView: View {
  let state: SharedTransferState

  var body: some View {
    let transfers = state.transfers.filter { !$0.isComplete }.prefix(3)
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Mark(progress: state.overallProgress, size: 40)
        Spacer(minLength: 0)
        Speed(isUpload: false, rate: state.downloadRate, font: .headline)
        Speed(isUpload: true, rate: state.uploadRate, font: .subheadline)
        PlaceLine(state: state)
      }
      .fixedSize(horizontal: true, vertical: false)
      VStack(alignment: .leading, spacing: 0) {
        if transfers.isEmpty {
          Text("Nothing downloading").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          // Three rows share the whole height.
          ForEach(transfers) { Row(transfer: $0, isNarrow: true).frame(maxHeight: .infinity) }
        }
      }
    }
  }
}

private struct LargeView: View {
  let state: SharedTransferState
  /// As many transfers as there's room for.
  let most: Int

  var body: some View {
    let transfers = state.transfers.filter { !$0.isComplete || $0.uploadRate >= 1 }
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Mark(progress: state.overallProgress, size: 46)
        VStack(alignment: .leading, spacing: 2) {
          Speed(isUpload: false, rate: state.downloadRate, font: .headline)
          Speed(isUpload: true, rate: state.uploadRate, font: .subheadline)
          PlaceLine(state: state)
        }
        Spacer(minLength: 0)
        AllButtons(state: state)
      }
      HStack {
        Count(title: "Downloading", value: state.downloadingCount)
        Count(title: "Seeding", value: state.seedingCount)
        Count(title: "Queued", value: state.queuedCount)
        Count(title: "Paused", value: state.pausedCount)
      }
      // As much as fits: finished transfers give way first, then the last of the active ones. What fits shares
      // the height, so nothing stays empty below it.
      ViewThatFits(in: .vertical) {
        if most > 5 {
          list(transfers.prefix(most), completed: 3)
          list(transfers.prefix(8), completed: 3)
        }
        list(transfers.prefix(5), completed: 3)
        list(transfers.prefix(5), completed: 2)
        list(transfers.prefix(5), completed: 1)
        list(transfers.prefix(5), completed: 0)
        list(transfers.prefix(4), completed: 0)
        list(transfers.prefix(3), completed: 0)
      }
      .frame(maxHeight: .infinity, alignment: .top)
    }
  }

  private func list(_ transfers: ArraySlice<SharedTransferState.Transfer>, completed: Int) -> some View {
    let finished = state.finished(besides: transfers)
    return VStack(alignment: .leading, spacing: 0) {
      if transfers.isEmpty {
        Text("No active transfers").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ForEach(transfers) { Row(transfer: $0).frame(minHeight: 36, maxHeight: .infinity) }
      }
      if completed > 0, !finished.isEmpty { Completed(transfers: finished.prefix(completed)).padding(.top, 8) }
    }
  }
}

private struct ExtraLargeView: View {
  let state: SharedTransferState

  var body: some View {
    let transfers = state.transfers.filter { !$0.isComplete || $0.uploadRate >= 1 }, finished = state.finished(besides: transfers)
    HStack(alignment: .top, spacing: 24) {
      VStack(alignment: .leading, spacing: 12) {
        Mark(progress: state.overallProgress, size: 92)
        if let progress = state.overallProgress {
          Text(Format.percent(progress)).font(.system(size: 48, weight: .bold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
        }
        Speed(isUpload: false, rate: state.downloadRate)
        Speed(isUpload: true, rate: state.uploadRate)
        PlaceLine(state: state)
        Spacer(minLength: 0)
        AllButtons(state: state, size: 44)
      }
      .frame(width: 210, alignment: .leading)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Count(title: "Downloading", value: state.downloadingCount)
          Count(title: "Seeding", value: state.seedingCount)
          Count(title: "Queued", value: state.queuedCount)
          Count(title: "Paused", value: state.pausedCount)
        }
        VStack(alignment: .leading, spacing: 0) {
          if transfers.isEmpty {
            Text("No active transfers").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
          } else {
            // The rows share the whole height.
            ForEach(transfers.prefix(6)) { Row(transfer: $0).frame(maxHeight: .infinity) }
          }
          if transfers.count < 5, !finished.isEmpty { Completed(transfers: finished.prefix(3)) }
        }
      }
    }
  }
}

extension SharedTransferState {
  /// What finished lately and isn't in the list above already, because it's being shared.
  fileprivate func finished(besides shown: some Sequence<Transfer>) -> [Transfer] {
    let ids = Set(shown.map(\.id))
    return recentlyCompleted.filter { !ids.contains($0.id) }
  }
}

private struct Completed: View {
  let transfers: ArraySlice<SharedTransferState.Transfer>

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Completed").font(.caption.weight(.bold)).foregroundStyle(.secondary)
      ForEach(transfers) { Label($0.name, systemImage: "checkmark.circle.fill").font(.footnote).lineLimit(1).foregroundStyle(.secondary) }
    }
  }
}

private struct Count: View {
  let title: LocalizedStringKey
  let value: Int

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(value.formatted()).font(.title3.weight(.bold)).monospacedDigit().contentTransition(.numericText())
      Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

// MARK: - Lock Screen

struct AccessoryView: View {
  let state: SharedTransferState?
  var shownFamily: WidgetFamily?
  @Environment(\.widgetFamily) private var ownFamily
  private var family: WidgetFamily { shownFamily ?? ownFamily }

  private var isMoving: Bool { (state?.downloadRate ?? 0) >= 1 || (state?.uploadRate ?? 0) >= 1 }

  var body: some View {
    switch family {
    case .accessoryInline: inline
    case .accessoryRectangular: rectangle
    default:
      Gauge(value: state?.overallProgress ?? 0) {
        Text(verbatim: "Swirl")
      } currentValueLabel: {
        LayeredArrow(size: 26, isPlain: true)
      }
      .gaugeStyle(.accessoryCircularCapacity)
      .widgetAccentable()
      .accessibilityLabel("Swirl transfer progress")
      .accessibilityValue(state?.overallProgress.map { Format.percent($0) } ?? "—")
    }
  }

  @ViewBuilder private var inline: some View {
    if let state, isMoving {
      let progress = state.overallProgress.map { Format.percent($0) + " · " } ?? ""
      Label(progress + "↓ " + Format.rate(state.downloadRate, idle: Format.zeroRate), systemImage: "arrow.down.circle.fill")
    } else {
      Label("\(state?.completedCount ?? 0) done", systemImage: "checkmark.circle.fill")
    }
  }

  private var rectangle: some View {
    let first = state?.transfers.first { !$0.isComplete }
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 4) {
        LayeredArrow(size: 15, isPlain: true).widgetAccentable()
        Text(verbatim: first?.name ?? "Swirl").font(.headline).lineLimit(1).widgetAccentable()
      }
      if let first {
        ProgressView(value: first.progress).progressViewStyle(.linear).widgetAccentable()
        HStack(spacing: 8) {
          // Its own speed, like the name above it and the time beside it.
          Text(verbatim: "↓ " + Format.rate(first.downloadRate, idle: Format.zeroRate))
          if let eta = first.eta { Text(verbatim: Format.eta(eta)).foregroundStyle(.secondary) }
        }
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
      } else {
        Text(state == nil ? "Open Swirl to see your transfers." : "Nothing downloading").font(.caption).foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

#Preview(as: .systemMedium) { TransfersWidget() } timeline: { TransfersEntry(date: .now, state: .preview) }
#endif
