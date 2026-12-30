import AppKit
import Observation
import SwiftUI

/// Plays `FirstLaunchFilm` over the whole screen the first time a new install opens, then hands over to the
/// main window. It never plays again: not after an update, and not for "Review Setup…".
@Observable
@MainActor
final class FirstLaunchIntro {
  static let shared = FirstLaunchIntro()

  enum Phase { case waiting, playing, written, leaving }

  /// While this is true the main window waits behind the film, without its welcome sheet.
  private(set) var isShowing = false
  private(set) var phase = Phase.waiting
  /// The arrow that's thrown to start the film, and whether it hangs there and can be explained.
  @ObservationIgnored let gold = ArrowThrow()
  fileprivate(set) var hasLanded = false
  private(set) var isHeld = false
  @ObservationIgnored fileprivate var lastTouched = ContinuousClock.now
  /// Whether the colours pour in. Until then only the arrow is there.
  @ObservationIgnored fileprivate private(set) var hasPoured = false
  @ObservationIgnored private var swipe: (monitor: Any?, pull: CGFloat, speed: CGFloat, last: TimeInterval) = (nil, 0, 0, 0)
  /// Where the main window shows the same arrow, from its top left corner.
  @ObservationIgnored var arrowFrame: CGRect?

  /// How far the film and then the way into the app have come. It counts frames instead of asking the clock,
  /// so when the Mac is busy for a moment the film waits rather than skips.
  @ObservationIgnored fileprivate private(set) var time: TimeInterval = 0
  @ObservationIgnored fileprivate private(set) var leaving: TimeInterval = 0
  @ObservationIgnored private var lastFrame: Date?
  @ObservationIgnored fileprivate var isReady = false
  @ObservationIgnored fileprivate var destination: (window: CGRect, arrow: CGRect?)?
  @ObservationIgnored private var window: NSWindow?
  @ObservationIgnored private var router: WindowRouter?
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []

  private static let seenKey = "hasSeenIntro"
  fileprivate static let leavingTime: TimeInterval = 1.0

  /// Only a new install has neither seen it nor been set up. `-playIntro YES` plays it again to look at it.
  private static var isWanted: Bool {
    let defaults = UserDefaults.standard
    return defaults.bool(forKey: "playIntro") || (!defaults.bool(forKey: seenKey) && !defaults.bool(forKey: "hasCompletedOnboarding"))
  }

