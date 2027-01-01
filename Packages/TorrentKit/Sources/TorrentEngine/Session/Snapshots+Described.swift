import Foundation
import TorrentCore

// What another device's engine says about its transfers, such as a paired Swirl server (Packages/TorrentKit/Sources/RemoteModel),
// becomes the same values that this device's engine makes, so every screen shows both alike. Each starts empty and is filled
// member by member from what was said; the members are public already.

extension TorrentSnapshot {
  /// A transfer that another device described.
  public init(described id: TorrentID, name: String, addedDate: Date) {
    self.init(
      id: id, name: name, activity: .stopped, hasMetadata: false, progress: 0, wantedSize: 0, totalSize: 0, completedSize: 0, downloadRate: 0,
      uploadRate: 0, connectedSeeds: 0, connectedPeers: 0, uploadedTotal: 0, downloadedTotal: 0, ratio: 0, addedDate: addedDate, savePath: "",
      isPrivate: false, labels: [], trackerHosts: [], isSequential: false, isForceStarted: false, queuePosition: 0, availability: 0, magnetURI: "",
      priority: .normal)
  }
}

extension TorrentDetails {
  /// The details of a transfer that another device described, without files, peers or trackers yet.
  public init(described snapshot: TorrentSnapshot) {
    self.init(snapshot: snapshot, files: [], peers: [], trackers: [], events: [], speedHistory: [], wastedBytes: 0, hashFailures: 0)
  }
}

extension PeerSnapshot {
  /// A peer of a transfer that another device described. Until it says otherwise, nobody is interested and both choke.
  public init(described address: PeerAddress, client: String, connectedSince: Date) {
    self.init(
      address: address, client: client, progress: 0, downloadRate: 0, uploadRate: 0, downloaded: 0, uploaded: 0, isEncrypted: false, isIncoming: false,
      source: .manual, isChokingUs: true, isInterestedInUs: false, amChoking: true, amInterested: false, isSnubbed: false, isSeed: false,
      connectedSince: connectedSince)
  }
}

extension PieceMapSnapshot {
  public init(described count: Int, length: Int, have: Bitfield, downloading: [Int: Double], availability: [UInt16]) {
    self.init(pieceCount: count, pieceLength: length, have: have, downloading: downloading, availability: availability)
  }
}

extension ActivityEvent {
  public init(described date: Date, kind: Kind, message: String) { self.init(date: date, kind: kind, message: message) }
}

extension SpeedSample {
  public init(described date: Date, download: Double, upload: Double) { self.init(date: date, download: download, upload: upload) }
}

extension AfterwardsStatus {
  public init(described step: Step?, done: Int, total: Int, progress: Double?, isWaiting: Bool, problems: [String], results: [String]) {
    self.init(step: step, done: done, total: total, progress: progress, isWaiting: isWaiting, problems: problems, results: results)
  }
}

extension WebSeedStatus {
  /// A web seed of a transfer that another device described, before its numbers.
  public init(described url: String, kind: WebSeedAddress.Kind, origin: WebSeedOrigin, isEnabled: Bool, state: State) {
    self.init(
      url: url, kind: kind, origin: origin, isEnabled: isEnabled, state: state, downloadRate: 0, downloaded: 0, connections: 0, message: nil,
      retryDate: nil)
  }
}

extension TorrentSession {
  /// The torrent file of a transfer, with the trackers it has now, or nil while its metadata hasn't arrived. It's for handing the
  /// transfer to another of the person's own Swirls ("Send To"), which needs the trackers as they are, logins included, to announce
  /// to private trackers.
  public func torrentFile(for id: TorrentID) async -> Data? {
    guard let controller = controllers[id] else { return nil }
    let state = await controller.backupState()
    guard let data = state.metainfo, var metainfo = try? Metainfo(data: data) else { return nil }
    if !state.resume.trackers.isEmpty { metainfo.trackerTiers = state.resume.trackers }
    return metainfo.encoded()
  }
}
