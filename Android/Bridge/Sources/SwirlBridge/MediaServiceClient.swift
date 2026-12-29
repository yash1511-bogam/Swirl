import Foundation
import MediaKit

/// The Mac hands videos to a helper. Here it happens inside the app, with the same calls for `MediaStore` to use.
@MainActor
final class MediaServiceClient {
  /// Where unfinished downloads and the tools are. Set before the first one is made.
  static var folders = (work: URL.temporaryDirectory, tools: URL.temporaryDirectory)

  private let service = InAppMediaService(folder: folders.work, tools: folders.tools)
  var onEvent: ((MediaEvent) -> Void)? {
    get { service.onEvent }
    set { service.onEvent = newValue }
  }

  func info(for link: String) async throws -> MediaInfo { try await service.info(for: link) }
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
