#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#else
import Darwin
#endif
#if os(macOS)
import IOKit
#endif
import Foundation
import Synchronization

/// One drive, as the system tells it apart: by the device number of the volume a folder is on.
final class Drive: Sendable {
  let id: UInt64
  /// Everything that's written to it or read from it runs here, one thing after another, on a thread of its own.
  let queue: DispatchQueue
  /// Whether the system says that it spins. Writes are then collected longer, and what waits goes out in the order of its
  /// place on it.
  let isRotational: Bool

  init(id: UInt64, isRotational: Bool) {
    self.id = id
    self.isRotational = isRotational
    queue = DispatchQueue(label: "Swirl.drive.\(id)", qos: .utility)
  }
}

/// One queue per drive. Every transfer's storage runs on the queue of the drive its folder is on, so a slow USB drive
/// only holds up what's on it, and blocking writes and syncs never take a thread from the pool that the controllers and
/// the network share.
final class DiskScheduler: Sendable {
  static let shared = DiskScheduler()

  private let drives = Mutex<[UInt64: Drive]>([:])
  private let spaces = Mutex<[UInt64: (space: DriveSpace, at: ContinuousClock.Instant)]>([:])
  private let identify: @Sendable (URL) -> UInt64
  private let spins: @Sendable (URL) -> Bool
  private let measure: @Sendable (URL) -> DriveSpace?
  /// Moves between drives: long work that mustn't wait behind the writes of a drive, nor hold them up.
  let bulk = DispatchQueue(label: "Swirl.drive.moves", qos: .utility)

  /// - Parameters:
  ///   - identify: Which drive a folder is on. Tests give two folders on the same drive different ones.
  ///   - spins: Whether that drive spins.
  ///   - measure: How much room the drive of a folder has.
  init(
    identify: @escaping @Sendable (URL) -> UInt64 = DiskScheduler.device(of:), spins: @escaping @Sendable (URL) -> Bool = DiskScheduler.isRotational(_:),
    measure: @escaping @Sendable (URL) -> DriveSpace? = DriveSpace.of(_:)
  ) {
    self.identify = identify
    self.spins = spins
    self.measure = measure
  }

  /// The drive a folder is on, also one that doesn't exist yet.
  func drive(for folder: URL) -> Drive {
    let id = identify(folder)
    if let known = drives.withLock({ $0[id] }) { return known }
    // Asking the system can take a moment, so it's done outside the lock. Whoever comes first keeps theirs.
    let new = Drive(id: id, isRotational: spins(folder))
    return drives.withLock { drives in
      if let known = drives[id] { return known }
      drives[id] = new
      return new
    }
  }

  /// A new executor for one storage, on the queue of the drive its folder is on.
  func executor(for folder: URL) -> StorageExecutor { StorageExecutor(drive: drive(for: folder), scheduler: self) }

  /// How much room a folder's drive has, asked at most every two seconds, so that the queue can ask for every transfer.
  func space(for folder: URL) -> DriveSpace? {
    let id = identify(folder), now = ContinuousClock.now
    if let known = spaces.withLock({ $0[id] }), now - known.at < .seconds(2) { return known.space }
    guard let space = measure(folder) else { return nil }
    spaces.withLock { $0[id] = (space, now) }
    return space
  }

  /// Forgets what was said about room, after something was written or deleted that makes a difference.
  func spaceChanged(for folder: URL) {
    let id = identify(folder)
    spaces.withLock { _ = $0.removeValue(forKey: id) }
  }

  /// Runs long work, such as copying files to another drive, on the queue for moves, and waits for it.
  func moving<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in bulk.async { continuation.resume(returning: work()) } }
  }

  // MARK: What the system says

  /// The device number of the volume a folder is on, or of the nearest folder above it that exists.
  static func device(of url: URL) -> UInt64 {
    var path = url.standardizedFileURL.path
    while true {
      var details = stat()
      if stat(path, &details) == 0 { return UInt64(truncatingIfNeeded: details.st_dev) }
      let parent = (path as NSString).deletingLastPathComponent
      guard !parent.isEmpty, parent != path else { return 0 }
      path = parent
    }
  }

  /// Whether the system says that the drive a folder is on spins. Where it doesn't say, as on iPhones and for many USB
  /// cases, it's taken as one that doesn't.
  static func isRotational(_ url: URL) -> Bool {
    #if os(macOS)
    var details = statfs()
    guard statfs(existing(url).path, &details) == 0 else { return false }
    let device = withUnsafeBytes(of: &details.f_mntfromname) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    guard device.hasPrefix("/dev/disk") else { return false }
    return mediumIsRotational(bsdName: String(device.dropFirst("/dev/".count))) ?? false
    #elseif os(Android) || os(Linux)
    var details = stat()
    guard stat(existing(url).path, &details) == 0 else { return false }
    // Linux keeps the major number in bits 8 to 19 and above 32, the minor one in the rest.
    let dev = UInt64(truncatingIfNeeded: details.st_dev)
    let major = ((dev >> 8) & 0xfff) | ((dev >> 32) & ~UInt64(0xfff))
    let minor = (dev & 0xff) | ((dev >> 12) & ~UInt64(0xff))
    // A partition has no queue of its own; its disk's is one folder up.
    for path in ["/sys/dev/block/\(major):\(minor)/queue/rotational", "/sys/dev/block/\(major):\(minor)/../queue/rotational"] {
      if let text = try? String(contentsOfFile: path, encoding: .utf8) { return text.trimmingCharacters(in: .whitespacesAndNewlines) == "1" }
    }
    return false
    #else
    return false
    #endif
  }

  /// The folder itself, or the nearest one above it that exists.
  static func existing(_ url: URL) -> URL {
    var url = url.standardizedFileURL
    while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url = url.deletingLastPathComponent() }
    return url
  }

  #if os(macOS)
  /// Looks for what the drive under a volume says about its medium, from the volume up to the device.
  private static func mediumIsRotational(bsdName: String) -> Bool? {
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else { return nil }
    var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    // A volume of a container sits a few levels above the device that has the answer.
    for _ in 0..<24 where entry != 0 {
      if let value = IORegistryEntryCreateCFProperty(entry, "Device Characteristics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
        let medium = (value as? NSDictionary)?["Medium Type"] as? String
      {
        IOObjectRelease(entry)
        return medium == "Rotational"
      }
      var parent: io_registry_entry_t = 0
      let found = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
      IOObjectRelease(entry)
      entry = found == KERN_SUCCESS ? parent : 0
    }
    if entry != 0 { IOObjectRelease(entry) }
    return nil
  }
  #endif
}

