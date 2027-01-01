import AVFoundation
import MediaKit
import SwiftUI

/// Gets files into macOS's player that it can't open by itself, such as an MKV. Picture and sound stay as they are, in another
/// wrapper. If no Mac can play them like that, they'd have to be converted, and that's asked first.
@Observable
@MainActor
final class WrappedMedia {
  /// Waits for someone to say whether it may be converted.
  private(set) var isAsking = false
  @ObservationIgnored private var mayConvert = false
  @ObservationIgnored private var playing: (playback: LivePlayback, media: MediaStore)?

  /// Something to play for what's at an address on this Mac, or nil if it has to be asked first.
  func asset(for source: URL, from media: MediaStore) async throws -> AVURLAsset? {
    await stop()
    isAsking = false
    let shape = try await media.look(at: source)
    guard var plan = PlaybackPlan(shape) else { throw MediaError.notMedia }
    if !plan.converts {
      if let asset = try? await start(source, shape, plan, media) { return asset }
      try Task.checkCancellation()
      plan = plan.converted
    }
    guard mayConvert else {
      isAsking = true
      return nil
    }
    return try await start(source, shape, plan, media)
  }

  func allowConversion() {
    mayConvert = true
    isAsking = false
  }

  func stop() async {
    guard let (playback, media) = playing else { return }
    playing = nil
    await media.stopPlaying(playback)
  }

  private func start(_ source: URL, _ shape: MediaShape, _ plan: PlaybackPlan, _ media: MediaStore) async throws -> AVURLAsset {
    let playback = media.play(source, shape, plan)
    playing = (playback, media)
    do {
      let asset = try await PlayerAsset.make(for: try await playback.start())
      guard try await asset.load(.isPlayable) else { throw MediaError.notStreamable }
      return asset
    } catch {
      await stop()
      throw error
    }
  }
}

/// Asks before anything is converted.
struct ConversionQuestion: View {
  let convert: () -> Void
  var playElsewhere: (() -> Void)?

  var body: some View {
    ContentUnavailableView {
      Label("Convert While Playing?", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
    } description: {
      Text("Macs can’t play this format as it is. Swirl can convert it while you watch or listen. The file itself doesn’t change, and nothing is saved.")
    } actions: {
      Button("Convert and Play", action: convert)
      if let playElsewhere { Button("Play in Another App…", action: playElsewhere) }
    }
    .foregroundStyle(.white)
  }
}
