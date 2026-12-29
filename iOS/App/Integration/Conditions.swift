import Foundation
import Network
import Observation
import TorrentEngine
import UIKit

/// Holds transfers back while the phone is on mobile data or low on battery, if the person wants that, and
/// lets the same ones carry on afterwards.
@Observable
@MainActor
final class Conditions {
  enum Reason { case mobileData, lowBattery }

  private(set) var reason: Reason?
  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private let phone: PhoneSettings
  @ObservationIgnored private let monitor = NWPathMonitor()
  @ObservationIgnored private var isOnMobileData = false
  /// Only what was moving when it was held back. What the person paused stays paused.
  @ObservationIgnored private var held: [String] {
    get { UserDefaults.standard.stringArray(forKey: "heldTransfers") ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: "heldTransfers") }
  }

  @ObservationIgnored private var heldMedia: Set<String> {
    get { Set(UserDefaults.standard.stringArray(forKey: "heldMedia") ?? []) }
    set { UserDefaults.standard.set(Array(newValue), forKey: "heldMedia") }
  }

  init(store: TorrentStore, phone: PhoneSettings) {
    self.store = store
    self.phone = phone
  }

  func start() {
    UIDevice.current.isBatteryMonitoringEnabled = true
    monitor.pathUpdateHandler = { [weak self] path in
      let isMobile = path.status == .satisfied && path.usesInterfaceType(.cellular)
      Task { @MainActor in
        self?.isOnMobileData = isMobile
        self?.check()
      }
    }
    monitor.start(queue: .main)
    for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.check() }
      }
    }
    observe()
  }

  private func observe() {
    withObservationTracking {
      _ = phone.usesMobileData
      _ = phone.pausesOnLowBattery
      _ = store.hasLoaded
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.check()
        self?.observe()
      }
    }
  }

  private var isLowOnBattery: Bool {
    let device = UIDevice.current
    return device.batteryState == .unplugged && device.batteryLevel >= 0 && device.batteryLevel <= 0.2
  }

  #if DEBUG
  func pretend(_ reason: Reason) { self.reason = reason }
  #endif

  func check() {
    guard store.hasLoaded, !store.isShowingSamples else { return }
    let new: Reason? = !phone.usesMobileData && isOnMobileData ? .mobileData : phone.pausesOnLowBattery && isLowOnBattery ? .lowBattery : nil
    if new != reason { reason = new }
    if new != nil {
      hold()
    } else if !held.isEmpty || !heldMedia.isEmpty {
      store.resume(held.map(TorrentID.init(rawValue:)))
      for id in heldMedia { store.media?.resume(id) }
      held = []
      heldMedia = []
    }
  }

  /// Stops whatever moves, also what was only just added.
  private func hold() {
    let moving = store.torrents.filter { [.downloading, .fetchingMetadata, .seeding, .queuedForDownload, .queuedForSeeding].contains($0.activity) }.map(\.id)
    if !moving.isEmpty {
      held = Array(Set(held).union(moving.map(\.rawValue)))
      store.pause(moving)
    }
    for item in store.media?.items ?? [] where item.isActive {
      heldMedia.insert(item.id)
      store.media?.pause(item.id)
    }
  }
}
