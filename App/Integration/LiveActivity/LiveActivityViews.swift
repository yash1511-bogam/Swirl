import SwiftUI
import TorrentEngine

/// The Live Activity in the menu bar: a ring that fills up, and how much is there. With the pointer over it the arrow falls through the ring, and
/// the number rolls over to the time that's left. While its card is open, it shows an arrow that closes it again.
struct LiveActivityPill: View {
  let model: LiveActivityModel

  private var isLit: Bool { model.isPointedAt }

  var body: some View {
    HStack(spacing: 4.5) {
      TransferRing(progress: ring, kind: kind, size: 15, isMoving: model.isPointedAt && model.phase == .moving)
      ZStack {
        // Keeps its width when the number changes, so that nothing in the menu bar moves.
        Text(Format.percent(0.88)).hidden()
        Text(resting).hidden()
        Text(pointed).hidden()
        Text(isLit ? pointed : resting).contentTransition(.numericText(countsDown: isLit))
      }
      .font(.system(size: 12, weight: .semibold, design: .rounded))
      .monospacedDigit()
      .lineLimit(1)
      .fixedSize()
    }
    .padding(.leading, 4.5)
    .padding(.trailing, 7)
    .opacity(model.isOpen ? 0 : 1)
    .scaleEffect(model.isOpen ? 0.9 : 1)
    // In place of the ring and the number, in the same pill, so that nothing in the menu bar moves.
    .overlay {
      Image(systemName: "chevron.up")
        .font(.system(size: 10.5, weight: .bold))
        .opacity(model.isOpen ? 1 : 0)
        .scaleEffect(model.isOpen ? 1 : 0.6)
    }
    .frame(height: 24)
    // Dark whatever the menu bar looks like, so that the ring's colours and the number always stand out.
    .modifier(DarkGlass(shape: Capsule(), tone: Color(.sRGB, red: 4 / 255, green: 3 / 255, blue: 41 / 255)))
    .animation(.smooth(duration: 0.25), value: model.isOpen)
    .animation(.smooth(duration: 0.35), value: isLit)
    .animation(.smooth(duration: 0.5), value: resting)
    .accessibilityHidden(true)
  }

  private var kind: TransferRing.Kind {
    switch model.phase {
    case .paused: .paused
    case .done: .done
    case .moving: model.isUploading ? .upload : .download
    }
  }

  private var ring: Double? { model.phase == .moving && model.isUploading ? 1 : model.progress }

  private var resting: String {
    if model.isUploading { return Format.compactRate(model.uploadRate) }
    return model.progress.map { Format.percent($0) } ?? Format.compactRate(model.downloadRate)
  }

  /// The time in its largest unit, or the speed when that can't be said.
  private var pointed: String {
    guard model.phase == .moving else { return resting }
    if model.isUploading { return resting }
    guard let eta = model.eta, eta > 0, eta < 60 * 60 * 24 * 30 else { return Format.compactRate(model.downloadRate) }
    return Duration.seconds(eta.rounded(.up)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))
  }
}

/// Liquid Glass in one dark tone, in Light Mode too, as the system's own activities are. Just enough of what's behind it comes
/// through that it's glass, and it still looks black.
private struct DarkGlass<S: InsettableShape>: ViewModifier {
  let shape: S
  let tone: Color
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  func body(content: Content) -> some View {
    content
      .background { shape.fill(tone.opacity(reduceTransparency ? 1 : 0.88)) }
      .glassEffect(.regular, in: shape)
      // The glass has a light edge by itself, which gets the same tone as the rest.
      .overlay { shape.strokeBorder(tone, lineWidth: 1).allowsHitTesting(false) }
      .environment(\.colorScheme, .dark)
  }
}

/// How far a transfer is, as a ring in the colours of Swirl's arrow.
struct TransferRing: View {
  enum Kind { case download, upload, paused, done }

  /// Nil while the size is unknown.
  let progress: Double?
  let kind: Kind
  let size: CGFloat
  var isMoving = false

  private static let colors = ArrowArtwork.layers.map(\.top.color)

  var body: some View {
    let line = size * 0.15, shown = min(max(progress ?? 0, 0), 1)
    ZStack {
      Circle().inset(by: line / 2).stroke(.primary.opacity(0.18), lineWidth: line)
      Circle().inset(by: line / 2)
        .trim(from: 0, to: max(shown, progress == nil ? 0 : 0.03))
        .stroke(style, style: StrokeStyle(lineWidth: line, lineCap: .round))
        .rotationEffect(.degrees(-90))
      switch kind {
      case .download, .upload: FallingArrow(isUp: kind == .upload, size: size, isMoving: isMoving)
      case .paused: Image(systemName: "pause.fill").font(.system(size: size * 0.42, weight: .bold))
      case .done: Image(systemName: "checkmark").font(.system(size: size * 0.46, weight: .heavy)).symbolEffect(.bounce, options: .nonRepeating)
      }
    }
    .frame(width: size, height: size)
    .animation(.smooth(duration: 0.9), value: shown)
    .animation(.smooth(duration: 0.3), value: kind)
    .accessibilityHidden(true)
  }

