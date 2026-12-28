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
            if phase == .waiting { GoldArrow(size: geometry.size) { start() } }
            controls(geometry.size)
          }
        }
        .ignoresSafeArea()
      }
    }
    .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { edges = $0 }
    .onGeometryChange(for: CGRect?.self) { $0.isUnfolded ? $0.crease : $0.bend } action: { crease = $0 }
    .animation(.smooth(duration: phase == .leaving ? 0.2 : 0.6), value: phase)
    .background { (phase == .setup ? Color.canvas : ground).ignoresSafeArea() }
    .onAppear {
      UserDefaults.standard.set(true, forKey: Self.seenKey)
      if reduceMotion, phase == .waiting { phase = .written }
      #if DEBUG
      if let moment = Demo.value("-moment").flatMap(Double.init) {
        clock.isFrozen = true
        clock.time = moment
        phase = moment > FirstLaunchFilm.ends ? .written : .playing
      }
      #endif
    }
    .task(id: phase == .playing) { if phase == .playing { await finishWriting() } }
  }

  private var ground: Color { colorScheme == .dark ? Color(red: 0.02, green: 0.02, blue: 0.027) : .white }

  // MARK: Film

  private func film(_ geometry: GeometryProxy) -> some View {
    let full = CGSize(
      width: geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing,
      height: geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom)
    let film = FirstLaunchFilm(size: full, isDark: colorScheme == .dark)
    return TimelineView(.animation(paused: phase == .waiting || phase == .written)) { timeline in
      Canvas { context, _ in
        clock.advance(to: timeline.date, isLeaving: phase == .leaving, isRunning: phase == .playing)
        switch phase {
        case .waiting: context.fill(Path(CGRect(origin: .zero, size: full)), with: .color(ground))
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
        default: film.draw(context, at: clock.time)
        }
      }
    }
    .accessibilityElement()
    .accessibilityLabel("Welcome to Swirl")
    .contentShape(.rect)
    .gesture(DragGesture().onEnded { if $0.translation.height < -50 || $0.predictedEndTranslation.height < -160 { skip() } })
    .allowsHitTesting(phase != .leaving)
  }

  @ViewBuilder private func controls(_ size: CGSize) -> some View {
    if phase == .written {
      Button("Get Started", action: leave)
        .buttonStyle(WelcomeButtonStyle(isDark: colorScheme == .dark))
        .position(x: middle(size), y: size.height * 0.87)
        .transition(.opacity.combined(with: .offset(y: 16)))
    }
    if phase == .playing, clock.time < FirstLaunchFilm.arrives {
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

  /// Opened wide, the button is on the side where a thumb is, instead of in the fold.
  private func middle(_ size: CGSize) -> CGFloat {
    guard let crease, crease.height > crease.width else { return size.width / 2 }
    return (edges.leading + crease.midX + size.width) / 2
  }

  private func start() {
    // Where the film's own arrow would have dived, and the colours pour in after it.
    clock.time = 1.5
    phase = .playing
  }

  /// Goes to the finished icon, where the writing begins.
  private func skip() {
    guard phase == .playing || phase == .waiting else { return }
    clock.time = max(clock.time, FirstLaunchFilm.arrives)
    phase = .playing
  }

  private func finishWriting() async {
    while clock.time < FirstLaunchFilm.ends, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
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
  private var last: Date?

  func advance(to date: Date, isLeaving: Bool, isRunning: Bool) {
    let step = min(0.034, max(0, date.timeIntervalSince(last ?? date)))
    last = date
    guard !isFrozen else { return }
    if isLeaving { leaving += step } else if isRunning { time += step }
  }
}

/// The smallest arrow of the icon. It hangs in the middle of the screen until it's flicked down.
private struct GoldArrow: View {
  let size: CGSize
  let onDive: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var offset: CGFloat = -1_000
  @State private var hasLanded = false
  @State private var nods = false
  @State private var isDiving = false
  @State private var start: CGFloat?
  /// Letting go now makes it fall.
  @State private var isArmed = false
  @State private var presented = Presented()

  var body: some View {
    let tall = min(size.width, size.height) * 0.2, pull = min(max(offset, -120), 240)
    ZStack {
      GoldShape()
        .fill(LinearGradient(colors: [ArrowArtwork.layers[5].top.color, ArrowArtwork.layers[5].bottom.color], startPoint: .top, endPoint: .bottom))
        .overlay { GoldShape().stroke(.white.opacity(0.4), lineWidth: 1.4) }
        .frame(width: tall, height: tall)
        .shadow(color: ArrowArtwork.layers[5].bottom.color.opacity(0.35), radius: 18, y: 10)
        // Pulling stretches it, like anything elastic.
        .scaleEffect(x: 1 - pull / 1_600, y: 1 + pull / 700)
        .offset(y: nods && hasLanded && start == nil ? 9 : 0)
        .animation(hasLanded && !isDiving ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: nods)
        .offset(offset, along: .vertical, noting: presented)
        .padding(60)
        .contentShape(.rect)
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { drag in
              if start == nil {
                start = presented.value
                Haptics.prepare()
                Haptics.play(.lift)
              }
              let moved = (start ?? 0) + drag.translation.height
              offset = moved < 0 ? Motion.rubber(moved, limit: 90) : moved
              if (moved > Self.reach) != isArmed {
                isArmed.toggle()
                Haptics.play(isArmed ? .arm : .disarm)
              }
            }
            .onEnded { drag in
              start = nil
              isArmed = false
              let isTap = abs(drag.translation.height) < 8
              if isTap || Motion.landing(from: offset, velocity: drag.velocity.height) > Self.reach {
                dive(velocity: max(drag.velocity.height, 900))
              } else {
                withAnimation(Motion.release(velocity: drag.velocity.height, distance: -offset, duration: 0.5, bounce: 0.4)) { offset = 0 }
              }
            }
        )
        .accessibilityElement()
        .accessibilityLabel("Welcome to Swirl")
        .accessibilityHint("Starts the welcome")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { dive(velocity: 900) }
      if hasLanded, !isDiving, start == nil {
        VStack(spacing: 6) {
          Text("Flick it down").font(.callout.weight(.medium))
          Image(systemName: "chevron.compact.down").font(.title2).symbolEffect(.wiggle.down, options: .repeat(.periodic(delay: 1)))
        }
        .foregroundStyle(.secondary)
        .offset(y: tall * 1.15 + 20)
        .transition(.opacity)
        .allowsHitTesting(false)
      }
    }
    .frame(width: size.width, height: size.height)
    .task {
      offset = -size.height * 0.62
      try? await Task.sleep(for: .milliseconds(350))
      withAnimation(.spring(duration: 0.75, bounce: 0.42)) { offset = 0 }
      try? await Task.sleep(for: .milliseconds(1_030))
      withAnimation(.smooth(duration: 0.5)) { hasLanded = true }
      nods = true
      // Nobody has to play along.
      try? await Task.sleep(for: .seconds(6))
      while start != nil, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
      if !Task.isCancelled, !isDiving { dive(velocity: 600, byHand: false) }
    }
  }

  /// How far it has to be pulled.
  private static let reach: CGFloat = 130

  private func dive(velocity: CGFloat, byHand: Bool = true) {
    guard !isDiving else { return }
    isDiving = true
    if byHand { Haptics.play(.land) }
    let distance = size.height * 0.75 - offset
    withAnimation(.interpolatingSpring(duration: 0.42, bounce: 0, initialVelocity: min(velocity / max(distance, 1), 12))) { offset += distance }
    Task {
      try? await Task.sleep(for: .milliseconds(190))
      onDive()
    }
  }
}

private struct GoldShape: Shape {
  func path(in rect: CGRect) -> Path {
    // The whole artwork's place for this layer is off centre, so the outline is fitted on its own.
    let outline = ArrowArtwork.outline, bounds = outline.boundingRect
    let fit = min(rect.width / bounds.width, rect.height / bounds.height)
    return outline.applying(
      CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: fit, y: fit).translatedBy(x: -bounds.midX, y: -bounds.midY))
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
