import DownloadKit
import Foundation

/// What web downloads share with the torrents: the limits for everything and the memory budget. DownloadKit doesn't know
/// the engine, so the app hands these over when it makes its `DownloadEngine`.
extension TorrentSession {
  /// What web downloads receive counts against the limits for everything, the same that torrents and their web seeds
  /// count against, so that a limit holds for all of Swirl's downloading together, also the alternative one.
  public nonisolated var webDownloadBandwidth: any DownloadBandwidth { WebSeedBandwidth(limits: LimiterChain(limiters: [globalDownload])) }

  /// Web downloads keep what's on its way in this session's memory budget, in accounts of their own (`MemoryUse.webDownloads`).
  public nonisolated var webDownloadMemory: any DownloadMemory { WebDownloadMemory(budget: memoryBudget) }
}

/// The engine's memory budget, the way DownloadKit knows it.
struct WebDownloadMemory: DownloadMemory {
  let budget: MemoryBudget

  func open(_ owner: String, need: Int) async -> any DownloadMemoryAccount {
    let account = "web " + owner
    // No account is ever promised more, so a larger need is promised what can be, and waits for the rest as it goes.
    let isOpen = await budget.openWhenPossible(account, guaranteed: min(max(need, 0), budget.largestPromise))
    return WebDownloadAccount(budget: budget, owner: account, isOpen: isOpen)
  }
}

private struct WebDownloadAccount: DownloadMemoryAccount {
  let budget: MemoryBudget
  let owner: String
  /// False when the download was stopped while it waited for room: then nothing more is given.
  let isOpen: Bool

  func hold(_ bytes: Int) async -> (any DownloadMemoryHold)? {
    guard isOpen, let hold = await budget.take(bytes, for: owner, as: .webDownloads) else { return nil }
    return WebDownloadHold(hold: hold)
  }

  func holdNow(_ bytes: Int) -> (any DownloadMemoryHold)? {
    guard isOpen, let hold = budget.takeNow(bytes, for: owner, as: .webDownloads) else { return nil }
    return WebDownloadHold(hold: hold)
  }

  func close() { if isOpen { budget.close(owner) } }
}

/// What's left of it goes back when nobody keeps it anymore.
private struct WebDownloadHold: DownloadMemoryHold {
  let hold: MemoryHold

  func release(_ bytes: Int) { hold.release(bytes) }
}
