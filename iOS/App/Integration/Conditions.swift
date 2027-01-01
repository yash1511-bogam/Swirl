import CoreLocation
import Foundation
import Network
import NetworkExtension
import Observation
import TorrentEngine
import UIKit

/// Measures what the conditions ask about on an iPhone or iPad and tells the engine, which decides for every transfer:
/// the kind of network, the Wi-Fi's name where iOS tells it, the battery and the heat. iOS doesn't tell apps whether
/// they're roaming, and Swirl only works while it's open, so "only while nobody uses it" doesn't apply here.
///
/// Media downloads wait with the transfers, in the shared model (`ConditionFollower`).
@Observable
@MainActor
final class Conditions {
  typealias Reason = WaitReason

  /// What holds back every transfer now, from the engine, for the notice above the transfers.
  private(set) var reason: Reason?
  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let monitor = NWPathMonitor()
  /// The kind of network and the Wi-Fi's name as iOS tells them, which the page where networks are chosen shows too.
  private(set) var connection: ConnectionKind?
  private(set) var wifiName: String?
  /// Whether Swirl may know the location, which iOS wants before it tells the Wi-Fi's name.
  private(set) var networkNameAccess = CLAuthorizationStatus.notDetermined
  @ObservationIgnored private var reported: DeviceState?
  @ObservationIgnored private var lookup: Task<Void, Never>?
  @ObservationIgnored private var location: CLLocationManager?
  @ObservationIgnored private var hasReleasedHeld = false
  /// Told when the kind of network changes, for what depends on it beside the engine (BackgroundUploads).
  @ObservationIgnored var connectionChanged: (@MainActor (ConnectionKind?) -> Void)?
  #if DEBUG
  @ObservationIgnored private var pretended: Reason?
  #endif

  init(store: TorrentStore, settings: AppSettings) {
    self.store = store
    self.settings = settings
  }

  func start() {
    UIDevice.current.isBatteryMonitoringEnabled = true
    monitor.pathUpdateHandler = { [weak self] path in
      let kind = Self.kind(of: path)
      Task { @MainActor in
        guard let self else { return }
        if kind != self.connection {
          self.connection = kind
          // Another network may have another name.
          self.wifiName = nil
          self.lookUpWiFiName()
          self.connectionChanged?(kind)
        }
        self.measure()
      }
    }
    monitor.start(queue: .main)
    let names = [
      UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification, ProcessInfo.thermalStateDidChangeNotification,
      Notification.Name.NSProcessInfoPowerStateDidChange,
    ]
    for name in names {
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.measure() }
      }
    }
    // After the question about the location, and whenever the person comes back, the Wi-Fi may tell its name.
    NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.refreshNetworkNameAccess()
        self?.lookUpWiFiName()
      }
    }
    refreshNetworkNameAccess()
    observe()
    measure()
  }

  /// The kind of network a path goes over.
  private nonisolated static func kind(of path: NWPath) -> ConnectionKind {
    guard path.status == .satisfied else { return .offline }
    if path.usesInterfaceType(.wifi) { return .wifi }
    if path.usesInterfaceType(.cellular) { return .cellular }
    if path.usesInterfaceType(.wiredEthernet) { return .wired }
    return .other
  }

  private func observe() {
    withObservationTracking {
      _ = settings.queue.conditions
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.refreshNetworkNameAccess()
        self?.lookUpWiFiName()
        self?.observe()
      }
    }
  }

  #if DEBUG
  func pretend(_ reason: Reason) {
    pretended = reason
    self.reason = reason
  }
  #endif

  /// Follows what the engine decided, with every update.
  func check() {
    #if DEBUG
    if let pretended {
      if reason != pretended { reason = pretended }
      return
    }
    #endif
    guard store.hasLoaded, !store.isShowingSamples else { return }
    releaseTransfersHeldBefore()
    // This device's own engine, also while a paired server's transfers are shown: the conditions are this device's.
    let new = store.localUpdate?.statistics.waiting
    if new != reason { reason = new }
  }

  /// Before the engine decided, transfers that waited were paused, and remembered here. They go on now, since the engine
  /// holds them back by itself while it has to. Not while a server is shown, which would be asked to resume them instead.
  private func releaseTransfersHeldBefore() {
    guard !hasReleasedHeld, store.remote == nil else { return }
    hasReleasedHeld = true
    let defaults = UserDefaults.standard
    guard let held = defaults.stringArray(forKey: "heldTransfers"), !held.isEmpty else { return }
    defaults.removeObject(forKey: "heldTransfers")
    store.resume(held.map(TorrentID.init(rawValue:)))
  }

  /// Reads how the device is now, and tells the engine if anything changed.
  private func measure() {
    let device = UIDevice.current
    var state = DeviceState(connection: connection, heat: DeviceHeat(ProcessInfo.processInfo.thermalState))
    // Low Power Mode, in which the DHT only asks (BEP 43).
    state.isSavingPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    switch device.batteryState {
    case .charging, .full: state.isCharging = true
    case .unplugged: state.isCharging = false
    case .unknown: break
    @unknown default: break
    }
    if device.batteryLevel >= 0 { state.batteryLevel = Double(device.batteryLevel) }
    if connection == .wifi { state.wifiName = wifiName }
    guard state != reported else { return }
    reported = state
    store.reportDevice(state)
  }

  // MARK: The Wi-Fi's name

  /// Whether the conditions ask about the Wi-Fi's name. Only then is it looked up, since iOS wants permission for it.
  private var needsWiFiName: Bool {
    let conditions = settings.queue.conditions
    return !conditions.onlyNetworks.isEmpty || !conditions.avoidedNetworks.isEmpty
  }

  private func lookUpWiFiName() {
    guard connection == .wifi, needsWiFiName else {
      if wifiName != nil {
        wifiName = nil
        measure()
      }
      return
    }
    guard lookup == nil else { return }
    lookup = Task { [weak self] in
      let name = await Self.currentWiFiName()
      guard let self else { return }
      self.lookup = nil
      if name != self.wifiName {
        self.wifiName = name
        self.measure()
      }
    }
  }

  /// iOS only tells the name to an app that may know where the device is, and that has Apple's permission to ask
  /// ("Access Wi-Fi Information"). Without either, it's nil, and transfers wait while the conditions ask about names.
  private nonisolated static func currentWiFiName() async -> String? {
    await NEHotspotNetwork.fetchCurrent()?.ssid
  }

  /// Whether iOS would tell the Wi-Fi's name, as far as the location goes.
  var mayTellWiFiName: Bool { networkNameAccess == .authorizedWhenInUse || networkNameAccess == .authorizedAlways }

  /// Asks for the permission that iOS wants before it tells the Wi-Fi's name, from the page where names are chosen, which
  /// says why. Only once the conditions name networks: nothing else needs the location.
  func requestNetworkNameAccess() {
    guard needsWiFiName else { return }
    let manager = locationManager
    if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() } else { lookUpWiFiName() }
    refreshNetworkNameAccess()
  }

  private var locationManager: CLLocationManager {
    if let location { return location }
    let manager = CLLocationManager()
    location = manager
    return manager
  }

  /// Reading it never asks anything; the answer to the question arrives when Swirl is active again. Not even read before
  /// the conditions name networks.
  private func refreshNetworkNameAccess() {
    guard needsWiFiName || location != nil else { return }
    let status = locationManager.authorizationStatus
    if status != networkNameAccess { networkNameAccess = status }
  }
}