  private var style: AnyShapeStyle {
    kind == .upload ? AnyShapeStyle(Color.upload) : AnyShapeStyle(AngularGradient(colors: Self.colors + [Self.colors[0]], center: .center))
  }
}

/// The arrow in the ring. It falls out at the bottom and comes in again at the top, gets going gently, and always finishes its way.
private struct FallingArrow: View {
  let isUp: Bool
  let size: CGFloat
  let isMoving: Bool
  @State private var fall = Fall()
  @State private var isRunning = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  @MainActor
  private final class Fall {
    /// 0…1, from the middle of the ring to the middle again.
    private(set) var place = 0.0
    private var speed = 0.0
    private var last: Date?
    private static let pace = 1.25

    /// Returns whether it's still on its way.
    func advance(to date: Date, isMoving: Bool) -> Bool {
      let step = min(max(date.timeIntervalSince(last ?? date), 0), 0.05)
      last = date
      // It slows down on the last bit of its way, but never stops there.
      let wanted = isMoving ? Self.pace : max(Self.pace * (1 - place) * 1.6, 0.12)
      speed += (min(wanted, Self.pace) - speed) * min(step * (isMoving ? 7 : 12), 1)
      place += speed * step
      guard place >= 1 else { return true }
      place = isMoving ? place - 1 : 0
      if !isMoving { rest() }
      return isMoving
    }

    func rest() {
      place = 0
      speed = 0
      last = nil
    }
  }

  var body: some View {
    TimelineView(.animation(paused: !isRunning)) { timeline in
      let isGoing = isRunning && fall.advance(to: timeline.date, isMoving: isMoving), way = size * 0.9 * (isUp ? -1 : 1)
      ZStack {
        arrow.offset(y: fall.place * way)
        arrow.offset(y: (fall.place - 1) * way)
      }
      .frame(width: size * 0.66, height: size * 0.66)
      .clipShape(.circle)
      .onChange(of: isGoing) { _, isGoing in if !isGoing, !isMoving { isRunning = false } }
    }
    .onChange(of: isMoving, initial: true) { _, isMoving in if isMoving, !reduceMotion { isRunning = true } }
  }

  private var arrow: some View { Image(systemName: isUp ? "arrow.up" : "arrow.down").font(.system(size: size * 0.46, weight: .heavy)) }
}

