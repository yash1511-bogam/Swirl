import Foundation
import Observation
import TorrentEngine
import UIKit

/// Keeps the screen from locking while Swirl is open and something moves, if the person wants that, and while something
/// plays full screen. The screen is all that iOS lets an app keep awake: once Swirl isn't on screen, iOS decides how long
/// transfers go on.
@MainActor
final class ScreenAwake {
  /// Something plays full screen, and the screen is to stay on for it.
  var isPlaying = false { didSet { apply() } }

  /// What moves. Web downloads and other work can come in with its `watch`, once it has started.
  private(set) var work: WorkMonitor?
  private var settings: AppSettings?
  /// Goes up whenever watching starts again, so that only the newest watch carries on.
  private var generation = 0
  private var observers: [any NSObjectProtocol] = []

  func start(store: TorrentStore, settings: AppSettings) {
    guard work == nil else { return }
    let work = WorkMonitor(store: store)
    self.work = work
    self.settings = settings
    // Without it, UIKit doesn't say how full the battery is.
    UIDevice.current.isBatteryMonitoringEnabled = true
    for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
      observers.append(
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.apply() }
        })
    }
    work.start()
    observe()
  }

  private func observe() {
    guard let work, let settings else { return }
    generation += 1
    let current = generation
    withObservationTracking {
      _ = work.state
      _ = settings.keepAwake
      _ = settings.keepAwakeBatteryLevel
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.generation == current else { return }
        self.observe()
      }
    }
    apply()
  }

  /// While the app isn't in front, iOS doesn't look at this, so it can stay as it is until it's back.
  private func apply() {
    var isNeeded = isPlaying
    if !isNeeded, let work, let settings {
      isNeeded = settings.keepAwake.holds(work.state, power: .device, batteryLevel: settings.keepAwakeBatteryLevel)
    }
    if UIApplication.shared.isIdleTimerDisabled != isNeeded { UIApplication.shared.isIdleTimerDisabled = isNeeded }
  }
}

extension PowerState {
  /// This device's battery, as UIKit says it. It only knows once battery monitoring is on.
  @MainActor static var device: PowerState {
    let device = UIDevice.current
    let level = device.batteryLevel < 0 ? nil : Int((device.batteryLevel * 100).rounded())
    switch device.batteryState {
    case .unplugged: return PowerState(hasBattery: true, isOnBattery: true, batteryLevel: level)
    case .charging, .full: return PowerState(hasBattery: true, isOnBattery: false, batteryLevel: level)
    // The simulator has no battery.
    case .unknown: return .mains
    @unknown default: return .mains
    }
  }
}
