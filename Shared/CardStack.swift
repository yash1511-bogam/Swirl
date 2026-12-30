import SwiftUI

/// What a card looks like in the room there is for it. The Android app has the same one, in CardStack.kt.
struct CardShape: Equatable {
  var size: CGSize
  /// The sign has one side and the words the other. Otherwise it's above them.
  var isWide: Bool
  /// Large enough for larger words and signs.
  var isRoomy: Bool { isWide ? size.width >= 600 && size.height >= 300 : size.width >= 420 && size.height >= 460 }

  /// - Parameter room: Without the margins, and without what looks out from the cards below.
  static func fitting(_ room: CGSize, isLargeText: Bool = false) -> CardShape {
    // More room across than down, such as on a tablet that lies on its side or a phone that folds, closed.
    if !isLargeText, room.width >= 440, room.width > room.height * 1.25 {
      let height = min(max(room.height, 150), 400)
      return CardShape(size: CGSize(width: min(room.width, max(height * 1.8, 540)), height: height), isWide: true)
    }
    let width = min(room.width, 480)
    return CardShape(size: CGSize(width: width, height: min(max(room.height, 160), max(width * 1.25, 460))), isWide: false)
  }

  /// How large the sign is, and the coloured field that it lies on. Above the words it takes what they and the controls leave, so that there's no hole
  /// in the middle of a tall card.
  var sign: CGFloat { min(max(isWide ? min(size.height * 0.36, field * 0.5) : field * 0.54, 48), 124) }
  var field: CGFloat { isWide ? size.width * 0.36 : min(max(size.height - (isRoomy ? 300 : 236), size.height * 0.3), size.height * 0.5) }
}

/// Where the controls on the cards are. A finger that starts there is for them, and never moves the card.
@MainActor
final class CardHold {
  nonisolated static let space = "cards"
  fileprivate var places: [UUID: (card: Int, frame: CGRect)] = [:]

  /// Fingers are wide and miss a little, so some of what's around a control counts as well.
  fileprivate func covers(_ point: CGPoint, on card: Int) -> Bool {
    places.values.contains { $0.card == card && $0.frame.insetBy(dx: -24, dy: -14).contains(point) }
  }
}

extension EnvironmentValues {
  @Entry fileprivate var cardHold: CardHold?
  @Entry fileprivate var cardIndex = 0
}

extension View {
  /// For what's slid on a card, such as a switch or a track.
  func holdsCard() -> some View { modifier(HoldsCard()) }
}

private struct HoldsCard: ViewModifier {
  @Environment(\.cardHold) private var hold
  @Environment(\.cardIndex) private var index
  @State private var id = UUID()

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(CardHold.space)) } action: { hold?.places[id] = (index, $0) }
      .onDisappear { hold?.places[id] = nil }
  }
}

/// Real cards on top of each other. The one on top follows the finger, leans the way it's pulled and is thrown aside, while the ones below come up.
/// The Android app has the same one, in CardStack.kt.
struct CardStack<Content: View>: View {
  /// What can be felt.
  enum Moment { case passed, landed }

  let count: Int
  @Binding var top: Int
  let size: CGSize
  let radius: CGFloat
  let color: Color
  var feel: (Moment) -> Void = { _ in }
  /// Shows it halfway, as if a finger held it, for pictures of it.
  var held: CGFloat?
  /// What's given is how far the card is from lying on top: up to 1 while it goes, and below 0 while it waits.
  @ViewBuilder let content: (_ index: Int, _ gone: CGFloat) -> Content

  /// How much of the cards below looks out above the one on top.
  static var step: CGFloat { 13 }
  static var room: CGFloat { step * CGFloat(shown - 1) }
  static var shown: Int { 3 }

  /// Which card lies on top, and how far it has been moved aside: 1.3 is a third of the way from the second card to the third.
  @State private var position: CGFloat?
  @State private var start: CGFloat?
  /// Whether the finger goes sideways. Up and down is for a card's own text.
  @State private var isSideways: Bool?
  /// A card that's held near its lower edge leans the other way.
  @State private var grip: CGFloat = 1
  @State private var hold = CardHold()
  @Environment(\.accessibilityReduceMotion) private var isReduced
  @Environment(\.colorScheme) private var scheme
  @Environment(\.layoutDirection) private var direction

  private var place: CGFloat { position ?? held ?? CGFloat(top) }

