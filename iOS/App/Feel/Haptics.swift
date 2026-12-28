import CoreHaptics
import SwiftUI
import UIKit

/// Plays what `HapticPlan` decides.
///
/// It uses the system's feedback generators rather than an engine of its own: they follow the phone's System
/// Haptics setting, which Core Haptics doesn't, and they're quiet in calls and while recording.
@MainActor
final class Haptics {
  static let shared = Haptics()

  /// An iPad, for one, can't vibrate, and then there's nothing to set up either.
  static let isAvailable: Bool = {
    #if DEBUG
    if Demo.isOn { return true }
    #endif
    return CHHapticEngine.capabilitiesForHardware().supportsHaptics
  }()

  private(set) var plan = HapticPlan()
  private var generators: [UIImpactFeedbackGenerator.FeedbackStyle: UIImpactFeedbackGenerator] = [:]
  private let ending = UINotificationFeedbackGenerator()
  private var lastPrepared = Date.distantPast

  func configure(isOn: Bool, strength: HapticStrength, kinds: Set<HapticKind>) {
    plan.isOn = isOn
    plan.strength = strength
    plan.kinds = kinds
  }

  static func play(_ moment: HapticMoment) { shared.play(moment) }

  /// Wakes the motor when a finger comes down, so that what follows is on time.
  static func prepare() { shared.prepare() }

  private func prepare() {
    // Generators stay ready for a second or two.
    guard Self.isAvailable, plan.isOn, Date.now.timeIntervalSince(lastPrepared) > 1 else { return }
    lastPrepared = .now
    for style in [UIImpactFeedbackGenerator.FeedbackStyle.light, .rigid, .medium, .soft] { generator(style).prepare() }
    if plan.kinds.contains(.results) { ending.prepare() }
  }

  private func play(_ moment: HapticMoment) {
    guard Self.isAvailable else { return }
    switch plan.decide(moment, at: now, isInFront: isInFront) {
    case .nothing: break
    case .now: perform(moment, plan.strength)
    case .gather(let time):
      Task {
        try? await Task.sleep(for: .seconds(max(time - now, 0)))
        if let moment = plan.result(at: now, isInFront: isInFront) { perform(moment, plan.strength) }
      }
    }
  }

  /// For trying things out in Settings, where it's felt even if its kind is off.
  func sample(_ moments: [HapticMoment], strength: HapticStrength? = nil) {
    guard Self.isAvailable, isInFront else { return }
    Task {
      for (index, moment) in moments.enumerated() {
        if index > 0 { try? await Task.sleep(for: .milliseconds(260)) }
        perform(moment, strength ?? plan.strength)
      }
    }
  }

  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private var isInFront: Bool { UIApplication.shared.applicationState == .active }

  // MARK: What each one feels like

  private func perform(_ moment: HapticMoment, _ strength: HapticStrength) {
    switch moment {
    case .tick, .shift: tap(.light, 0.8, strength)
    case .arm: tap(.rigid, 0.85, strength)
    case .disarm: tap(.soft, 0.55, strength)
    case .lift: tap(.medium, 0.6, strength)
    case .land: tap(.heavy, 0.65, strength)
    case .success: end(.success, [(0, 0.6), (0.12, 1)], strength)
    case .warning: end(.warning, [(0, 1), (0.16, 0.6)], strength)
    case .failure: end(.error, [(0, 0.8), (0.09, 0.8), (0.18, 1)], strength)
    }
  }

  private func tap(_ style: UIImpactFeedbackGenerator.FeedbackStyle, _ intensity: Double, _ strength: HapticStrength) {
    generator(style).impactOccurred(intensity: strength.scaled(intensity))
  }

  /// The system's own pattern, which has only one strength. The other two follow its rhythm.
  private func end(_ type: UINotificationFeedbackGenerator.FeedbackType, _ taps: [(delay: Double, intensity: Double)], _ strength: HapticStrength) {
    guard strength != .standard else { return ending.notificationOccurred(type) }
    let style: UIImpactFeedbackGenerator.FeedbackStyle = strength == .strong ? .heavy : .light
    Task {
      var passed = 0.0
      for (delay, intensity) in taps {
        if delay > passed { try? await Task.sleep(for: .seconds(delay - passed)) }
        passed = delay
        tap(style, intensity, strength)
      }
    }
  }

  private func generator(_ style: UIImpactFeedbackGenerator.FeedbackStyle) -> UIImpactFeedbackGenerator {
    if let made = generators[style] { return made }
    let made = UIImpactFeedbackGenerator(style: style)
    generators[style] = made
    return made
  }
}
