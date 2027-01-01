import Foundation
import Observation
import Synchronization
import TorrentEngine

/// What a host heard through the stores' hooks, which it keeps for itself when it lends the engine its stores
/// (`Engine.host(_:)`). The engine sends them as the same events that the hooks give Android's app.
enum HostEvent {
  case update(SessionUpdate)
  case completed(TorrentID, name: String)
  case failed(TorrentID, name: String, message: String)
  case mediaCompleted(MediaItem)
  case mediaFailed(MediaItem, message: String)
  case uploadsFinished(count: Int, name: String)
  case webCompleted(WebDownload)
  case webFailed(WebDownload, message: String)
}

extension Engine {
  /// What a host lends the engine: its stores, made, started and hooked already.
  struct Stores {
    let settings: AppSettings
    let store: TorrentStore
    let feeds: FeedStore
    let media: MediaStore
    let web: WebDownloadStore
    let cloud: CloudStore
    let uploads: CloudUploads
    let sync: CloudSync
    let route: RouteStore
    let backups: BackupStore
    let watched: WatchedFolderStore
  }

  /// Sends what the host heard, in the form of the events of Android's hooks (Docs/MOBILE.md).
  func tell(_ event: HostEvent) {
    guard isHosted, !isStopped else { return }
    switch event {
    case .update(let update): updated(update)
    case .completed(let id, let name): Events.send("completed", ["id": id.rawValue, "name": name])
    case .failed(let id, let name, let message): Events.send("failed", ["id": id.rawValue, "name": name, "message": message])
    case .mediaCompleted(let item): Events.send("mediaCompleted", JSON.media(item))
    case .mediaFailed(let item, let message): Events.send("mediaFailed", ["id": item.id, "name": item.title, "message": message])
    case .uploadsFinished(let count, let name): Events.send("uploadsFinished", ["count": count, "name": name] as JSON.Object)
    case .webCompleted(let download): Events.send("webCompleted", JSON.webDownload(download))
    case .webFailed(let download, let message): Events.send("webFailed", ["id": download.id, "name": download.name, "message": message])
    }
  }

  /// A problem the host shows in its window becomes the `problem` event too, once. Unlike Android's, it stays where it is,
  /// for the host to show and close.
  func observeHostedProblems(after shown: UUID? = nil) {
    guard isHosted, !isStopped else { return }
    let problem = store.presentedError
    let seen = problem?.id ?? shown
    withObservationTracking {
      _ = store.presentedError?.id
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.observeHostedProblems(after: seen) }
    }
    if let problem, problem.id != shown { Events.send("problem", ["title": problem.title, "message": problem.message]) }
  }
}

/// Where a hosted engine's events go on the Mac, which has neither Kotlin nor `EngineHost`: to remote control, while it runs.
enum HostedEvents {
  typealias Sink = @Sendable (_ name: String, _ json: Data) -> Void

  private static let sink = Mutex<Sink?>(nil)

  static func listen(_ sink: Sink?) { self.sink.withLock { $0 = sink } }

  static func emit(_ name: String, _ json: Data) { sink.withLock { $0 }?(name, json) }
}

#if canImport(AppKit)
extension Engine {
  /// The answer to a call, as JSON, the way Host.swift gives it to the other hosts.
  static func answer(_ name: String, _ given: Data) async -> Data {
    let result: JSON.Object
    do {
      guard let engine = Engine.current else { throw BridgeError.notRunning }
      result = ["ok": try await engine.call(name, Arguments(given)) ?? NSNull()]
    } catch {
      result = ["error": problem(error)]
    }
    return JSON.data(result)
  }
}
#endif
