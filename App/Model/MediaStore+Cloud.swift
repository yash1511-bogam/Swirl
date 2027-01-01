import CloudStorage
import Foundation

/// Where downloads that go straight to the cloud got to there, and since when their service or site has been away.
/// After an interruption a download is made again from its start, and its upload goes on where the service got to: what the
/// service has is only compared, not sent again (`ReplayingWriter`). It keeps trying for as long as uploads do
/// (`CloudRetry`), also across launches. These notes are kept apart from the list of downloads, which Android's screens and
/// paired devices get, because a checkpoint names parts at the service that anyone who has it could add to. Each one is
/// encrypted with the device's key, as an upload's progress is (CloudUploads.swift).
@MainActor
final class MediaCloudNotes {
  /// An upload that can go on.
  struct Upload: Codable {
    /// Where it goes, and the name and size the download had, which the next try has to have too.
    var location: CloudLocation
    var name: String
    var size: Int64?
    var note: ReplayingWriter.Note
  }

  private struct Entry: Codable {
    var upload: Upload?
    /// When the service or the site went away, until something arrives again.
    var since: Date?
  }

  private let url: URL
  private lazy var entries: [String: Entry] = Self.load(url)
  private var saving: Task<Void, Never>?
  /// Set when the app closes: what was sent then stays at the service, to go on from the next time.
  private(set) var isClosing = false

  init(url: URL) { self.url = url }

  /// What can go on of a download's upload.
  func upload(of id: String) -> Upload? { entries[id]?.upload }

  /// Notes how far it got.
  /// - Parameter moved: It got further, so whatever was away is back.
  func keep(_ note: ReplayingWriter.Note, at location: CloudLocation, name: String, size: Int64?, for id: String, moved: Bool) {
    entries[id] = Entry(upload: Upload(location: location, name: name, size: size, note: note), since: moved ? nil : entries[id]?.since)
    // While the app closes there may be no moment later.
    if isClosing { write() } else { save() }
  }

  /// Forgets what arrived of it, which then starts again from the beginning. How long its service has been away stays.
  func forget(_ id: String) {
    guard entries[id]?.upload != nil else { return }
    entries[id]?.upload = nil
    if entries[id]?.since == nil { entries[id] = nil }
    save()
  }

  /// Removes what arrived of it from the service too, where its parts would stay, and be charged for, without being seen.
  func discard(_ id: String, drive: (UUID) -> (any CloudDrive)?) {
    guard let upload = entries[id]?.upload else { return }
    forget(id)
    guard let service = drive(upload.location.account) else { return }
    let path = upload.location.path, size = upload.size, checkpoint = upload.note.checkpoint
    Task.detached { await (try? service.write(to: path, size: size, resuming: checkpoint) { _ in })?.cancel() }
  }

  /// The download is done, or gone: nothing of it is kept.
  func remove(_ id: String) {
    guard entries.removeValue(forKey: id) != nil else { return }
    save()
  }

  /// Downloads that aren't on the list anymore, such as ones removed while their upload couldn't be reached, take what
  /// arrived of them at the service with them.
  func keepOnly(_ ids: Set<String>, drive: (UUID) -> (any CloudDrive)?) {
    for id in Array(entries.keys) where !ids.contains(id) {
      discard(id, drive: drive)
      remove(id)
    }
  }

  /// How long to wait before trying again after a problem that passes by itself: growing breaks, for as long as uploads try
  /// (`CloudRetry`), until the service or the site has been away for two days. Nil once that's over.
  func retryDelay(for id: String, attempt: Int) -> TimeInterval? {
    let since = entries[id]?.since ?? .now
    guard CloudRetry.isWorthWaiting(since: since, attempt: attempt) else {
      gaveUp(id)
      return nil
    }
    if entries[id]?.since == nil {
      entries[id, default: Entry()].since = since
      save()
    }
    return CloudRetry.delay(after: attempt)
  }

  /// It doesn't go on by itself anymore. Once it's started again, its service has two more days.
  func gaveUp(_ id: String) {
    guard entries[id]?.since != nil else { return }
    entries[id]?.since = nil
    if entries[id]?.upload == nil { entries[id] = nil }
    save()
  }

  /// The app closes: what was sent stays at the service, and the notes are written now.
  func closing() {
    isClosing = true
    write()
  }

  // MARK: Saving

  private static func load(_ url: URL) -> [String: Entry] {
    guard let data = try? Data(contentsOf: url) else { return [:] }
    // A list that can't be read, such as one of a later version, is put aside before a new one is written over it.
    guard let sealed = try? JSONDecoder().decode([String: Data].self, from: data) else {
      SavedList.setAside(url)
      return [:]
    }
    // One that can't be opened anymore, such as after the device's keys changed, starts again from its beginning.
    return sealed.compactMapValues { try? JSONDecoder().decode(Entry.self, from: SecretData.open($0)) }
  }

  /// Notes can change with every few megabytes, so they're written a moment later, together.
  private func save() {
    guard saving == nil else { return }
    saving = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1))
      guard !Task.isCancelled else { return }
      self?.write()
    }
  }

  private func write() {
    saving?.cancel()
    saving = nil
    let sealed = entries.compactMapValues { entry in (try? JSONEncoder().encode(entry)).flatMap { try? SecretData.seal($0) } }
    SavedList.save(sealed.isEmpty ? nil : sealed, to: url)
  }
}