  func playIfNew(router: WindowRouter) {
    let isWanted = Self.isWanted
    UserDefaults.standard.set(true, forKey: Self.seenKey)
    guard isWanted, !isShowing, let screen = NSScreen.main else { return }
    self.router = router

    let window = IntroWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.title = String(localized: "Welcome to Swirl")
    window.isReleasedWhenClosed = false
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.animationBehavior = .none
    window.level = Self.level
    window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    window.contentView = NSHostingView(rootView: FirstLaunchIntroView(intro: self))
    window.setFrame(screen.frame, display: false)
    self.window = window
    gold.height = screen.frame.height
    followSwipes()
    isShowing = true
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
    NSCursor.setHiddenUntilMouseMoves(true)

    // The main window opens behind the film and asks for the keyboard. And the film never stays in the way
    // of another app.
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
        let other = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let self, let window = self.window, other !== window, self.phase != .leaving else { return }
          window.makeKeyAndOrderFront(nil)
        }
      },
      center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.window?.level = .normal }
      },
      center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.window?.level = Self.level }
      },
    ]
  }

  /// Above the menu bar and the Dock.
  private static let level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

  /// Goes to the finished icon, where the writing begins.
  func skip() {
    guard phase == .playing || phase == .waiting else { return }
    hasPoured = true
    time = max(time, FirstLaunchFilm.arrives)
    phase = .playing
  }

  // MARK: The arrow

  fileprivate func take() {
    guard phase == .waiting, !isHeld else { return }
    gold.take()
    isHeld = gold.isHeld
  }

  fileprivate func letGo(speed: CGFloat) {
    guard isHeld else { return }
    isHeld = false
    lastTouched = .now
    if gold.release(speed: speed) { phase = .playing }
  }

  /// A click or a key is enough, and after a while it falls by itself.
  fileprivate func toss() {
    guard phase == .waiting else { return }
    isHeld = false
    gold.toss()
    if gold.isFalling { phase = .playing }
  }

  /// Two fingers on the trackpad move the arrow just like a drag does.
  private func followSwipes() {
    swipe.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
      let phase = event.phase, time = event.timestamp
      // Always the way the fingers go, whichever way the person has text scroll. A wheel only clicks, so one click counts as a push.
      let isPrecise = event.hasPreciseScrollingDeltas, way: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1, moved = event.scrollingDeltaY * way
      MainActor.assumeIsolated { self?.swiped(moved, phase, isPrecise: isPrecise, at: time) }
      return nil
    }
  }

  private func swiped(_ moved: CGFloat, _ step: NSEvent.Phase, isPrecise: Bool, at now: TimeInterval) {
    guard phase == .waiting else { return }
    guard isPrecise else { return moved > 0 ? toss() : () }
    if step.contains(.began) {
      take()
      (swipe.pull, swipe.speed, swipe.last) = (0, 0, now)
    }
    guard isHeld else { return }
    if step.contains(.began) || step.contains(.changed) {
      let passed = now - swipe.last
      swipe.pull += moved * 1.6
      if passed > 0 { swipe.speed += (moved * 1.6 / passed - swipe.speed) * 0.5 }
      swipe.last = now
      gold.move(swipe.pull)
    }
    // Fingers that rested before they were lifted don't throw it.
    if step.contains(.ended) || step.contains(.cancelled) { letGo(speed: now - swipe.last > 0.08 ? 0 : swipe.speed) }
  }

  /// Called for every frame.
  fileprivate func advance(to date: Date) {
    let step = min(0.034, max(0, date.timeIntervalSince(lastFrame ?? date)))
    lastFrame = date
    guard isReady else { return }
    if phase == .leaving {
      leaving += step
      return
    }
    gold.advance(step)
    if hasPoured { time += step } else if gold.pours {
      // In the same picture, so that there's no gap between the arrow and the colours.
      hasPoured = true
      time = FirstLaunchFilm.begins
    }
  }

  fileprivate func finishedWriting() {
    if phase == .playing || phase == .waiting { phase = .written }
  }

  /// "Get Started": glides into the main window.
  func leave() {
    guard isShowing, phase != .leaving else { return }
    if router?.hasMainWindow != true { router?.showMainWindow() }
    Task {
      // A window that was only just asked for needs a moment to appear.
      for _ in 0..<20 where mainWindow == nil { try? await Task.sleep(for: .milliseconds(25)) }
      guard let screen = window?.frame, let main = mainWindow else { return close() }
      let frame = CGRect(x: main.frame.minX - screen.minX, y: screen.maxY - main.frame.maxY, width: main.frame.width, height: main.frame.height)
      destination = (frame, arrowFrame?.offsetBy(dx: frame.minX, dy: frame.minY))
      phase = .leaving
      // The frames set the pace; the limit is for when there are none, such as with the screen asleep.
      for _ in 0..<150 where leaving < Self.leavingTime { try? await Task.sleep(for: .milliseconds(20)) }
      close()
    }
  }

  private var mainWindow: NSWindow? {
    NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible }
  }

  /// Ends it at once, such as when a file was opened.
  func close() {
    guard isShowing else { return }
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    if let monitor = swipe.monitor { NSEvent.removeMonitor(monitor) }
    swipe.monitor = nil
    window?.orderOut(nil)
    window = nil
    isShowing = false
    mainWindow?.makeKeyAndOrderFront(nil)
  }
}

/// A window without a title bar only takes the keyboard when it says it can.
private final class IntroWindow: NSWindow {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }
}

private struct FirstLaunchIntroView: View {
  let intro: FirstLaunchIntro
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var showsSkip = false
  @State private var isVisible = false

  var body: some View {
    GeometryReader { geometry in
      let film = FirstLaunchFilm(size: geometry.size, isDark: colorScheme == .dark)
      ZStack {
        TimelineView(.animation(paused: intro.phase == .written || (reduceMotion && intro.phase != .leaving))) { timeline in
          Canvas { context, _ in draw(film, in: context, at: timeline.date) }
        }
        .accessibilityElement()
        .accessibilityLabel("Welcome to Swirl")
        .accessibilityHint(intro.phase == .waiting ? Text("Starts the welcome") : Text(verbatim: ""))
        .accessibilityAddTraits(intro.phase == .waiting ? .isButton : [])
        .accessibilityAction { intro.toss() }
        .contentShape(.rect)
        .gesture(touch)

        if intro.phase == .waiting {
          // Return and Space throw it, too.
          Button("Continue") { intro.toss() }.keyboardShortcut(.defaultAction).opacity(0).accessibilityHidden(true)
          Button("Continue") { intro.toss() }.keyboardShortcut(.space, modifiers: []).opacity(0).accessibilityHidden(true)
        }
        if intro.phase == .waiting, intro.hasLanded, !intro.isHeld {
          VStack(spacing: 8) {
            Text("Flick it down").font(.title3.weight(.medium))
            Image(systemName: "chevron.compact.down").font(.title).symbolEffect(.wiggle.down, options: .repeat(.periodic(delay: 1)))
          }
          .foregroundStyle(.secondary)
          .position(x: geometry.size.width / 2, y: geometry.size.height * 0.5 + FirstLaunchFilm.gold(geometry.size) * 0.5 + geometry.size.height * 0.08)
          .transition(.opacity)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
        if intro.phase == .written {
          Button("Get Started") { intro.leave() }
            .buttonStyle(IntroButtonStyle(isDark: colorScheme == .dark))
            .keyboardShortcut(.defaultAction)
            .position(x: geometry.size.width / 2, y: geometry.size.height * 0.85)
            .transition(.opacity.combined(with: .offset(y: 16)))
        }
        if showsSkip, intro.phase == .playing {
          Button("Skip") {
            showsSkip = false
            intro.skip()
          }
          .buttonStyle(SkipButtonStyle())
          .keyboardShortcut(.cancelAction)
          .padding(.top, 34)
          .padding(.trailing, 30)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
          .transition(.opacity)
        }
      }
      .animation(.smooth(duration: intro.phase == .leaving ? 0.2 : 0.6), value: intro.phase)
      .animation(.easeInOut(duration: 0.4), value: showsSkip)
    }
    .ignoresSafeArea()
    .opacity(isVisible ? 1 : 0)
    .task { await follow() }
  }

  /// The arrow follows the pointer from wherever on the screen it's pressed.
  private var touch: some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { drag in
        intro.take()
        intro.gold.move(drag.translation.height)
      }
      .onEnded { drag in
        if max(abs(drag.translation.height), abs(drag.translation.width)) < 5 { intro.toss() } else { intro.letGo(speed: drag.velocity.height) }
      }
  }

