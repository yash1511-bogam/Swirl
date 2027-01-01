import CloudStorage
import Foundation
import TorrentEngine

/// The engine's memory budget, for everything that's sent to the cloud: torrents, uploads from this device, and videos.
/// CloudStorage doesn't know the engine, so this is how its writers count what they keep. A writer of its own gets an
/// account of its own, and one that's opened for a torrent's file counts in the transfer's account, next to its pieces.
struct BudgetMemory: CloudMemory {
  let budget: MemoryBudget

  init(_ budget: MemoryBudget) { self.budget = budget }

  func open(need: Int) async throws -> any CloudMemoryAccount {
    // No account is ever promised more, so a writer that needs more could never get on.
    guard need <= budget.largestPromise else { throw CloudError.notEnoughMemory(Int64(need)) }
    let owner = "cloud " + UUID().uuidString
    guard await budget.openWhenPossible(owner, guaranteed: need) else { throw CancellationError() }
    return BudgetAccount(TransferMemory(budget: budget, owner: owner), isOwn: true)
  }

  /// A transfer's account, for the writer of one of its files. The writer doesn't close it: the transfer does.
  static func account(for memory: TransferMemory) -> any CloudMemoryAccount { BudgetAccount(memory, isOwn: false) }
}

private struct BudgetAccount: CloudMemoryAccount {
  let memory: TransferMemory
  let isOwn: Bool

  init(_ memory: TransferMemory, isOwn: Bool) {
    self.memory = memory
    self.isOwn = isOwn
  }

  func hold(_ bytes: Int) async -> (any CloudMemoryHold)? {
    guard let hold = await memory.take(bytes, as: .uploads) else { return nil }
    return EngineHold(hold)
  }

  func holdNow(_ bytes: Int) -> (any CloudMemoryHold)? {
    guard let hold = memory.takeNow(bytes, as: .uploads) else { return nil }
    return EngineHold(hold)
  }

  var most: Int { memory.budget.largestPromise }

  func close() { if isOwn { memory.budget.close(memory.owner) } }
}

/// One of the engine's holds, the way CloudStorage knows them. What's left of it goes back when nobody keeps it anymore.
struct EngineHold: CloudMemoryHold {
  let hold: MemoryHold

  init(_ hold: MemoryHold) { self.hold = hold }

  func release(_ bytes: Int) { hold.release(bytes) }
}

extension TorrentSession {
  /// From now on, everything that's sent to the cloud counts what it keeps in this session's memory budget, like the
  /// transfers do. Called once, where the app starts.
  nonisolated func countCloudMemory() { CloudMemoryScope.shared = BudgetMemory(memoryBudget) }
}

extension CloudVerification {
  /// The same, as the engine notes it with each of a torrent's files.
  var fileCheck: FileCheck { FileCheck(rawValue: rawValue) ?? .notChecked }
}

extension FileCheck {
  /// What's shown with each file of a torrent that went to the cloud.
  var title: String { verification.title }
  var explanation: String { verification.explanation }
  var verification: CloudVerification { CloudVerification(rawValue: rawValue) ?? .notChecked }
}
