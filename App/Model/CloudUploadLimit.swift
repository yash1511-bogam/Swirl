import CloudStorage
import Foundation
import TorrentEngine

/// The engine's limit for uploads to the cloud, the way CloudStorage knows it. Files from this device, copies through
/// it, folders kept in step and videos take their bytes from it, as transfers straight to the cloud do in the engine, so the
/// limit in the settings holds for everything this device sends to the cloud together, and each gets its share.
struct EngineBandwidth: CloudBandwidth {
  let session: TorrentSession

  func take(_ bytes: Int) async { await session.takeCloudUpload(bytes) }
}

extension CloudStore {
  /// From now on, what this device sends to the cloud takes its bytes from the session's limit. Called where the engine starts.
  func shareUploadLimit(of session: TorrentSession) { uploadLimit = EngineBandwidth(session: session) }
}
