import CloudStorage
import Foundation

/// The keys of SFTP servers that the saved connections know them by.
extension CloudStore {
  /// The keys saved for the same server, if this connection is saved and still goes there.
  func savedServerKeys(of account: CloudAccount) -> String? {
    guard let saved = self.account(account.id), saved.provider == .sftp, saved[.host] == account[.host], saved[.port] == account[.port] else { return nil }
    return saved.hostKey
  }

  /// Keeps the keys that servers proved since they were connected, so that a key announced before a change is known when it
  /// comes. What a connection learned only counts while it's still saved with the keys that connection started with.
  func keepLearnedKeys() async {
    // A server's copy has no connections of its own to keep keys for, and must leave them to this device's store.
    guard server == nil else { return }
    let learned = LearnedServerKeys.shared.take()
    guard !learned.isEmpty else { return }
    await load()
    var all = accounts, isChanged = false
    for entry in learned {
      guard let index = all.firstIndex(where: { $0.id == entry.account }), all[index].provider == .sftp, all[index].hostKey == entry.basis else { continue }
      all[index].hostKey = entry.lines
      isChanged = true
    }
    guard isChanged, vaultProblem == nil else { return }
    try? await save(all)
  }
}
