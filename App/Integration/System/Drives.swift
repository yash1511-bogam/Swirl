import AppKit
import DiskArbitration
import Observation

/// Sticks, disks and cards that are connected to the Mac right now, apart from the disk that downloads go to.
@MainActor @Observable
final class Drives {
  struct Drive: Identifiable, Equatable {
    let url: URL
    let name: String
    let available: Int64
    let total: Int64
    var id: URL { url }
  }

  static let shared = Drives()
  private(set) var all: [Drive] = []

  private init() {
    refresh()
    for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Drives.shared.refresh() } }
    }
  }

  func refresh() {
    #if DEBUG
    // Pictures for the stores don't show what's connected to the Mac they're taken on.
    if SampleDrive.isForStores { return }
    if CommandLine.arguments.contains("-drives") {
      return all = [
        Drive(url: URL(filePath: "/Volumes/Portable SSD"), name: "Portable SSD", available: 612_000_000_000, total: 1_000_000_000_000),
        Drive(url: URL(filePath: "/Volumes/USB Stick"), name: "USB Stick", available: 9_400_000_000, total: 64_000_000_000),
      ]
    }
    #endif
    let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
    let found = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
    all = found.compactMap { url in
      guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsLocal == true, values.volumeIsInternal != true, let total = values.volumeTotalCapacity, total > 0,
        !Self.isImage(url)
      else { return nil }
      return Drive(url: url, name: values.volumeName ?? url.lastPathComponent, available: Int64(values.volumeAvailableCapacity ?? 0), total: Int64(total))
    }
  }

  /// An opened .dmg looks like a disk as well, but nothing is connected.
  private static func isImage(_ url: URL) -> Bool {
    guard let session = DASessionCreate(nil), let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL), let about = DADiskCopyDescription(disk) as? [CFString: Any]
    else { return false }
    return about[kDADiskDescriptionDeviceProtocolKey] as? String == "Virtual Interface"
  }
}
