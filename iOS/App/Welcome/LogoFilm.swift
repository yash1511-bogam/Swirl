import SwiftUI

@MainActor
@Observable
final class LogoFilm {
  static let patience: TimeInterval = 15

  private(set) var isPlaying = false
  @ObservationIgnored fileprivate var logo: CGRect?

  fileprivate func play() {
    guard !isPlaying else { return }
    Haptics.play(.lift)
    isPlaying = true
  }

  fileprivate func end() { isPlaying = false }
}

struct Logo: View {
  let size: CGFloat
  @Environment(LogoFilm.self) private var film

  var body: some View {
    LayeredArrow(size: size)
      .opacity(film.isPlaying ? 0 : 1)
      .contentShape(.rect)
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { film.logo = $0 }
      .onLongPressGesture(minimumDuration: LogoFilm.patience, maximumDistance: size / 2) { film.play() }
  }
}

struct LogoFilmView: View {
  @Environment(LogoFilm.self) private var film
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var clock = Clock()

  /// Counts pictures instead of asking the time, so when the phone is busy for a moment the film waits rather than skips.
  @MainActor
  private final class Clock {
    var time = FirstLaunchFilm.begins
    private var last: Date?

    func advance(to date: Date) {
      time += min(0.034, max(0, date.timeIntervalSince(last ?? date)))
      last = date
    }
  }

  var body: some View {
    GeometryReader { geometry in
      TimelineView(.animation) { timeline in
        Canvas { context, _ in
          clock.advance(to: timeline.date)
          if reduceMotion { clock.time = max(clock.time, FirstLaunchFilm.lands + 0.4) }
          FirstLaunchFilm(size: geometry.size, isDark: colorScheme == .dark, logo: film.logo ?? .zero).draw(context, at: clock.time)
        }
      }
    }
    .ignoresSafeArea()
    // The page below keeps still.
    .contentShape(.rect)
    .onTapGesture {}
    .accessibilityHidden(true)
    .task {
      var hasLanded = reduceMotion
      while clock.time < FirstLaunchFilm.settles, !Task.isCancelled {
        if !hasLanded, clock.time >= FirstLaunchFilm.lands {
          hasLanded = true
          Haptics.play(.land)
        }
        try? await Task.sleep(for: .milliseconds(8))
      }
      if !Task.isCancelled { film.end() }
    }
  }
}
