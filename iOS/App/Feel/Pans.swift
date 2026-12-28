import SwiftUI

/// What a finger is doing, in the view's own coordinates.
struct PanState {
  var location: CGPoint
  var translation: CGSize
  var velocity: CGPoint
}

/// A sideways drag that leaves scrolling alone: it only begins when the finger clearly moves sideways.
struct SidewaysPan: UIGestureRecognizerRepresentable {
  var isEnabled = true
  /// How far from the window's sides it has to begin. What begins closer belongs to the system, such as the way back.
  var border: CGFloat = 0
  /// Whether a drag in this direction means anything here.
  var allows: @MainActor (_ rightwards: Bool) -> Bool = { _ in true }
  let onBegan: @MainActor () -> Void
  let onChanged: @MainActor (PanState) -> Void
  let onEnded: @MainActor (PanState, _ isCancelled: Bool) -> Void

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var allows: @MainActor (Bool) -> Bool = { _ in true }
    var border: CGFloat = 0

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
      let speed = pan.velocity(in: pan.view)
      if border > 0, let window = pan.view?.window {
        let start = pan.location(in: window).x - pan.translation(in: window).x
        guard start >= border, start <= window.bounds.width - border else { return false }
      }
      return abs(speed.x) > abs(speed.y) * 1.3 && allows(speed.x > 0)
    }

    // The way back from a page starts at the edge, and has to win there.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
      other is UIScreenEdgePanGestureRecognizer
    }
  }

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.maximumNumberOfTouches = 1
    pan.delegate = context.coordinator
    context.coordinator.allows = allows
    context.coordinator.border = border
    return pan
  }

  func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
    recognizer.isEnabled = isEnabled
    context.coordinator.allows = allows
    context.coordinator.border = border
  }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    let state = PanState(recognizer, context.converter.localLocation)
    switch recognizer.state {
    case .began:
      onBegan()
      onChanged(state)
    case .changed: onChanged(state)
    case .ended: onEnded(state, false)
    case .cancelled, .failed: onEnded(state, true)
    default: break
    }
  }
}

/// Two fingers down a list pick up every row they pass, like running a hand over papers.
struct TwoFingerPan: UIGestureRecognizerRepresentable {
  var isEnabled = true
  let onBegan: @MainActor (CGPoint) -> Void
  let onChanged: @MainActor (CGPoint) -> Void
  let onEnded: @MainActor () -> Void

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let pan = UIPanGestureRecognizer()
    pan.minimumNumberOfTouches = 2
    pan.maximumNumberOfTouches = 2
    return pan
  }

  func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) { recognizer.isEnabled = isEnabled }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    switch recognizer.state {
    case .began: onBegan(context.converter.localLocation)
    case .changed: onChanged(context.converter.localLocation)
    case .ended, .cancelled, .failed: onEnded()
    default: break
    }
  }
}

extension PanState {
  @MainActor
  init(_ pan: UIPanGestureRecognizer, _ location: CGPoint) {
    let moved = pan.translation(in: pan.view)
    self.init(location: location, translation: CGSize(width: moved.x, height: moved.y), velocity: pan.velocity(in: pan.view))
  }
}
