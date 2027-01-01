import Foundation

extension TorrentSession {
  /// What a transfer's pieces need on this device on their way to the cloud, as `temporarySpace(for:files:)` says before a
  /// torrent file is added. A magnet link can only say it once its metadata has arrived. Nil before that, for transfers
  /// that stay on this device, and for pieces that pass through memory.
  public func temporarySpace(of id: TorrentID) async -> TemporarySpace? {
    await controllers[id]?.temporarySpace
  }
}
