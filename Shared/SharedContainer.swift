import Foundation

/// The folder Swirl and its widget extension share, in the person's own Application Support.
///
/// On iPhone and iPad it's their App Group's. On the Mac each of them runs in a sandbox of its own, and an
/// App Group would need a paid signing certificate. Both instead have an entitlement for this one folder,
/// which other sandboxed apps can't open.
enum SharedFolder {
  #if os(macOS)
  /// Named after the app, whichever of the two is asking.
  private static let name = (Bundle.main.bundleIdentifier ?? "Swirl").replacing(".widget-extension", with: "").replacing(".share-extension", with: "")
    .replacing(".safari-extension", with: "")

  /// Not `URL.applicationSupportDirectory`: in a sandbox that's inside the process's own container.
  static let url: URL = {
    let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    let folder = URL(filePath: home, directoryHint: .isDirectory)
      .appending(path: "Library/Application Support/\(name)", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return folder
  }()
  #else
  static let group = "group.app.bitrig.swirl"
  static let url: URL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) ?? .cachesDirectory
  #endif

  static var isAvailable: Bool { access(url.path, R_OK | W_OK) == 0 }

  /// A file's contents, unless it's larger than it may be: then it's damaged, or isn't what it says, and isn't read at all.
  static func data(at url: URL, limit: Int) -> Data? {
    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= limit else { return nil }
    return try? Data(contentsOf: url)
  }
}

/// The transfer summary that widgets, controls and Shortcuts read.
/// The app writes it; extensions only read it (and make optimistic edits).
struct SharedTransferState: Codable, Sendable, Hashable {
  struct Transfer: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    var progress: Double
    var downloadRate: Double
    var uploadRate: Double
    var eta: Double?
    var activity: String
    var isPaused: Bool
    var isComplete: Bool
    /// A video or music from the web, rather than a torrent. Not in what an older version wrote.
    var isMedia: Bool?

    /// Opens it in the app.
    var link: URL { URL(string: isMedia == true ? "swirl://media" : "swirl://transfer/\(id)") ?? URL(string: "swirl://open")! }

    /// Where it will be if it goes on as it does now. It isn't there before the app says so.
    func advanced(by seconds: TimeInterval) -> Transfer {
      guard !isPaused, !isComplete, activity == "downloading", let eta, eta > 0 else { return self }
      var next = self
      next.progress = min(progress + (1 - progress) * min(seconds / eta, 1), max(progress, 0.99))
      next.eta = max(eta - seconds, 1)
      return next
    }
  }

  static let version = 1
  var version = SharedTransferState.version
  var updated = Date()
  var downloadRate: Double = 0
  var uploadRate: Double = 0
  var activeCount = 0
  var downloadingCount = 0
  var seedingCount = 0
  var queuedCount = 0
  var pausedCount = 0
  var completedCount = 0
  var totalCount = 0
  var overallProgress: Double?
  var alternativeSpeeds = false
  var sessionDownloaded: Int64 = 0
  var sessionUploaded: Int64 = 0
  var appIsRunning = false
  var transfers: [Transfer] = []
  var recentlyCompleted: [Transfer] = []
  /// A paired server's summary that isn't current any more: when it was last known to be the server's (SharedServers.swift).
  var asOf: Date?

  static let fileName = "TransferState.json"

  static func read() -> SharedTransferState? {
    let url = SharedFolder.url.appending(path: fileName)
    guard let data = SharedFolder.data(at: url, limit: 4 << 20),
      let state = try? JSONDecoder().decode(SharedTransferState.self, from: data),
      state.version == version
    else { return nil }
    return state
  }

  /// What a widget should show. Speeds that nothing has updated for a while mean that the app stopped
  /// without saying so, as when it's forced to quit.
  func current(at date: Date = .now) -> SharedTransferState {
    guard appIsRunning, downloadRate >= 1 || uploadRate >= 1, date.timeIntervalSince(updated) > 120 else { return self }
    var state = self
    state.stop()
    return state
  }

  /// What a widget shows before it has a timeline. Where widgets are chosen, that's an example as long as nothing is downloading here.
  static func snapshot(of state: SharedTransferState?, isPreview: Bool) -> SharedTransferState? {
    guard isPreview, state.map({ !$0.appIsRunning || $0.downloadingCount == 0 }) ?? true else { return state }
    return .preview
  }

  /// How long until everything has arrived that's on its way.
  var remaining: TimeInterval? { transfers.filter { !$0.isComplete && !$0.isPaused }.compactMap(\.eta).max() }

  /// Where everything will be if it goes on as it does now.
  func advanced(by seconds: TimeInterval) -> SharedTransferState {
    guard appIsRunning, seconds > 0 else { return self }
    var state = self
    for index in transfers.indices { state.transfers[index] = transfers[index].advanced(by: seconds) }
    if let progress = overallProgress, let remaining, remaining > 0 {
      state.overallProgress = min(progress + (1 - progress) * min(seconds / remaining, 1), max(progress, 0.99))
    }
    return state
  }

  /// Whether someone would notice that this isn't what's shown.
  func isFar(from shown: SharedTransferState) -> Bool {
    func differs(_ a: Double, _ b: Double) -> Bool { abs(a - b) > max(max(a, b) * 0.25, 20_000) }
    if differs(downloadRate, shown.downloadRate) || differs(uploadRate, shown.uploadRate) || abs((overallProgress ?? 0) - (shown.overallProgress ?? 0)) > 0.02 { return true }
    return zip(transfers.prefix(5), shown.transfers.prefix(5)).contains { $0.id != $1.id || abs($0.progress - $1.progress) > 0.02 }
  }

  /// What a widget shows from now on, until it hears from the app again: the bars move and the time goes down, without asking the app.
  func timeline(from now: Date = .now) -> [(date: Date, state: SharedTransferState)] {
    let state = current(at: now), age = max(now.timeIntervalSince(updated), 0)
    guard state.appIsRunning, state.transfers.contains(where: { $0.advanced(by: 10) != $0 }) else { return [(now, state)] }
    let steps = Array(stride(from: 0.0, to: 120, by: 10)) + Array(stride(from: 120.0, through: 600, by: 30))
    return steps.map { (now + $0, state.advanced(by: age + $0)) }
  }

  /// The state once the app has quit.
  mutating func stop() {
    appIsRunning = false
    downloadRate = 0
    uploadRate = 0
    for i in transfers.indices {
      transfers[i].downloadRate = 0
      transfers[i].uploadRate = 0
      // What doesn't move doesn't arrive.
      transfers[i].eta = nil
    }
  }

  func write() {
    let url = SharedFolder.url.appending(path: Self.fileName)
    guard let data = try? JSONEncoder().encode(self) else { return }
    try? data.write(to: url, options: .atomic)
  }

  /// Applies an optimistic change (for example from a widget button) before the app confirms it.
  static func modify(_ change: (inout SharedTransferState) -> Void) {
    guard var state = read() else { return }
    change(&state)
    state.write()
  }

  static let preview = SharedTransferState(
    downloadRate: 8_400_000, uploadRate: 1_250_000, activeCount: 3, downloadingCount: 2, seedingCount: 1,
    queuedCount: 1, pausedCount: 1, completedCount: 12, totalCount: 16, overallProgress: 0.62, alternativeSpeeds: false,
    sessionDownloaded: 4_200_000_000, sessionUploaded: 1_100_000_000, appIsRunning: true,
    transfers: [
      Transfer(id: "a", name: "Ubuntu 26.04 Desktop (arm64)", progress: 0.72, downloadRate: 6_100_000, uploadRate: 640_000, eta: 412, activity: "downloading", isPaused: false, isComplete: false),
      Transfer(id: "b", name: "Blender Open Movie Collection", progress: 0.41, downloadRate: 2_300_000, uploadRate: 220_000, eta: 1_830, activity: "downloading", isPaused: false, isComplete: false),
      Transfer(id: "c", name: "Fedora Workstation Live", progress: 1, downloadRate: 0, uploadRate: 390_000, eta: nil, activity: "seeding", isPaused: false, isComplete: true),
      Transfer(id: "d", name: "Big Buck Bunny 4K", progress: 0.18, downloadRate: 0, uploadRate: 0, eta: nil, activity: "paused", isPaused: true, isComplete: false),
    ],
    recentlyCompleted: [
      Transfer(id: "e", name: "Debian 13 netinst", progress: 1, downloadRate: 0, uploadRate: 0, eta: nil, activity: "seeding", isPaused: false, isComplete: true),
      Transfer(id: "f", name: "Sintel (2010) 1080p", progress: 1, downloadRate: 0, uploadRate: 0, eta: nil, activity: "stopped", isPaused: false, isComplete: true),
    ])
}