/// What the pill opens: one number, how fast it's going, and Pause. A click opens Swirl.
struct LiveActivityCard: View {
  static let width: CGFloat = 320
  let model: LiveActivityModel
  /// Covers it like the windows while Swirl is locked: it shows the transfers' names.
  let lock: AppLock
  let act: (LiveActivityController.Action) -> Void
  @State private var isPointedAt = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          Text(model.title).font(.headline).lineLimit(1).truncationMode(.middle)
          Text(subtitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).contentTransition(.numericText())
        }
        Spacer(minLength: 0)
        // A server that only lets this Mac look gets nothing that would change it.
        if model.phase != .done, model.mayControl { PauseButton(isPaused: model.phase == .paused) { act(model.phase == .paused ? .resumeAll : .pauseAll) } }
      }
      HStack(alignment: .lastTextBaseline) {
        Text(headline)
          .font(.system(size: 42, weight: .semibold, design: .rounded))
          .monospacedDigit()
          .lineLimit(1)
          .minimumScaleFactor(0.6)
          .contentTransition(.numericText())
        Spacer(minLength: 12)
        // Two columns, so that both lines have the same width whatever the numbers are.
        Grid(alignment: .trailing, horizontalSpacing: 7, verticalSpacing: 4) {
          speed("arrow.down", model.downloadRate, .accentColor)
          speed("arrow.up", model.uploadRate, .upload)
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded))
        // An upload has its speed as the large number already.
        .opacity(model.isUploading ? 0 : model.phase == .moving ? 1 : 0.4)
        .accessibilityHidden(model.isUploading)
      }
      ProgressLine(value: model.isUploading ? 1 : model.progress ?? 0, isUpload: model.isUploading, isLit: isPointedAt && model.phase == .moving)
      if model.count > 1, model.phase == .moving { list }
    }
    .animation(.smooth(duration: 0.4), value: model.title)
    .animation(.smooth(duration: 0.4), value: headline)
    .animation(.smooth(duration: 0.4), value: model.phase)
    .padding(18)
    .frame(width: Self.width)
    // Room for the lock's cover, also over a card of one transfer.
    .frame(minHeight: lock.isLocked ? 240 : nil)
    .contentShape(.rect(cornerRadius: 26))
    .onTapGesture { act(.open) }
    .onHover { isPointedAt = $0 }
    // Inside the body, as in the menu bar's popover, so that it follows the lock: the card is made outside of any scene.
    .lockable(lock)
    .clipShape(.rect(cornerRadius: 26, style: .continuous))
    .modifier(DarkGlass(shape: RoundedRectangle(cornerRadius: 26, style: .continuous), tone: Color(.sRGB, red: 30 / 255, green: 30 / 255, blue: 30 / 255)))
    .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
    .scaleEffect(model.isOpen || reduceMotion ? 1 : 0.86, anchor: .top)
    .offset(y: model.isOpen || reduceMotion ? 0 : -14)
    .opacity(model.isOpen ? 1 : 0)
    .accessibilityElement(children: .contain)
    .accessibilityAction(named: "Open Swirl") { act(.open) }
  }

  private var list: some View {
    VStack(spacing: 9) {
      ForEach(model.items) { item in
        HStack(spacing: 9) {
          TransferRing(progress: item.direction == .upload ? 1 : item.progress, kind: item.direction == .upload ? .upload : .download, size: 15)
          Text(item.name).lineLimit(1).truncationMode(.middle)
          Spacer(minLength: 8)
          Text(item.direction == .upload ? Format.rate(item.rate, idle: Format.zeroRate) : item.progress.map { Format.percent($0) } ?? "—")
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .contentTransition(.numericText())
        }
        .accessibilityElement(children: .combine)
      }
      if model.count > model.items.count {
        Text("and \(model.count - model.items.count) more").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 24)
      }
    }
    .font(.callout)
  }

  private var headline: String {
    if model.isUploading { return Format.rate(model.uploadRate, idle: Format.zeroRate) }
    return model.progress.map { Format.percent($0) } ?? Format.rate(model.downloadRate, idle: Format.zeroRate)
  }

  /// With the server's name while it's a server's transfers.
  private var subtitle: String { model.server.map { "\($0) · \(state)" } ?? state }

  private var state: String {
    switch model.phase {
    case .paused: return String(localized: "Paused")
    case .done: return String(localized: "Done")
    case .moving:
      if model.isUploading { return String(localized: "Uploading") }
      if model.progress == nil { return String(localized: "Preparing…") }
      return model.eta.map { String(localized: "\(Format.eta($0)) remaining") } ?? String(localized: "Downloading")
    }
  }

  private func speed(_ symbol: String, _ rate: Double, _ color: Color) -> some View {
    GridRow {
      Image(systemName: symbol).fontWeight(.heavy).foregroundStyle(color).frame(width: 14)
      Text(Format.rate(rate, idle: Format.zeroRate)).monospacedDigit().contentTransition(.numericText()).lineLimit(1).fixedSize()
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(symbol == "arrow.down" ? "Download speed" : "Upload speed")
    .accessibilityValue(Format.rate(rate, idle: Format.zeroRate))
  }
}

private struct PauseButton: View {
  let isPaused: Bool
  let action: () -> Void
  @State private var isPointedAt = false

  var body: some View {
    Button(action: action) {
      Image(systemName: isPaused ? "play.fill" : "pause.fill")
        .font(.system(size: 13, weight: .bold))
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 34, height: 34)
        .background(.primary.opacity(isPointedAt ? 0.18 : 0.1), in: .circle)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .onHover { isPointedAt = $0 }
    .animation(.smooth(duration: 0.2), value: isPointedAt)
    .help(isPaused ? "Resume all transfers" : "Pause all transfers")
    .accessibilityLabel(isPaused ? "Resume All" : "Pause All")
  }
}

/// A line in the arrow's colours. Light runs along it while the pointer is over the card.
private struct ProgressLine: View {
  let value: Double
  let isUpload: Bool
  let isLit: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { geometry in
      let width = max(geometry.size.width * min(max(value, 0), 1), geometry.size.height)
      ZStack(alignment: .leading) {
        Capsule().fill(.primary.opacity(0.1))
        Capsule()
          .fill(isUpload ? AnyShapeStyle(Color.upload.gradient) : AnyShapeStyle(LinearGradient(colors: ArrowArtwork.layers.map(\.top.color), startPoint: .leading, endPoint: .trailing)))
          .overlay {
            if isLit, !reduceMotion {
              TimelineView(.animation) { timeline in
                let way = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                LinearGradient(colors: [.white.opacity(0), .white.opacity(0.6), .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                  .frame(width: 70)
                  .offset(x: (width + 70) * way - 70)
                  .frame(maxWidth: .infinity, alignment: .leading)
              }
              .transition(.opacity)
            }
          }
          .clipShape(.capsule)
          .frame(width: width)
      }
      .animation(.smooth(duration: 0.9), value: value)
      .animation(.smooth(duration: 0.4), value: isLit)
    }
    .frame(height: 8)
    .accessibilityHidden(true)
  }
}
