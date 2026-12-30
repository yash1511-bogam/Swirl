import SwiftUI

/// The first launch. A gold arrow drops in and waits to be flicked; the film pours out after it and writes the
/// welcome; then the arrow glides to the top of the setup. The film plays once. "Review Setup…" goes
/// straight to the setup.
struct WelcomeView: View {
  let onFinish: () -> Void
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.rail) private var rail

  private enum Phase { case waiting, playing, written, leaving, setup }
  @State private var phase: Phase = Self.isNew ? .waiting : .setup
  @State private var clock = FilmClock()
  @State private var gold = ArrowThrow()
  /// The arrow hangs there, and people can be told what to do with it.
  @State private var hasLanded = false
  @State private var isHeld = false
  @State private var lastTouched = ContinuousClock.now
  @State private var isArmed = false
  @State private var canSkip = false
  @GestureState private var isTouched = false
  @State private var arrow = CGRect.zero
  /// What the clock or a rail keep free at each edge.
  @State private var edges = EdgeInsets()
  @State private var crease: CGRect?

  private static let seenKey = "hasSeenIntro"
  private static var isNew: Bool {
    #if DEBUG
    if Demo.has("-setup") { return false }
    if Demo.has("-film") { return true }
    #endif
    return !UserDefaults.standard.bool(forKey: seenKey)
  }

  var body: some View {
    ZStack {
      // It's made while the film stands still at its end, rather than when it's needed.
      if phase == .written || phase == .leaving || phase == .setup {
        SetupView(arrowFrame: $arrow, onFinish: onFinish).accessibilityHidden(phase == .written)
      }
      if phase != .setup {
        // The film has the whole screen, and the setup keeps clear of the status bar.
        GeometryReader { geometry in
          ZStack {
            film(geometry)
            hint(geometry.size)
            controls(geometry.size)
          }
        }
        .ignoresSafeArea()
      }
    }
    .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { edges = $0 }
    .onGeometryChange(for: CGRect?.self) { $0.bend } action: { crease = $0 }
    .animation(.smooth(duration: phase == .leaving ? 0.2 : 0.6), value: phase)
    .background { (phase == .setup ? Color.canvas : ground).ignoresSafeArea() }
    .onAppear {
      UserDefaults.standard.set(true, forKey: Self.seenKey)
      if reduceMotion, phase == .waiting { phase = .written }
      #if DEBUG
      if let moment = Demo.value("-moment").flatMap(Double.init) {
        clock.isFrozen = true
        clock.time = moment
        clock.hasPoured = true
        phase = moment > FirstLaunchFilm.ends ? .written : .playing
      }
      #endif
    }
    .task(id: phase == .playing) { if phase == .playing { await finishWriting() } }
    .task { if phase == .waiting { await wait() } }
  }

  private var ground: Color { colorScheme == .dark ? Color(red: 0.02, green: 0.02, blue: 0.027) : .white }

  // MARK: Film

  private func film(_ geometry: GeometryProxy) -> some View {
    let full = CGSize(
      width: geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing,
      height: geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom)
    let film = FirstLaunchFilm(size: full, isDark: colorScheme == .dark)
    return TimelineView(.animation(paused: phase == .written)) { timeline in
      Canvas { context, _ in
        gold.height = full.height
        clock.advance(to: timeline.date, isLeaving: phase == .leaving, isRunning: phase == .playing, gold: gold)
        switch phase {
        case .leaving:
          let progress = min(1, clock.leaving / FilmClock.leavingTime)
          if reduceMotion {
            var fading = context
            fading.opacity = 1 - progress
            film.draw(fading, at: FirstLaunchFilm.rest)
          } else {
            film.draw(
              context, at: FirstLaunchFilm.rest,
              handoff: .init(progress: progress, window: CGRect(origin: .zero, size: full), arrow: arrow == .zero ? nil : arrow))
          }
        case .written: film.draw(context, at: FirstLaunchFilm.rest)
        default: film.draw(context, at: clock.hasPoured ? clock.time : nil, thrown: .init(y: gold.y, speed: gold.speed, stretch: gold.stretch))
        }
      }
    }
    .accessibilityElement()
    .accessibilityLabel("Welcome to Swirl")
    .accessibilityHint(phase == .waiting ? Text("Starts the welcome") : Text(verbatim: ""))
    .accessibilityAddTraits(phase == .waiting ? .isButton : [])
    .accessibilityAction { if phase == .waiting { toss() } }
    .contentShape(.rect)
    .gesture(touch)
    // A gesture that the system takes over never ends by itself.
    .onChange(of: isTouched) { _, isTouched in if !isTouched, isHeld { letGo(speed: 0) } }
    .allowsHitTesting(phase != .leaving)
  }

  /// The arrow follows a finger from wherever on the screen it starts. Once it has fallen, a push up skips the film.
  private var touch: some Gesture {
    DragGesture(minimumDistance: 0)
      .updating($isTouched) { _, isTouched, _ in isTouched = true }
      .onChanged { drag in
        guard phase == .waiting else { return }
        if !isHeld {
          gold.take()
          guard gold.isHeld else { return }
          isHeld = true
          Haptics.prepare()
          Haptics.play(.lift)
        }
        gold.move(drag.translation.height)
        if gold.isArmed != isArmed {
          isArmed.toggle()
          Haptics.play(isArmed ? .arm : .disarm)
        }
      }
      .onEnded { drag in
        if isHeld {
          // A touch is enough, too.
          if max(abs(drag.translation.height), abs(drag.translation.width)) < 8 { toss() } else { letGo(speed: drag.velocity.height) }
        } else if phase == .playing, drag.translation.height < -50 || drag.predictedEndTranslation.height < -160 { skip() }
      }
  }

  private func letGo(speed: CGFloat) {
    isHeld = false
    lastTouched = .now
    isArmed = false
    if gold.release(speed: speed) { fall() }
  }

  private func toss(byHand: Bool = true) {
    isHeld = false
    gold.toss()
    if gold.isFalling { fall(byHand: byHand) }
  }

  /// The colours pour in as soon as the arrow is far enough down: see `FilmClock`.
  private func fall(byHand: Bool = true) {
    if byHand { Haptics.play(.land) }
    phase = .playing
  }

  /// The arrow drops in. Nobody has to play along: once it was left alone for a while, it falls by itself.
  private func wait() async {
    try? await Task.sleep(for: .milliseconds(350))
    gold.drop()
    while !gold.hasLanded, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    withAnimation(.smooth(duration: 0.5)) { hasLanded = true }
    lastTouched = .now
    #if DEBUG
    // So that a test can tell whether a finger did it.
    if Demo.has("-patient") { return }
    #endif
    while isHeld || .now - lastTouched < .seconds(6), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
    if !Task.isCancelled, phase == .waiting { toss(byHand: false) }
  }

  @ViewBuilder private func hint(_ size: CGSize) -> some View {
    if phase == .waiting, hasLanded, !isHeld {
      VStack(spacing: 6) {
        Text("Flick it down").font(.callout.weight(.medium))
        Image(systemName: "chevron.compact.down").font(.title2).symbolEffect(.wiggle.down, options: .repeat(.periodic(delay: 1)))
      }
      .foregroundStyle(.secondary)
      .position(x: size.width / 2, y: size.height * 0.5 + FirstLaunchFilm.gold(size) * 0.5 + max(size.height * 0.07, 44))
      .transition(.opacity)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }

  @ViewBuilder private func controls(_ size: CGSize) -> some View {
    if phase == .written {
      Button("Get Started", action: leave)
        .buttonStyle(WelcomeButtonStyle(isDark: colorScheme == .dark))
        .position(x: middle(size), y: size.height * 0.87)
        .transition(.opacity.combined(with: .offset(y: 16)))
    }
    if phase == .playing, canSkip {
      Button("Skip", action: skip)
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(height: Metrics.touch)
        .background(.black.opacity(0.32), in: .capsule)
        .buttonStyle(.press)
        // Beside a rail, and otherwise below the clock.
        .padding(.top, rail == nil ? max(62, edges.top) : 20)
        .padding(.trailing, rail == .trailing ? edges.trailing + 12 : 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .transition(.opacity)
    }
  }

  /// Half open, the button is on the side where a thumb is, instead of in the fold. Flat, it belongs below the arrow and the words.
  private func middle(_ size: CGSize) -> CGFloat {
    guard let crease, crease.height > crease.width else { return size.width / 2 }
    return (edges.leading + crease.midX + size.width) / 2
  }

  /// Goes to the finished icon, where the writing begins.
  private func skip() {
    guard phase == .playing || phase == .waiting else { return }
    clock.hasPoured = true
    clock.time = max(clock.time, FirstLaunchFilm.arrives)
    phase = .playing
  }

  private func finishWriting() async {
    while clock.time < FirstLaunchFilm.ends, !Task.isCancelled {
      let isTime = clock.time > FirstLaunchFilm.begins + 0.6 && clock.time < FirstLaunchFilm.arrives - 0.2
      if canSkip != isTime { withAnimation(.easeInOut(duration: 0.4)) { canSkip = isTime } }
      try? await Task.sleep(for: .milliseconds(30))
    }
    if !Task.isCancelled, phase == .playing { phase = .written }
  }

  private func leave() {
    phase = .leaving
    Task {
      for _ in 0..<120 where clock.leaving < FilmClock.leavingTime { try? await Task.sleep(for: .milliseconds(16)) }
      Haptics.play(.land)
      phase = .setup
    }
  }
}

/// Counts frames instead of asking the clock, so when the phone is busy for a moment the film waits rather
/// than skips.
@MainActor
private final class FilmClock {
  static let leavingTime: TimeInterval = 0.95
  var time: TimeInterval = 0
  var leaving: TimeInterval = 0
  var isFrozen = false
  /// Whether the arrow has fallen far enough for the film to begin.
  var hasPoured = false
  private var last: Date?

  func advance(to date: Date, isLeaving: Bool, isRunning: Bool, gold: ArrowThrow) {
    let step = min(0.034, max(0, date.timeIntervalSince(last ?? date)))
    last = date
    guard !isFrozen else { return }
    if isLeaving {
      leaving += step
    } else {
      gold.advance(step)
      if hasPoured, isRunning { time += step } else if gold.pours {
        // In the same picture, so that there's no gap between the arrow and the colours.
        hasPoured = true
        time = FirstLaunchFilm.begins
      }
    }
  }
}

/// Black on white or white on black, the opposite of the background.
struct WelcomeButtonStyle: ButtonStyle {
  let isDark: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 18, weight: .semibold))
      .foregroundStyle(isDark ? .black : .white)
      .padding(.horizontal, 38)
      .frame(minHeight: 56)
      .background(isDark ? .white : .black, in: .capsule)
      .opacity(configuration.isPressed ? 0.8 : 1)
      .scaleEffect(configuration.isPressed ? 0.95 : 1)
      .animation(Motion.press, value: configuration.isPressed)
  }
}
