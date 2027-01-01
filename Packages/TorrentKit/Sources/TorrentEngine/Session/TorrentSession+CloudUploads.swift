import Foundation

/// One limit for everything this device sends to the cloud, `CloudTransferSettings.uploadLimit`. Transfers straight to
/// the cloud and their copies take from it in the engine. The apps' own uploads take from it here: files from this device,
/// copies through it, folders kept in step and videos. All of them take it in the same steps (`LimiterChain.acquire`), so
/// the limit holds for all of them together, and each gets about the same share of it while others wait too.
extension TorrentSession {
  /// Waits until `bytes` more may go to the cloud, and counts them. Returns at once without a limit.
  public nonisolated func takeCloudUpload(_ bytes: Int) async { await LimiterChain(limiters: [cloudUpload]).acquire(bytes) }
}
