import DownloadKit
import Foundation
import TorrentCore

/// Web seeds of one transfer: adding and removing them, and turning them off, one or all. Their state is part of the
/// transfer's details (`TorrentDetails.webSeeds`).
extension TorrentSession {
  /// Adds a web seed that the person gave: a server with the torrent's files (BEP 19), or a script (BEP 17). It may be in
  /// the same network, since the person chose it. Adding one that's there already turns it on again and lets it try again.
  public func addWebSeed(_ id: TorrentID, url: String, kind: WebSeedAddress.Kind = .files) async throws {
    guard let controller = controllers[id] else { throw SessionError.notFound }
    try await controller.addWebSeed(url, kind: kind)
  }

  public func removeWebSeed(_ id: TorrentID, url: String) async {
    await controllers[id]?.removeWebSeed(url)
  }

  /// Turns one web seed on or off.
  public func setWebSeedEnabled(_ id: TorrentID, url: String, enabled: Bool) async {
    await controllers[id]?.setWebSeedEnabled(url, enabled)
  }

  /// Turns all web seeds of a transfer on or off.
  public func setWebSeedsEnabled(_ id: TorrentID, enabled: Bool) async {
    await controllers[id]?.setWebSeedsEnabled(enabled)
  }

  /// For tests: web seeds reach their servers through `way` instead of the route, with its waits.
  nonisolated func useWebSeedWay(_ way: WebSeedWay?) {
    network.webSeedWay.withLock { $0 = way }
  }
}
