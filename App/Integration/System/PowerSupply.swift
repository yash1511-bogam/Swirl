import Foundation
import IOKit.ps
import Observation
import TorrentEngine

/// Where the Mac's power comes from: the mains, its battery or a UPS, and how full that is. macOS says whenever any of it
/// changes, so whatever depends on the battery follows at once, without asking again and again.
@MainActor
@Observable
final class PowerSupply {
  static let shared = PowerSupply()

  private(set) var state: PowerState
  @ObservationIgnored private var source: CFRunLoopSource?

  private init() {
    state = Self.read()
    // Called on the run loop it's added to, the main one, when a source comes or goes, or how full it is changes.
    source = IOPSNotificationCreateRunLoopSource({ _ in MainActor.assumeIsolated { PowerSupply.shared.refresh() } }, nil)?.takeRetainedValue()
    if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
  }

  /// Reads it again, such as after waking up, when what changed during sleep may not have been said yet.
  func refresh() {
    let new = Self.read()
    if new != state { state = new }
  }

  /// How it is now, from IOKit's power sources. A Mac without a battery has none of them, or only a UPS.
  private nonisolated static func read() -> PowerState {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue()
    else { return .mains }
    var providing: String?
    if let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() { providing = type as String }
    let isOnBattery = providing == kIOPMBatteryPowerKey || providing == kIOPMUPSPowerKey
    var hasBattery = false
    var running: [Int] = [], others: [Int] = []
    for source in sources as [CFTypeRef] {
      guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
        description[kIOPSIsPresentKey] as? Bool != false
      else { continue }
      let type = description[kIOPSTypeKey] as? String
      guard type == kIOPSInternalBatteryType || type == kIOPSUPSType else { continue }
      hasBattery = true
      guard let current = description[kIOPSCurrentCapacityKey] as? Int, let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0
      else { continue }
      let level = current * 100 / maximum
      if description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue { running.append(level) } else { others.append(level) }
    }
    // On battery, what's left of the one it runs on; plugged in, of the emptiest.
    let level = isOnBattery ? running.min() ?? others.min() : (running + others).min()
    return PowerState(hasBattery: hasBattery, isOnBattery: isOnBattery && hasBattery, batteryLevel: level)
  }
}
