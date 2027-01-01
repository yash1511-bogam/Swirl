import Foundation

/// One transfer's account in the memory budget, for whatever keeps that transfer's bytes on their way: the storage
/// itself, the destination it sends them to, and the peers it sends blocks to.
public struct TransferMemory: Sendable {
  public let budget: MemoryBudget
  /// The account's name, which is the transfer's ID.
  public let owner: String

  public init(budget: MemoryBudget, owner: String) {
    self.budget = budget
    self.owner = owner
  }

  /// Counts `bytes` for something that's kept until it has arrived, and waits until there's room for it. Nil if there
  /// never will be room for so much at once, or if the transfer has stopped.
  public func take(_ bytes: Int, as use: MemoryUse = .uploads) async -> MemoryHold? { await budget.take(bytes, for: owner, as: use) }

  /// The same, but only if there's room right now.
  public func takeNow(_ bytes: Int, as use: MemoryUse = .uploads) -> MemoryHold? { budget.takeNow(bytes, for: owner, as: use) }

  /// What the account is promised now, or nil if the transfer isn't running.
  public var guaranteed: Int? { budget.guaranteed(to: owner) }
}

/// What a transfer has to be able to keep in memory at least, so that it always gets on however busy the others are. Its
/// account is promised that much.
enum TransferNeeds {
  /// Blocks on their way to peers. Each peer that's sent anything gets a few of them, whatever the others take.
  static let peers = 1 << 20
  /// What a destination needs for a file until its sink says, which is what most services want to have at once.
  static let sink = 16 << 20

  /// A transfer to a destination: room for one whole piece next to what the sink keeps, so that the sink can always fill
  /// a part while the next piece arrives, and neither has to wait for the other.
  static func destination(pieceLength: Int, sink need: Int = sink) -> Int { peers + max(need, 0) + max(pieceLength, 0) }
}

/// Lets a destination find out whose bytes it's asked to take, without every call having to say so.
public enum TransferMemoryScope {
  /// The account of the transfer that's opening a file at its destination right now.
  @TaskLocal public static var current: TransferMemory?
}

extension TorrentFileSink {
  public func write(_ data: Data, counted hold: MemoryHold) async throws {
    // A sink that keeps nothing has passed them on by the time it returns.
    defer { hold.release(data.count) }
    try await write(data)
  }

  /// Enough for a part of a file and a little more, which is what most services want to have at once.
  public var memoryNeed: Int { TransferNeeds.sink }
}
