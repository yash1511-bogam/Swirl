import CoreHaptics
import UIKit

/// What a moment feels like. Each one matches what's seen: a tick for a notch, a soft thud for landing.
@MainActor
final class Haptics {
  static let shared = Haptics()

  enum Moment {
    /// Passing a notch: a new choice under the finger, a row that changes places.
    case tick
    /// A swipe that will now do something, and one that won't after all.
    case arm, disarm
    /// Picking something up, and putting it down.
    case lift, land
    /// Something soft giving way, such as a pulled edge.
    case soft
    case success, warning, failure
  }

  /// Off when the person turns haptics off in Settings.
  var isOn = true

  private var engine: CHHapticEngine?
  private let selection = UISelectionFeedbackGenerator()
  private let result = UINotificationFeedbackGenerator()

  private init() {
    guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
    engine = try? CHHapticEngine()
    engine?.playsHapticsOnly = true
    engine?.isAutoShutdownEnabled = true
  }

  static func play(_ moment: Moment) { shared.play(moment) }

  func play(_ moment: Moment) {
    guard isOn else { return }
    switch moment {
    case .tick: selection.selectionChanged()
    case .arm: tap(0.85, sharpness: 0.75)
    case .disarm: tap(0.45, sharpness: 0.35)
    case .lift: tap(0.6, sharpness: 0.45)
    case .soft: tap(0.35, sharpness: 0.1)
    case .land: thud()
    case .success: result.notificationOccurred(.success)
    case .warning: result.notificationOccurred(.warning)
    case .failure: result.notificationOccurred(.error)
    }
  }

  private func tap(_ intensity: Float, sharpness: Float) {
    play([
      CHHapticEvent(
        eventType: .hapticTransient,
        parameters: [.init(parameterID: .hapticIntensity, value: intensity), .init(parameterID: .hapticSharpness, value: sharpness)],
        relativeTime: 0)
    ])
  }

  /// Something with weight coming to rest: a dull knock that fades, not a click.
  private func thud() {
    play([
      CHHapticEvent(
        eventType: .hapticTransient,
        parameters: [.init(parameterID: .hapticIntensity, value: 0.9), .init(parameterID: .hapticSharpness, value: 0.2)], relativeTime: 0),
      CHHapticEvent(
        eventType: .hapticContinuous,
        parameters: [
          .init(parameterID: .hapticIntensity, value: 0.35), .init(parameterID: .hapticSharpness, value: 0.05),
          .init(parameterID: .decayTime, value: 0.14), .init(parameterID: .sustained, value: 0),
        ], relativeTime: 0.01, duration: 0.14),
    ])
  }

  private func play(_ events: [CHHapticEvent]) {
    guard let engine else { return }
    do {
      try engine.start()
      try engine.makePlayer(with: CHHapticPattern(events: events, parameters: [])).start(atTime: CHHapticTimeImmediate)
    } catch {
      // A phone that's too busy or too hot to tap is no reason to interrupt anything.
    }
  }
}
