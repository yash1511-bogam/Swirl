import Foundation
import TorrentEngine

/// A magnet link only knows how large its pieces are once its metadata has arrived. One that the person sent to the cloud
/// then says what a torrent file says before it's added: that its pieces wait on this device, how much room they need,
/// and how much is missing, in which case it waits in the queue, which says so too. Links that feeds and watched folders
/// add say nothing here, because nobody is there to read it.
extension TorrentStore {
  /// At most this many links wait for their metadata to say it.
  static let linksSayingSpaceLimit = 200

  /// Notes a link the person added, if it goes to the cloud.
  func noteLinkForSpace(_ id: TorrentID, options: AddTorrentOptions) {
    guard options.destination != nil, options.source == .person, linksSayingSpace.count < Self.linksSayingSpaceLimit else { return }
    linksSayingSpace.insert(id)
  }

  /// Its metadata arrived: says how much temporary space its pieces need, if they wait on this device.
  func metadataArrived(_ id: TorrentID, name: String) {
    guard linksSayingSpace.remove(id) != nil else { return }
    let session = session
    Task {
      guard let space = await session.temporarySpace(of: id) else { return }
      presentedError = PresentedError(
        title: String(localized: "Very Large Pieces"), message: [name, space.note, space.problem].compactMap { $0 }.joined(separator: "\n\n"))
    }
  }
}
