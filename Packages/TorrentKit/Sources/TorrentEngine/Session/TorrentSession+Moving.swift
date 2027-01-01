import Foundation

/// "Move Files To…" on every device and from afar: the files of transfers move as a batch (Batch.swift), never one after
/// another from a loop that forgets where it was. The batch is in the library before anything moves, and so is each
/// transfer's move (Relocation.swift): to another drive its files are copied, read back and compared, and only then is the
/// original removed. When Swirl is closed or ends in the middle, the move under way is finished or undone at the next start,
/// and the batch goes on from there. Its progress is in `categoryEvents`, and once it's done it can be undone.
extension TorrentSession {
  /// Moves the files of these transfers into `directory`, one after another. Transfers that went to the cloud stay where they
  /// are; one whose name is taken there gets a free one with a number, and nothing there is replaced.
  /// - Returns: The batch's ID, for its progress and for undoing it.
  @discardableResult
  public func move(_ ids: [TorrentID], to directory: URL) async -> String {
    var request = TransferChange()
    request.folder = directory.path
    return await change(ids, request)
  }

  /// Whether a batch is being worked on now.
  var isWorkingOnBatches: Bool { categoryWork.state.withLock { $0.isRunningBatches } }

  /// At shutdown, before the transfers stop: batches stop after the transfer they're at and go on from there at the next start.
  /// This waits a moment for that one. A copy to another drive that takes longer goes on meanwhile and is noted in the library,
  /// so should Swirl end before it's done, it's finished or undone at the next start (`Relocation.recover`).
  func stopBatches() async {
    categoryWork.state.withLock { $0.isStopping = true }
    for _ in 0..<500 where isWorkingOnBatches { try? await Task.sleep(for: .milliseconds(10)) }
  }
}
