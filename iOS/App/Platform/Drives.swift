import AVFoundation
import Observation

/// Sticks, disks and cards that are connected to the iPhone or iPad right now.
@MainActor @Observable
final class Drives {
  struct Drive: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let available: Int64
    let total: Int64
  }

  static let shared = Drives()
  private(set) var all: [Drive] = []
  @ObservationIgnored private var watching: NSKeyValueObservation?

  private init() {
    #if DEBUG
    if Demo.has("-drives") {
      all = [Drive(id: "ssd", name: "Portable SSD", available: 612_000_000_000, total: 1_000_000_000_000), Drive(id: "stick", name: "USB Stick", available: 9_400_000_000, total: 64_000_000_000)]
      return
    }
    #endif
    // Made for recording films onto a drive, and the only thing in iOS that says what's connected.
    guard AVExternalStorageDeviceDiscoverySession.isSupported, let session = AVExternalStorageDeviceDiscoverySession.shared else { return }
    watching = session.observe(\.externalStorageDevices, options: [.initial, .new]) { session, _ in
      let found = session.externalStorageDevices.filter(\.isConnected).enumerated().map { index, device in
        Drive(
          id: device.uuid?.uuidString ?? "\(index)", name: device.displayName ?? String(localized: "External Drive"), available: Int64(device.freeSize),
          total: Int64(device.totalSize))
      }
      Task { @MainActor in Drives.shared.all = found }
    }
  }
}
