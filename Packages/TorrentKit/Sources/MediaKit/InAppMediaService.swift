#if !os(macOS)
import Foundation

/// Looks up and downloads videos within the app. On the Mac a helper does this instead: see `MediaServiceListener`. The tools
/// go out through the relay, the way of `.mediaTools` (`MediaWay`).
@MainActor
public final class InAppMediaService {
  public var onEvent: ((MediaEvent) -> Void)?
  private let runner: MediaRunner

  /// - Parameters:
  ///   - folder: Holds unfinished downloads and other working files.
  ///   - tools: Where the tools are: `ffmpeg`, `js/qjs` and `yt-dlp`.
  public init(folder: URL, tools: URL) {
    runner = MediaRunner(folder: folder, tools: tools)
    Task { [runner] in
      await runner.tools.removeOldVersions()
      await runner.removeOldLookups()
    }
  }

  private var report: @Sendable (MediaEvent) -> Void {
    { [weak self] event in Task { @MainActor in self?.onEvent?(event) } }
  }

  /// - Parameter keepingToTheInternet: The link came from a paired device that doesn't manage this one: see `MediaWay`.
  public func info(for link: String, keepingToTheInternet: Bool = false) async throws -> MediaInfo {
    let way = try await MediaWay.current(keepingToTheInternet: keepingToTheInternet)
    return try await runner.info(for: link, through: way)
  }

  /// Downloads and returns the finished file, open for reading.
  public func download(_ job: MediaJob) async throws -> (file: FileHandle, name: String) {
    let way = try await MediaWay.current(keepingToTheInternet: job.keepsToTheInternet == true)
    let url = try await runner.download(job, through: way, events: report)
    return (try FileHandle(forReadingFrom: url), url.lastPathComponent)
  }

  /// Starts a download that's read while it's made and never saved.
  public func stream(_ job: MediaJob) async throws -> (file: FileHandle, name: String, size: Int64?) {
    let way = try await MediaWay.current(keepingToTheInternet: job.keepsToTheInternet == true)
    let stream = try await runner.stream(job, through: way, events: report)
    return (stream.file, stream.name, stream.size)
  }

  public func finishStream(_ id: String) async throws { try await runner.finishStream(id) }
  /// What has arrived of a download, if it can be played already.
  public func partial(_ id: String) async -> (file: FileHandle, name: String)? { await runner.partial(id) }
  public func cancelLookups() { Task { await runner.cancelLookups() } }
  public func cancel(_ id: String) { Task { await runner.cancel(id) } }
  public func discard(_ id: String) { Task { await runner.discard(id) } }
  public func keepOnly(_ ids: [String]) { Task { await runner.keepOnly(Set(ids)) } }
  /// Stops whatever is still being done.
  public func disconnect() { Task { await runner.cancelAll() } }
}
#endif
