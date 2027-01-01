import Foundation
import MediaKit
import RemoteKit
import Synchronization

/// What converts the Mac's files for paired devices while they play (Docs/REMOTE.md, "Converting while it plays"): the media
/// service's FFmpeg in its sandbox (Scripts/media-tools/ffmpeg.sb), which may reach nothing but the engine's one address on this
/// Mac that it's given, as for this Mac's own player (`MediaStore.play`). It converts to Swirl Server's qualities with the Mac's
/// own encoder (`PlaybackFit`), at most two at once for every device together, and the devices read the parts as from Swirl
/// Server (RemoteKit's `RemoteConversion`).
struct MacConverter: RemoteConverter {
  static let atOnce = 2
  /// Looking into a torrent's film may wait for its first pieces, though not for as long as a device waits for the first part.
  static let lookTime: Duration = .seconds(90)

  let media: MediaStore
  let places = RemoteConversionPlaces(limit: MacConverter.atOnce)

  func profiles() async -> [String] { PlaybackFit.all.map(\.name) }

  func start(_ address: String, profile: String, from start: Double) async throws -> any RemoteConverterRun {
    guard let fit = PlaybackFit.named(profile) else { throw RemoteError.invalidArgument("convert") }
    // Only what the engine serves on this Mac, which is all that FFmpeg may read here.
    guard let source = URL(string: address), source.scheme == "http", source.host() == "127.0.0.1" else { throw RemoteConversionRequest.failed }
    guard places.take() else { throw RemoteConversionRequest.busy }
    do {
      let shape = try await look(at: source)
      guard let job = PlaybackJob(converting: source, shape, to: fit, from: start) else { throw RemoteConversionRequest.failed }
      let output = try await self.media.convert(job)
      let media = self.media, places = self.places, id = job.id
      return PipedConversionRun(output: output, length: shape.length) {
        await media.stopConverting(id)
        places.give()
      }
    } catch {
      places.give()
      // Such as a file that isn't a film, or a media service that stopped.
      throw error as? RemoteFailure ?? RemoteConversionRequest.failed
    }
  }

  /// What's in the film, as the Mac's own player looks first. One whose beginning doesn't come in time is `tooSlow`, and its look
  /// stops then, with its FFmpeg: what it would find later is of no use any more.
  private func look(at source: URL) async throws -> MediaShape {
    let media = self.media
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MediaShape, any Error>) in
      let answer = FirstAnswer(continuation)
      Task {
        await withTaskGroup(of: Void.self) { group in
          group.addTask {
            do {
              answer.give(.success(try await media.look(at: source)))
            } catch {
              answer.give(.failure(error))
            }
          }
          group.addTask {
            guard (try? await Task.sleep(for: Self.lookTime)) != nil else { return }
            answer.give(.failure(RemoteConversionRequest.tooSlow))
          }
          // Whichever ends first answers, and the other one stops.
          _ = await group.next()
          group.cancelAll()
        }
      }
    }
  }
}

/// Hands the first of several answers to whoever waits for it, and forgets the others.
private final class FirstAnswer: Sendable {
  private let waiting: Mutex<CheckedContinuation<MediaShape, any Error>?>

  init(_ continuation: CheckedContinuation<MediaShape, any Error>) { waiting = Mutex(continuation) }

  func give(_ result: Result<MediaShape, any Error>) {
    let continuation = waiting.withLock { waiting -> CheckedContinuation<MediaShape, any Error>? in
      defer { waiting = nil }
      return waiting
    }
    continuation?.resume(with: result)
  }
}
