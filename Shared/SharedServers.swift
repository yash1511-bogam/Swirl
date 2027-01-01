import Foundation

/// The paired Swirl servers as widgets, controls, Shortcuts and the Share sheet know them. The app writes it, and
/// extensions only read it. It has names and rights, never anything that signs in: this device's key stays in the app's keychain,
/// so whatever needs the connection is done by the app (ServerWidgets.swift).
struct SharedServers: Codable, Sendable, Hashable {
  struct Server: Codable, Sendable, Hashable, Identifiable {
    /// The hash of the server's key, in hexadecimal.
    var id: String
    var name: String
    /// What this device may do there: "look", "add", "control" or "manage" (RemoteRight).
    var rights: String
    var isConnected: Bool
    /// It won't connect again by itself: it removed this device, its key changed, or it needs another version.
    var hasEnded: Bool

    private var rank: Int { ["look", "add", "control", "manage"].firstIndex(of: rights) ?? 0 }
    var mayAdd: Bool { rank >= 1 }
    var mayControl: Bool { rank >= 2 }
    var mayManage: Bool { rank >= 3 }
    /// Whether what's shared can go there: it lets this device add, and it will connect again.
    var takesShared: Bool { mayAdd && !hasEnded }
  }

  /// What a widget, control or Shortcut is about.
  enum Place: Sendable, Hashable {
    case device
    case server(Server)
    /// A server that was chosen and isn't paired any more. Nothing of it is kept.
    case gone
  }

  static let version = 1
  var version = SharedServers.version
  /// When the app last wrote it. It does so at least every minute while it runs.
  var updated = Date()
  var servers: [Server] = []
  /// The one Swirl shows, or nil for this device.
  var shown: String?
  /// Whether the app runs as a device of its servers now, and does what's asked of them. On a Mac that's the app with its windows,
  /// not the part that works in the background.
  var isRunning = false
  /// What the app calls this device, such as "This iPad".
  var device = ""

  private static let fileName = "Servers.json"
  /// Each server's summary, as the widgets read it (SharedTransferState).
  static var folder: URL { SharedFolder.url.appending(path: "Servers", directoryHint: .isDirectory) }

  static func read() -> SharedServers? {
    let url = SharedFolder.url.appending(path: fileName)
    guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1 << 20, let data = try? Data(contentsOf: url),
      let list = try? JSONDecoder().decode(SharedServers.self, from: data), list.version == version
    else { return nil }
    return list
  }

  func write() {
    guard let data = try? JSONEncoder().encode(self) else { return }
    try? data.write(to: SharedFolder.url.appending(path: Self.fileName), options: .atomic)
  }

  func server(_ id: String?) -> Server? { servers.first { $0.id == id } }

  /// The name of what Swirl shows: a server's, or this device's.
  var shownName: String { server(shown)?.name ?? device }

  /// Whether what's asked of a server is done now: the app said so less than two minutes ago.
  func takesOrders(at date: Date = .now) -> Bool { isRunning && date.timeIntervalSince(updated) < 120 }

  /// Which one a choice means now.
  func place(of source: SharedSource) -> Place {
    switch source {
    case .device: return .device
    case .shown: return server(shown).map(Place.server) ?? .device
    case .server(let id): return server(id).map(Place.server) ?? .gone
    }
  }

  /// The hash of a key, which can't lead out of the folder as a file's name.
  static func isServerID(_ id: String) -> Bool {
    id.utf8.count == 64 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }
}

/// Whose transfers a widget shows, and where its buttons and a Shortcut act.
enum SharedSource: Sendable, Hashable {
  /// Whatever Swirl shows: this device, or the server chosen at the top of its transfers.
  case shown
  case device
  case server(String)

  init(_ raw: String?) {
    switch raw {
    case nil, "shown": self = .shown
    case "device": self = .device
    case let id?: self = .server(id)
    }
  }

  var rawValue: String {
    switch self {
    case .shown: "shown"
    case .device: "device"
    case .server(let id): id
    }
  }
}

extension SharedTransferState {
  private static func url(server id: String) -> URL? {
    guard SharedServers.isServerID(id) else { return nil }
    return SharedServers.folder.appending(path: "\(id).json")
  }

  /// A paired server's summary, as the app last knew it. `asOf` says how old it is.
  static func read(server id: String) -> SharedTransferState? {
    guard let url = url(server: id), let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 4 << 20,
      let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(SharedTransferState.self, from: data), state.version == version
    else { return nil }
    return state
  }

