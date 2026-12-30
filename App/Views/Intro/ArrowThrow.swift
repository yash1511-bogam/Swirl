import Foundation

/// The gold arrow of the first screen as a thing with weight: it drops in, hangs there and breathes, follows a finger, and falls when it's thrown.
/// Where it is and how fast it goes carry on from one to the next, so nothing ever jumps. The Android app has the same one, in ArrowThrow.kt.
@MainActor
final class ArrowThrow {
  private enum Stage { case waiting, hanging, held, falling }
  private var stage = Stage.waiting

  /// How tall the screen is. Everything goes by it, so that it feels the same on a phone and on a large display.
  var height: CGFloat = 800
  /// How far it is from where it hangs, down being positive.
  private(set) var y: CGFloat = 0
  /// In points a second.
  private(set) var speed: CGFloat = 0
  /// How much longer it is than usual: it gives a little when it's pulled, and more the faster it goes.
  private(set) var stretch: CGFloat = 0
  private var stretching: CGFloat = 0
  /// How long it has hung there.
  private var hanging: TimeInterval = 0
  /// Where it was when it was taken hold of.
  private var grip: CGFloat = 0
  private var finger: CGFloat = 0

  var isHeld: Bool { stage == .held }
  var isFalling: Bool { stage == .falling }
  /// It has come to rest and can be explained.
  var hasLanded: Bool { stage != .waiting && (stage != .hanging || hanging > 0.9) }
  /// Letting go now makes it fall.
  var isArmed: Bool { stage == .held && finger > reach }
  /// It's far enough down for the colours to pour in behind it.
  var pours: Bool { stage == .falling && y > height * 0.2 }

  private var reach: CGFloat { height * 0.13 }

  /// It comes in from above the screen.
  func drop() {
    guard stage == .waiting else { return }
    y = -height * 0.64
    speed = 0
    stage = .hanging
  }

  /// It's taken hold of where it is, also on its way.
  func take() {
    guard stage == .hanging else { return }
    grip = y
    finger = y
    stage = .held
  }

  /// - Parameter pull: How far the finger has moved since.
  func move(_ pull: CGFloat) {
    guard stage == .held else { return }
    let wanted = grip + pull
    // Down it comes along, exactly under the finger. Up it resists.
    finger = wanted > 0 || grip < 0 ? wanted : -(1 - 1 / (-wanted * 0.55 / (height * 0.1) + 1)) * height * 0.1
  }

  /// Where it would come to rest decides, so a short, quick flick is as good as a long pull.
  /// - Returns: Whether it falls.
  @discardableResult
  func release(speed new: CGFloat) -> Bool {
    guard stage == .held else { return false }
    y = finger
    speed = min(max(new, -height * 4), height * 6)
    if y + speed * 0.12 > reach, speed > -height * 0.25 {
      stage = .falling
      return true
    }
    stage = .hanging
    hanging = max(hanging, 1)
    return false
  }

  /// Without a finger, it's tossed up a little and comes down.
  func toss() {
    guard stage == .hanging || stage == .held else { return }
    if stage == .held { y = finger }
    speed = min(speed, 0) - height * 0.62
    stage = .falling
  }

  func advance(_ time: TimeInterval) {
    guard stage != .waiting, time > 0 else { return }
    // Small steps, so that it moves the same at every frame rate.
    let steps = max(Int((time / 0.004).rounded(.up)), 1), step = CGFloat(time) / CGFloat(steps)
    let before = y
    for _ in 0..<steps {
      switch stage {
      case .waiting: return
      case .held: y = finger
      case .falling:
        speed += height * 7.2 * step
        y += speed * step
      case .hanging:
        hanging += Double(step)
        // It breathes, but only once it has settled.
        let breath = min(max(hanging - 1.1, 0) / 1.2, 1), rest = height * 0.009 * breath * (1 - cos((hanging - 1.1) * 2.6)) / 2
        let stiffness: CGFloat = 10.5
        speed += ((rest - y) * stiffness * stiffness - speed * 2 * 0.52 * stiffness) * step
        y += speed * step
      }
      let wanted: CGFloat = switch stage {
      case .held: min(max(y / height * 0.6, -0.09), 0.2)
      default: min(abs(speed) / height * 0.085, 0.42)
      }
      stretching += ((wanted - stretch) * 24 * 24 - stretching * 2 * 0.72 * 24) * step
      stretch += stretching * step
    }
    // While it's held, the finger says how fast it goes. A little evened out, because touches don't come as regularly as frames.
    if stage == .held { speed += ((y - before) / CGFloat(time) - speed) * 0.4 }
  }
}