  var body: some View {
    GeometryReader { geometry in
      // Far enough that nothing of it can be seen any more, also while it leans.
      let away = (geometry.size.width + size.width) / 2 + 48 + size.height * 0.12
      ZStack(alignment: .bottom) {
        // Only those that can be seen are there at all.
        let first = max(Int((place - 0.999).rounded(.down)), 0)
        ForEach(Array((first...min(first + Self.shown + 1, count - 1)).reversed()), id: \.self) { index in
          card(index, away: away)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
      .contentShape(.rect)
      .coordinateSpace(.named(CardHold.space))
      .gesture(drag(away: away, height: geometry.size.height))
    }
    .frame(height: size.height + Self.room)
    .onChange(of: top) { _, new in if start == nil, held == nil { settle(at: new, speed: 0) } }
    .accessibilityElement(children: .contain)
    .accessibilityAdjustableAction { way in
      switch way {
      case .increment: top = min(top + 1, count - 1)
      case .decrement: top = max(top - 1, 0)
      @unknown default: break
      }
    }
  }

  private func card(_ index: Int, away: CGFloat) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    return content(index, CGFloat(place) - CGFloat(index))
      .environment(\.cardHold, hold)
      .environment(\.cardIndex, index)
      .frame(width: size.width, height: size.height)
      .modifier(Placed(position: place, index: CGFloat(index), away: direction == .rightToLeft ? -away : away, grip: grip, shape: shape, color: color, isDark: scheme == .dark, step: Self.step, shown: CGFloat(Self.shown)))
      .allowsHitTesting(index == top)
      .accessibilityHidden(index != top)
  }

  private func drag(away: CGFloat, height: CGFloat) -> some Gesture {
    let side: CGFloat = direction == .rightToLeft ? 1 : -1
    return DragGesture(minimumDistance: 6, coordinateSpace: .named(CardHold.space))
      .onChanged { value in
        if isSideways == nil { isSideways = abs(value.translation.width) >= abs(value.translation.height) && !hold.covers(value.startLocation, on: top) }
        guard isSideways == true else { return }
        if start == nil {
          start = place.rounded()
          grip = value.startLocation.y > height * 0.6 ? -1 : 1
        }
        let raw = (start ?? 0) + side * value.translation.width / away, last = CGFloat(count - 1)
        // At either end there's nothing more to see, which can be felt.
        position = raw < 0 ? raw * 0.3 : raw > last ? last + (raw - last) * 0.3 : raw
        let now = min(max(Int(place.rounded()), 0), count - 1)
        if now != top {
          top = now
          feel(.passed)
        }
      }
      .onEnded { value in
        defer { isSideways = nil }
        guard let start else { return }
        let speed = side * value.velocity.width / away, moved = place - start
        // A short push is enough, and one push is never more than one card.
        let way: CGFloat = speed > 0.55 ? 1 : speed < -0.55 ? -1 : moved > 0.22 ? 1 : moved < -0.22 ? -1 : 0
        let goal = min(max(Int(start + way), 0), count - 1)
        if goal != Int(start) { feel(.landed) }
        settle(at: goal, speed: speed)
        self.start = nil
        if top != goal { top = goal }
      }
  }

  /// The card arrives with a little of its own weight, at the speed it was given.
  private func settle(at goal: Int, speed: CGFloat) {
    if position == nil { position = CGFloat(goal) }
    let distance = CGFloat(goal) - place, relative = abs(distance) < 0.01 ? 0 : min(max(speed / distance, -14), 14)
    withAnimation(isReduced ? .easeInOut(duration: 0.18) : .interpolatingSpring(duration: 0.5, bounce: 0.16, initialVelocity: relative)) { position = CGFloat(goal) }
  }
}

/// Where a card is, for every moment of its way: a straight line from start to end would let it neither lean nor rise.
private struct Placed<Edge: InsettableShape>: ViewModifier, Animatable {
  var position: CGFloat
  let index: CGFloat
  let away: CGFloat
  let grip: CGFloat
  let shape: Edge
  let color: Color
  let isDark: Bool
  let step: CGFloat
  let shown: CGFloat

  nonisolated var animatableData: CGFloat {
    get { position }
    set { position = newValue }
  }

  func body(content: Content) -> some View {
    let gone = max(position - index, 0), depth = max(index - position, 0)
    content
      // Of the cards below, only their paper can be seen. What's on them comes with them.
      .opacity(1 - min(depth, 1))
      // The one on top throws the shadow. Those below lie close to each other, and all of theirs together would be a haze.
      .background { shape.fill(color).shadow(color: .black.opacity(max((isDark ? 0.4 : 0.12) * (1 - depth * 0.7), isDark ? 0.12 : 0.025)), radius: 12, y: 6) }
      .overlay { shape.strokeBorder(isDark ? .white.opacity(0.07) : .black.opacity(0.06), lineWidth: 0.75).allowsHitTesting(false) }
      // Less light reaches those below.
      .overlay { shape.fill(.black.opacity(min(depth, shown) * (isDark ? 0.17 : 0.05))).allowsHitTesting(false) }
      .scaleEffect(1 - depth * 0.055, anchor: .top)
      .offset(y: -min(depth, shown - 1) * step)
      // The last one appears from behind the others.
      .opacity(min(max(shown - depth, 0), 1))
      // On its way out: along with the finger, leaning, and a little up from the pile.
      .rotationEffect(.degrees(-gone * 11 * grip * (away < 0 ? -1 : 1)))
      .offset(x: -gone * away, y: -gone * max(1 - gone, 0) * 26)
  }
}

/// What a card is about, on sheets of paper that are twisted against each other, like the arrows of the icon. They fan out when the card comes to lie on
/// top, and turn on as it goes.
struct SignSheets: View {
  let symbol: String
  let hue: Hue
  let size: CGFloat
  let isTop: Bool
  let gone: CGFloat
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var isReduced

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous), color = hue.color(in: scheme), turn = min(max(gone, -1), 1), fan: CGFloat = isTop ? 1 : 0.25
    ZStack {
      ForEach([3, 2, 1], id: \.self) { depth in
        shape.fill(color.opacity(0.34 - Double(depth) * 0.07))
          .scaleEffect(1 + CGFloat(depth) * 0.06 * fan)
          .rotationEffect(.degrees(Double(depth) * (13 * fan + turn * 18)))
      }
      shape.fill(scheme == .dark ? Color(white: 0.2) : .white)
        .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.14), radius: 8, y: 5)
        .overlay { Sign(symbol: symbol, hue: hue, size: size * 0.42) }
        .rotationEffect(.degrees(turn * 6))
    }
    .frame(width: size, height: size)
    .animation(isReduced ? nil : .spring(duration: 0.6, bounce: 0.36), value: isTop)
    .accessibilityHidden(true)
  }
}