  private func draw(_ film: FirstLaunchFilm, in context: GraphicsContext, at date: Date) {
    intro.advance(to: date)
    if intro.phase == .leaving, let destination = intro.destination {
      let progress = min(1, intro.leaving / FirstLaunchIntro.leavingTime)
      if reduceMotion {
        var fading = context
        fading.opacity = 1 - progress
        film.draw(fading, at: FirstLaunchFilm.rest)
      } else {
        film.draw(context, at: FirstLaunchFilm.rest, handoff: .init(progress: progress, window: destination.window, arrow: destination.arrow))
      }
    } else {
      let gold = intro.gold, isStill = reduceMotion || intro.phase == .written
      film.draw(
        context, at: isStill ? FirstLaunchFilm.rest : intro.hasPoured ? intro.time : nil, thrown: isStill ? nil : .init(y: gold.y, speed: gold.speed, stretch: gold.stretch))
    }
  }

  /// Starts the film once the app has finished opening behind it, and shows the buttons when it's their time.
  private func follow() async {
    withAnimation(.easeOut(duration: 0.35)) { isVisible = true }
    await settle()
    intro.isReady = true
    if reduceMotion { return intro.finishedWriting() }
    intro.gold.drop()
    while !intro.gold.hasLanded, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
    withAnimation(.smooth(duration: 0.5)) { intro.hasLanded = true }
    // Nobody has to play along: once it was left alone for a while, it falls by itself.
    intro.lastTouched = .now
    while intro.phase == .waiting, !Task.isCancelled {
      if !intro.isHeld, .now - intro.lastTouched > .seconds(7) { intro.toss() }
      try? await Task.sleep(for: .milliseconds(50))
    }
    await reach(FirstLaunchFilm.begins + 0.6)
    showsSkip = true
    await reach(FirstLaunchFilm.arrives - 0.2)
    showsSkip = false
    await reach(FirstLaunchFilm.ends)
    intro.finishedWriting()
  }

  private func reach(_ time: TimeInterval) async {
    while intro.time < time, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
  }

  /// Returns when the main thread has kept up for a third of a second, or after four seconds.
  private func settle() async {
    let clock = ContinuousClock(), limit = clock.now + .seconds(4)
    var calm = 0
    while calm < 12, clock.now < limit, !Task.isCancelled {
      let asleep = clock.now
      try? await Task.sleep(for: .milliseconds(28))
      calm = clock.now - asleep < .milliseconds(50) ? calm + 1 : 0
    }
  }
}

/// Black on white or white on black, the opposite of the background.
private struct IntroButtonStyle: ButtonStyle {
  let isDark: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 17, weight: .semibold))
      .foregroundStyle(isDark ? .black : .white)
      .padding(.horizontal, 30)
      .frame(height: 48)
      .background(isDark ? .white : .black, in: .capsule)
      .opacity(configuration.isPressed ? 0.75 : 1)
      .scaleEffect(configuration.isPressed ? 0.97 : 1)
      .animation(.snappy(duration: 0.15), value: configuration.isPressed)
  }
}

/// Readable over any of the film's colours.
private struct SkipButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 15, weight: .medium))
      .foregroundStyle(.white)
      .padding(.horizontal, 18)
      .frame(height: 36)
      .background(.black.opacity(configuration.isPressed ? 0.55 : 0.34), in: .capsule)
      .contentShape(.capsule)
  }
}
