import AppKit
import CoreServices
import Foundation
import TorrentEngine

/// Looks into the watched folders at once when something changes in them, with FSEvents. Servers don't report what
/// other computers change, and events can be missed, so folders on network drives, and folders without events, are looked
/// into every half minute, and every folder every five minutes. When a drive is connected or the Mac wakes up, all of them
/// are opened again and looked into. What happens in a look is WatchedFolderStore's, and the engine's.
@MainActor
final class FolderWatcher {
  private let watched: WatchedFolderStore
  private var stream: FSEventStreamRef?
  private var relay: EventRelay?
  /// The open folders' paths as FSEvents names them, by the folders' IDs.
  private var paths: [String: String] = [:]
  /// Folders on network drives, whose events only tell what this Mac changed.
  private var remote: Set<String> = []
  private var pending: Set<String> = []
  private var reopening: Set<String> = []
  private var debounce: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var observers: [any NSObjectProtocol] = []
  private var isRunning = false

  init(watched: WatchedFolderStore) { self.watched = watched }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    relay = EventRelay { [weak self] changed in Task { @MainActor [weak self] in self?.changed(changed) } }
    follow()
    let center = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.didMountNotification, NSWorkspace.didWakeNotification] {
      observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reopenAll() } })
    }
    timer = Task { [weak self] in
      var round = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(30))
        guard let self else { return }
        round += 1
        self.poll(everything: round % 10 == 0)
      }
    }
  }

  func stop() {
    isRunning = false
    timer?.cancel()
    timer = nil
    debounce?.cancel()
    debounce = nil
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    observers = []
    closeStream()
  }

  /// A stream for the folders that are open now, and a new one whenever they change.
  private func follow() {
    guard isRunning else { return }
    let roots = withObservationTracking {
      watched.folders.filter(\.isEnabled).compactMap { folder in watched.roots[folder.id].map { (folder.id, $0) } }
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.follow() }
    }
    rearm(Dictionary(roots, uniquingKeysWith: { first, _ in first }))
  }

  private func rearm(_ roots: [String: URL]) {
    let wanted = roots.mapValues { $0.resolvingSymlinksInPath().path }
    guard wanted != paths else { return }
    closeStream()
    paths = wanted
    remote = Set(roots.compactMap { id, url in (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false ? id : nil })
    guard !wanted.isEmpty, let relay else { return }
    var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(relay).toOpaque(), retain: nil, release: nil, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
      guard let info else { return }
      let relay = Unmanaged<EventRelay>.fromOpaque(info).takeUnretainedValue()
      let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
      relay.handler(Array(changed.prefix(count)))
    }
    let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
    guard
      let stream = FSEventStreamCreate(
        kCFAllocatorDefault, callback, &context, Array(wanted.values) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags)
    else {
      // Without events, every folder is looked into as often as the ones on servers.
      remote = Set(roots.keys)
      return
    }
    FSEventStreamSetDispatchQueue(stream, relay.queue)
    guard FSEventStreamStart(stream) else {
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
      remote = Set(roots.keys)
      return
    }
    self.stream = stream
  }

  private func closeStream() {
    if let stream {
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
    }
    stream = nil
    paths = [:]
  }

  /// Something changed in or around these paths. Files often come in groups, so the looks wait a moment.
  private func changed(_ changed: [String]) {
    for (id, root) in paths {
      for path in changed {
        let path = path.hasSuffix("/") ? String(path.dropLast()) : path
        if path.hasPrefix(root + "/") {
          pending.insert(id)
        } else if path == root || root.hasPrefix(path + "/") {
          // The folder itself was moved, renamed or deleted: its bookmark knows where it is now.
          reopening.insert(id)
        }
      }
    }
    guard debounce == nil, !pending.isEmpty || !reopening.isEmpty else { return }
    debounce = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard let self else { return }
      self.debounce = nil
      for id in self.reopening { self.watched.reopen(id) }
      for id in self.pending.subtracting(self.reopening) { self.watched.look(at: id) }
      self.pending = []
      self.reopening = []
    }
  }

  private func poll(everything: Bool) {
    for folder in watched.folders where folder.isEnabled && (everything || remote.contains(folder.id) || paths[folder.id] == nil) {
      watched.look(at: folder.id)
    }
  }

  private func reopenAll() {
    for folder in watched.folders where folder.isEnabled { watched.reopen(folder.id) }
  }
}

/// Hands FSEvents' paths from its queue to the main actor.
private final class EventRelay: Sendable {
  let queue = DispatchQueue(label: "Swirl.FolderWatcher")
  let handler: @Sendable ([String]) -> Void

  init(_ handler: @escaping @Sendable ([String]) -> Void) { self.handler = handler }
}
