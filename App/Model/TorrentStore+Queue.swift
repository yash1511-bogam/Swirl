import Foundation
import TorrentEngine

/// What the queue tells the apps, and what they tell it: how the device is, the history of what moved, and the mobile data
/// that was counted. The engine decides about the conditions for every device; the apps only measure.
extension TorrentStore {
  /// What holds back every transfer that's shown now, this device's or a paired server's, for the notice above them. What this
  /// device decides for itself, such as whether its web downloads and syncs wait, goes by `deviceWaitReason`.
  var waitReason: WaitReason? { statistics.waiting }

  /// What the device measured about itself: its Wi-Fi's name, power, heat, and whether someone uses it.
  func reportDevice(_ state: DeviceState) {
    let session = self.session
    Task { await session.deviceChanged(state) }
  }

  /// What moved, by day, category and tracker: this device's, or that of the server that's shown. Category IDs are named in the
  /// shown device's categories (`shownCategories`).
  func history(since day: String? = nil) async -> [HistoryEntry] {
    guard !isShowingSamples else { return [] }
    if let pages = shownPages { return (try? await pages.history(since: day)) ?? [] }
    return await session.history(since: day)
  }

  /// All of the history as a file, for sharing or saving. A shown server's is made here from what it sends.
  func exportHistory(as format: HistoryFormat) async throws -> Data {
    guard let pages = shownPages else { return try await session.exportHistory(as: format) }
    let names = Dictionary(shownCategories.categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    return try await pages.historyFile(as: format, names: names)
  }

  func deleteHistory() {
    if let pages = shownPages { return pages.deleteHistory() }
    let session = self.session
    Task {
      do { try await session.deleteHistory() } catch {
        presentedError = PresentedError(title: String(localized: "Something Went Wrong"), message: error.localizedDescription)
      }
    }
  }

  /// Starts counting this month's mobile data again.
  func resetMobileDataCount() {
    let session = self.session
    Task { await session.resetMobileDataCount() }
  }
}

/// Videos and audio from websites wait with the transfers while the conditions or a time plan hold back every transfer,
/// and go on afterwards. What they and uploads to the cloud move counts toward the month's mobile data, which the engine
/// only sees of torrents. The same on every device, so that only the engine decides.
@MainActor
final class ConditionFollower {
  private let defaults: UserDefaults
  private var lastMedia: [String: Int64] = [:]
  private var lastUploads: [UUID: Int64] = [:]
  private var counting: Task<Void, Never>?

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  /// Media downloads that wait, also across launches, so that they go on once nothing holds them back. The same key the
  /// iPhone used before the engine decided, so those held then go on too.
  private var held: Set<String> {
    get { Set(defaults.stringArray(forKey: "heldMedia") ?? []) }
    set { defaults.set(newValue.sorted(), forKey: "heldMedia") }
  }

  /// Counts what moved every few seconds, also while no transfer changes and the engine has nothing to say.
  func start(_ store: TorrentStore) {
    guard counting == nil else { return }
    counting = Task { [weak self, weak store] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(5))
        guard let self, let store else { return }
        self.countTraffic(store)
      }
    }
  }

  /// With every update: media waits while everything does, and goes on afterwards.
  func follow(_ waiting: WaitReason?, _ store: TorrentStore) {
    // Uploads to the cloud wait with them, and keep what they sent.
    if !store.isShowingSamples { store.uploads?.hold(waiting != nil) }
    guard let media = store.media, !store.isShowingSamples else { return }
    if waiting != nil {
      var held = self.held
      for item in media.items where item.isActive {
        held.insert(item.id)
        media.pause(item.id)
      }
      if held != self.held { self.held = held }
    } else if !held.isEmpty {
      let waited = held
      held = []
      for id in waited { media.resume(id) }
    }
    countTraffic(store)
  }

  /// Hands what videos, audio and uploads moved since the last time to the engine, which counts it while the device uses
  /// mobile data.
  private func countTraffic(_ store: TorrentStore) {
    var bytes: Int64 = 0
    if let media = store.media {
      var now: [String: Int64] = [:]
      for item in media.items {
        now[item.id] = item.receivedBytes
        if let last = lastMedia[item.id] { bytes += max(item.receivedBytes - last, 0) }
      }
      lastMedia = now
    }
    if let uploads = store.uploads {
      var now: [UUID: Int64] = [:]
      for item in uploads.items {
        now[item.id] = item.sent
        if let last = lastUploads[item.id] { bytes += max(item.sent - last, 0) }
      }
      lastUploads = now
    }
    guard bytes > 0, !store.isShowingSamples else { return }
    let session = store.session
    Task { await session.noteOtherTraffic(bytes) }
  }
}
