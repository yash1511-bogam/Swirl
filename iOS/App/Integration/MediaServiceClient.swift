import Foundation
import MediaKit

/// Looks up and downloads videos inside the app. The Mac hands this to a helper instead (`App/Integration/Media`),
/// with the same calls, so `MediaStore` doesn't notice the difference.
@MainActor
final class MediaServiceClient {
  private let service = InAppMediaService(
    folder: URL.applicationSupportDirectory.appending(path: "Media"),
    tools: VideoTools.resources)

  var onEvent: ((MediaEvent) -> Void)? {
    get { service.onEvent }
    set { service.onEvent = newValue }
  }

  func info(for link: String, keepingToTheInternet: Bool = false) async throws -> MediaInfo {
    try await service.info(for: link, keepingToTheInternet: keepingToTheInternet)
  }
  func download(_ job: MediaJob) async throws -> (file: FileHandle, name: String) { try await service.download(job) }
  func stream(_ job: MediaJob) async throws -> (file: FileHandle, name: String, size: Int64?) { try await service.stream(job) }
  func finishStream(_ id: String) async throws { try await service.finishStream(id) }
  func partial(_ id: String) async -> (file: FileHandle, name: String)? { await service.partial(id) }
  func cancelLookups() { service.cancelLookups() }
  func cancel(_ id: String) { service.cancel(id) }
  func discard(_ id: String) { service.discard(id) }
  func keepOnly(_ ids: [String]) { service.keepOnly(ids) }
  func disconnect() { service.disconnect() }
}
