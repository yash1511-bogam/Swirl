import AVFoundation
import NetworkRoute

/// The one place where the players of the Mac and the iPhone get what they open. What's on this device is opened as it is:
/// files, and the app's own servers for streaming. An address on the web only through Swirl's relay, which loads it the way the
/// privacy settings choose for playing from the web, and stops it when that way goes away. While that way isn't there, this waits
/// for it, and then throws why it can't play.
@MainActor
enum PlayerAsset {
  static func make(for url: URL) async throws -> AVURLAsset {
    AVURLAsset(url: try await LocalRelay.shared.playerAddress(for: url))
  }
}
