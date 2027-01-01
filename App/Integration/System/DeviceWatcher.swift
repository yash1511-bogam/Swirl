import AppKit
import CoreLocation
import CoreWLAN
import IOKit
import Network
import Observation
import TorrentEngine

/// Measures what the conditions ask about on this Mac and tells the engine, which decides for every transfer: the kind of
/// network and the Wi-Fi's name, the power and the battery (`PowerSupply`), the heat, and how long nobody used the
/// keyboard, mouse or trackpad. A Mac doesn't roam.
///
/// The Wi-Fi's name is only read while the conditions ask about it, since macOS wants permission to know the location for
/// it, and the time without use only while transfers wait for it, since that's looked at every few seconds.
@MainActor
@Observable
final class DeviceWatcher {
  /// Whether macOS tells Swirl the Wi-Fi's name. The conditions' page asks for it with `requestNetworkNameAccess`.
  private(set) var mayTellWiFiName = false

  @ObservationIgnored private let store: TorrentStore
  @ObservationIgnored private let settings: AppSettings
  @ObservationIgnored private let power = PowerSupply.shared
  @ObservationIgnored private let monitor = NWPathMonitor()
  @ObservationIgnored private var connection: ConnectionKind?
  @ObservationIgnored private var idleSince: Date?
  @ObservationIgnored private var reported: DeviceState?
  @ObservationIgnored private var polling: Task<Void, Never>?
  @ObservationIgnored private var location: CLLocationManager?
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []
  @ObservationIgnored private var isRunning = false
  /// Goes up whenever watching starts again, so that only the newest watch carries on.
  @ObservationIgnored private var generation = 0

  /// How often the time without use is read while transfers wait for it.
  private static let idleCheck: Duration = .seconds(5)

  init(store: TorrentStore, settings: AppSettings) {
    self.store = store
    self.settings = settings
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    monitor.pathUpdateHandler = { [weak self] path in
      let kind = Self.kind(of: path)
      Task { @MainActor in
        guard let self, self.isRunning else { return }
        self.connection = kind
        self.measure()
      }
    }
    monitor.start(queue: .main)
    observers.append(
      NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.measure() }
      })
    observers.append(
      NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.measure() }
      })
    // After sleep, someone is back, and after the question about the location, macOS may tell the Wi-Fi's name.
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      observers.append(
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.measure() }
        })
    }
    observers.append(
      NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.measure() }
      })
    observe()
  }

  func stop() {
    guard isRunning else { return }
    isRunning = false
    generation += 1
    monitor.cancel()
    polling?.cancel()
    polling = nil
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    observers = []
  }

  /// Measures again whenever the power or the conditions change.
  private func observe() {
    generation += 1
    let current = generation
    withObservationTracking {
      _ = power.state
      _ = settings.queue.conditions
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in
        guard let self, self.isRunning, self.generation == current else { return }
        self.observe()
      }
    }
    measure()
  }

  /// Reads how the Mac is now, and tells the engine if anything changed.
  private func measure() {
    guard isRunning else { return }
    let conditions = settings.queue.conditions
    let supply = power.state
    var state = DeviceState(connection: connection, heat: DeviceHeat(ProcessInfo.processInfo.thermalState))
    // Low Power Mode, in which the DHT only asks (BEP 43).
    state.isSavingPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    // A Mac without a battery is always plugged in.
    state.isCharging = !supply.isOnBattery
    state.batteryLevel = supply.batteryLevel.map { Double($0) / 100 }
    let asksForName = !conditions.onlyNetworks.isEmpty || !conditions.avoidedNetworks.isEmpty
    if connection == .wifi, asksForName { state.wifiName = CWWiFiClient.shared().interface()?.ssid() }
    let manager = location ?? CLLocationManager()
    location = manager
    let allowed = Self.isLocationAllowed(manager)
    if allowed != mayTellWiFiName { mayTellWiFiName = allowed }
    if conditions.idleSeconds != nil {
      startPolling()
      if let seconds = Self.idleSeconds() {
        let since = Date().addingTimeInterval(-seconds.rounded(.down))
        // The clock of the reading moves a little, which isn't new use.
        if idleSince.map({ abs($0.timeIntervalSince(since)) > 2 }) ?? true { idleSince = since }
        state.idleSince = idleSince
      }
    } else {
      polling?.cancel()
      polling = nil
      idleSince = nil
    }
    guard state != reported else { return }
    reported = state
    store.reportDevice(state)
  }

  private func startPolling() {
    guard polling == nil else { return }
    polling = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: Self.idleCheck)
        guard !Task.isCancelled, let self else { return }
        self.measure()
      }
    }
  }

  /// Asks for the permission that macOS wants before it tells the Wi-Fi's name, from the page where names are chosen.
  func requestNetworkNameAccess() {
    let manager = location ?? CLLocationManager()
    location = manager
    if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    measure()
  }

  // MARK: Reading

  private nonisolated static func kind(of path: NWPath) -> ConnectionKind {
    guard path.status == .satisfied else { return .offline }
    if path.usesInterfaceType(.wifi) { return .wifi }
    if path.usesInterfaceType(.wiredEthernet) { return .wired }
    if path.usesInterfaceType(.cellular) { return .cellular }
    return .other
  }

  private static func isLocationAllowed(_ manager: CLLocationManager) -> Bool {
    // Always, or while in use, which newer versions of macOS say as well.
    let status = manager.authorizationStatus
    return status == .authorizedAlways || status.rawValue == 4
  }

  /// How long nobody used the keyboard, mouse or trackpad, from the HID system's own count, which doesn't need any
  /// permission.
  private static func idleSeconds() -> TimeInterval? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
      return nil
    }
    // Nanoseconds, as a number or, on some Macs, as eight bytes.
    if let number = value as? NSNumber { return number.doubleValue / 1_000_000_000 }
    if let data = value as? Data, data.count >= 8 { return Double(data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }) / 1_000_000_000 }
    return nil
  }
}