  func write(server id: String) {
    guard let url = Self.url(server: id), let data = try? JSONEncoder().encode(self) else { return }
    try? FileManager.default.createDirectory(at: SharedServers.folder, withIntermediateDirectories: true)
    try? data.write(to: url, options: .atomic)
  }

  /// An optimistic change of a server's summary, such as from a widget's button, before the server confirms it.
  static func modify(server id: String, _ change: (inout SharedTransferState) -> Void) {
    guard var state = read(server: id) else { return }
    change(&state)
    state.write(server: id)
  }

  /// Takes away everything the widgets knew of servers that aren't paired any more.
  static func removeServers(except kept: Set<String>) {
    let files = (try? FileManager.default.contentsOfDirectory(at: SharedServers.folder, includingPropertiesForKeys: nil)) ?? []
    for file in files where !kept.contains(file.deletingPathExtension().lastPathComponent) { try? FileManager.default.removeItem(at: file) }
  }

  /// What a place shows: this device's summary, or a server's.
  static func read(_ place: SharedServers.Place) -> SharedTransferState? {
    switch place {
    case .device: read()
    case .server(let server): read(server: server.id)
    case .gone: nil
    }
  }

  /// No longer what's true now: what doesn't move doesn't arrive, and the time it was known stays.
  mutating func becomeOld() {
    if asOf == nil { asOf = updated }
    stop()
  }

  // What a widget shows at once after its button was pressed, until the app or the server says what happened.

  mutating func pauseEverything() {
    downloadRate = 0
    uploadRate = 0
    for index in transfers.indices where !transfers[index].isPaused { pauseTransfer(at: index) }
  }

  mutating func resumeEverything() {
    for index in transfers.indices { transfers[index].isPaused = false }
  }

  mutating func pause(_ id: String) {
    if let index = transfers.firstIndex(where: { $0.id == id }) { pauseTransfer(at: index) }
  }

  mutating func resume(_ id: String) {
    if let index = transfers.firstIndex(where: { $0.id == id }) { transfers[index].isPaused = false }
  }

  private mutating func pauseTransfer(at index: Int) {
    transfers[index].isPaused = true
    transfers[index].downloadRate = 0
    transfers[index].uploadRate = 0
  }
}

extension SharedTransferState.Transfer {
  /// Opens it in the app, with the place it's on, so that the app shows that one first.
  func link(on server: String?) -> URL {
    var components = URLComponents(url: link, resolvingAgainstBaseURL: false)
    components?.queryItems = [URLQueryItem(name: "server", value: server ?? "")]
    return components?.url ?? link
  }
}

/// Something a widget, control or Shortcut asked of a paired server, for the app, which holds the connection.
struct ServerOrder: Codable, Sendable, Hashable {
  var server: String
  var command: SharedCommand
  var sent = Date()
}

/// Hands orders for servers from extensions to the app, like `SharedCommands` does for this device. They're separate, because on a
/// Mac the background part may hold this device's library and take its commands, while only the app is a device of its servers.
enum ServerOrders {
  /// Posted after an order is queued, waking the app's observer.
  static let notificationName = "app.bitrig.swirl.server-orders"
  /// What waited longer than this isn't done any more: by then nobody expects it.
  static let lifetime: TimeInterval = 120
  private static let fileName = "ServerOrders.json"

  static func send(_ order: ServerOrder) {
    let url = SharedFolder.url.appending(path: fileName)
    withLock {
      var queue = SharedFolder.data(at: url, limit: 1 << 20).flatMap { try? JSONDecoder().decode([ServerOrder].self, from: $0) } ?? []
      queue.append(order)
      if queue.count > 20 { queue.removeFirst(queue.count - 20) }
      if let data = try? JSONEncoder().encode(queue) { try? data.write(to: url, options: .atomic) }
    }
    CFNotificationCenterPostNotification(
      CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(notificationName as CFString), nil, nil, true)
  }

  /// Removes every queued order, and returns those that are still young enough to be done.
  static func drain(at date: Date = .now) -> [ServerOrder] {
    let url = SharedFolder.url.appending(path: fileName)
    return withLock {
      guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 1 << 20, let data = try? Data(contentsOf: url) else { return [] }
      try? FileManager.default.removeItem(at: url)
      let queue = (try? JSONDecoder().decode([ServerOrder].self, from: data)) ?? []
      return queue.filter { abs(date.timeIntervalSince($0.sent)) < lifetime && SharedServers.isServerID($0.server) }
    }
  }

  private static func withLock<T>(_ body: () -> T) -> T {
    let fd = open(SharedFolder.url.appending(path: "ServerOrders.lock").path, O_CREAT | O_RDWR, 0o600)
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
