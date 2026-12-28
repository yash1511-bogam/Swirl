import SwiftUI
import Synchronization

/// The springs everything in Swirl moves with. Bigger things are slower and heavier. None of them has a fixed
/// path, so any motion can be caught and turned around halfway.
@MainActor
enum Motion {
  /// A key or button giving way under a finger.
  static let press = Animation.spring(duration: 0.2, bounce: 0.28)
  /// Chips, badges and symbols.
  static let light = Animation.spring(duration: 0.32, bounce: 0.24)
  /// Rows, cards and capsules.
  static let regular = Animation.spring(duration: 0.42, bounce: 0.16)
  /// Whole pages and sheets.
  static let heavy = Animation.spring(duration: 0.55, bounce: 0.08)

  static var isReduced: Bool { UIAccessibility.isReduceMotionEnabled }

  /// What to use where the person asked for less motion: a short fade instead of a movement.
  static func considerate(_ animation: Animation) -> Animation { isReduced ? .easeInOut(duration: 0.18) : animation }

  static func run(_ animation: Animation = regular, _ change: () -> Void) {
    withAnimation(considerate(animation), change)
  }

  /// A spring that takes over from a finger at the speed it let go, so nothing jumps or stalls.
  /// - Parameters:
  ///   - velocity: In points per second.
  ///   - distance: How far there's still to go, in the same direction.
  static func release(velocity: CGFloat, distance: CGFloat, duration: TimeInterval = 0.42, bounce: Double = 0.18) -> Animation {
    guard !isReduced else { return .easeInOut(duration: 0.18) }
    let relative = abs(distance) < 1 ? 0 : min(max(velocity / distance, -24), 24)
    return .interpolatingSpring(duration: duration, bounce: bounce, initialVelocity: relative)
  }

  /// Where something would come to rest if it were let go at this speed and slid on.
  static func landing(from position: CGFloat, velocity: CGFloat) -> CGFloat {
    let rate: CGFloat = 0.99
    return position + velocity / 1000 * rate / (1 - rate)
  }

  /// How far something moves when it's pulled past its end: ever less, and never past `limit`.
  static func rubber(_ pull: CGFloat, limit: CGFloat) -> CGFloat {
    let distance = abs(pull)
    let stretched = (1 - 1 / (distance * 0.55 / limit + 1)) * limit
    return pull < 0 ? -stretched : stretched
  }

  /// Follows the finger between the ends, and stretches past them.
  static func bounded(_ value: CGFloat, in range: ClosedRange<CGFloat>, limit: CGFloat = 120) -> CGFloat {
    if value < range.lowerBound { return range.lowerBound + rubber(value - range.lowerBound, limit: limit) }
    if value > range.upperBound { return range.upperBound + rubber(value - range.upperBound, limit: limit) }
    return value
  }
}

/// Where something really is on screen in the middle of an animation. A new touch starts from here, which is
/// what makes a moving row feel like it was caught rather than replaced.
final class Presented: Sendable {
  // SwiftUI often works out the frames of an animation away from the main thread.
  private let place = Mutex<CGFloat>(0)
  var value: CGFloat {
    get { place.withLock { $0 } }
    set { place.withLock { $0 = newValue } }
  }
}

private struct TrackedOffset: ViewModifier, Animatable {
  var offset: CGFloat
  let axis: Axis
  let presented: Presented

  nonisolated var animatableData: CGFloat {
    get { offset }
    set {
      offset = newValue
      presented.value = newValue
    }
  }

  func body(content: Content) -> some View {
    content.offset(x: axis == .horizontal ? offset : 0, y: axis == .vertical ? offset : 0)
  }
}

extension View {
  /// Moves a view and notes where it is at every frame.
  func offset(_ value: CGFloat, along axis: Axis, noting presented: Presented) -> some View {
    modifier(TrackedOffset(offset: value, axis: axis, presented: presented))
  }

  /// Animates a change, or fades it for people who reduce motion.
  func moves<Value: Equatable>(_ animation: Animation = Motion.regular, with value: Value) -> some View {
    modifier(ConsiderateAnimation(animation: animation, value: value))
  }
}

private struct ConsiderateAnimation<Value: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let animation: Animation
  let value: Value

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? .easeInOut(duration: 0.18) : animation, value: value)
  }
}

extension AnyTransition {
  /// Something small arriving where it's needed.
  @MainActor static var pop: AnyTransition {
    Motion.isReduced ? .opacity : .scale(scale: 0.7).combined(with: .opacity)
  }
}
