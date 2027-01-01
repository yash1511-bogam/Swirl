import Foundation
import TorrentEngine

/// What really moves, for Android's foreground service: it keeps the processor and Wi-Fi awake only while that's wanted.
/// The engine knows best whether torrents only wait, so Kotlin gets its answer rather than guessing from the speeds.
extension Engine {
  /// For the `work` event: {moving:["download"|"upload"|"check"|"media"|"cloud"|"web"],isSeeding}.
  var workState: JSON.Object {
    ["moving": WorkState.Kind.allCases.filter { work.state.moving.contains($0) }.map(\.rawValue), "isSeeding": work.state.isSeeding]
  }
}