/// Commands that widgets, controls and intents send to the running app.
enum SharedCommand: Codable, Sendable, Hashable {
  case pauseAll
  case resumeAll
  case setAlternativeSpeeds(Bool)
  case toggleAlternativeSpeeds
  case pause(String)
  case resume(String)
  case open(String?)
  case addMagnet(String)
  /// The link that was copied, which only the app in front reads.
  case addFromClipboard
}

enum SharedCommands {
  /// Darwin notification posted after a command is queued, waking the app immediately.
  static let notificationName = "app.bitrig.swirl.commands"
  /// What it was called up to build 13. macOS keeps a widget of the old version running for a while after
  /// an update, and its buttons still use this name.
  static let formerNotificationName = "app.bitrig.swifttorrent.commands"
  private static let fileName = "Commands.json"

  static func send(_ command: SharedCommand) {
    let url = SharedFolder.url.appending(path: fileName)
    withLock {
      var queue = SharedFolder.data(at: url, limit: 4 << 20).flatMap { try? JSONDecoder().decode([SharedCommand].self, from: $0) } ?? []
      queue.append(command)
      if queue.count > 50 { queue.removeFirst(queue.count - 50) }
      if let data = try? JSONEncoder().encode(queue) { try? data.write(to: url, options: .atomic) }
    }
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(notificationName as CFString), nil, nil, true)
  }

  /// Removes and returns every queued command.
  static func drain() -> [SharedCommand] {
    let url = SharedFolder.url.appending(path: fileName)
    return withLock {
      guard let data = SharedFolder.data(at: url, limit: 4 << 20),
        let queue = try? JSONDecoder().decode([SharedCommand].self, from: data), !queue.isEmpty
      else { return [] }
      try? FileManager.default.removeItem(at: url)
      return queue
    }
  }

  /// A cross-process advisory lock so the app and extension never interleave queue writes.
  private static func withLock<T>(_ body: () -> T) -> T {
    let lockURL = SharedFolder.url.appending(path: "Commands.lock")
    let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
    if fd >= 0 { flock(fd, LOCK_EX) }
    defer {
      if fd >= 0 {
        flock(fd, LOCK_UN)
        close(fd)
      }
    }
    return body()
  }
}