/// How much room a drive has, as the system says.
struct DriveSpace: Sendable, Hashable {
  /// What can be used: on Apple's systems what's free for important files, which includes what the system would clear.
  var free: Int64
  var total: Int64
  /// The volume's name, or the folder's where there's none.
  var name: String
  var isReadOnly: Bool

  static func of(_ folder: URL) -> DriveSpace? {
    let url = DiskScheduler.existing(folder)
    #if canImport(Darwin)
    let keys: Set<URLResourceKey> = [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeLocalizedNameKey, .volumeIsReadOnlyKey,
    ]
    // A new URL every time, so that nothing that was cached is said again.
    if let values = try? URL(filePath: url.path).resourceValues(forKeys: keys), let total = values.volumeTotalCapacity {
      // Some drives only say what's free, and nothing for important files.
      let important = values.volumeAvailableCapacityForImportantUsage ?? 0
      let free = important > 0 ? important : Int64(values.volumeAvailableCapacity ?? 0)
      return DriveSpace(free: free, total: Int64(total), name: values.volumeLocalizedName ?? url.lastPathComponent, isReadOnly: values.volumeIsReadOnly ?? false)
    }
    var details = statfs()
    guard statfs(url.path, &details) == 0 else { return nil }
    let block = Int64(details.f_bsize)
    return DriveSpace(
      free: Int64(details.f_bavail) * block, total: Int64(details.f_blocks) * block, name: url.lastPathComponent,
      isReadOnly: details.f_flags & UInt32(MNT_RDONLY) != 0)
    #else
    var details = statvfs()
    guard statvfs(url.path, &details) == 0 else { return nil }
    let block = Int64(details.f_frsize)
    return DriveSpace(
      free: Int64(details.f_bavail) * block, total: Int64(details.f_blocks) * block, name: url.lastPathComponent,
      isReadOnly: details.f_flag & UInt(ST_RDONLY) != 0)
    #endif
  }
}

/// The executor of one transfer's storage. Its jobs run one after another on the queue of the drive its folder is on, a
/// few at a time, so that the others on the same drive get their turns in between. When the folder moves to another
/// drive, the next turn is on that drive's queue: there's never more than one turn at a time.
final class StorageExecutor: SerialExecutor {
  private struct State {
    var jobs: [UnownedJob] = []
    var isScheduled = false
    var drive: Drive
  }

  private let state: Mutex<State>
  let scheduler: DiskScheduler
  /// How many jobs run in one turn.
  private static let turn = 16

  init(drive: Drive, scheduler: DiskScheduler) {
    state = Mutex(State(drive: drive))
    self.scheduler = scheduler
  }

  var drive: Drive { state.withLock { $0.drive } }

  /// The storage's folder is somewhere else now, maybe on another drive.
  func follow(_ folder: URL) {
    let drive = scheduler.drive(for: folder)
    state.withLock { $0.drive = drive }
  }

  func enqueue(_ job: consuming ExecutorJob) {
    let job = UnownedJob(job)
    let queue = state.withLock { state -> DispatchQueue? in
      state.jobs.append(job)
      guard !state.isScheduled else { return nil }
      state.isScheduled = true
      return state.drive.queue
    }
    queue?.async { self.runTurn() }
  }

  private func runTurn() {
    let jobs = state.withLock { state -> [UnownedJob] in
      let taken = Array(state.jobs.prefix(Self.turn))
      state.jobs.removeFirst(taken.count)
      return taken
    }
    for job in jobs { job.runSynchronously(on: asUnownedSerialExecutor()) }
    let queue = state.withLock { state -> DispatchQueue? in
      guard !state.jobs.isEmpty else {
        state.isScheduled = false
        return nil
      }
      return state.drive.queue
    }
    queue?.async { self.runTurn() }
  }
}
