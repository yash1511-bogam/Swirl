import Foundation

/// Automatic upload slots: more regular slots than the set number while the line has room for them, and fewer again
/// once they don't make uploads faster. The other choice is the set number as the most, as before.
///
/// The controller asks it every round, every ten seconds, with what the round carried (TorrentController+UploadSlots.swift).
/// Below the set number nothing changes: the rate-based rule gives a slow line fewer slots either way (`Choker.slots`).
/// - **One more** is tried while every slot is busy, someone waits for one, each slot got its share by that rule, and no
///   limit and no full line held the transfer back: then every unchoked peer takes what it can, and there's room for
///   another. The next round says whether uploads got faster by at least half of what a slot carried before. If they
///   didn't, the slot closes again, and the next try waits twice as long as the last one, up to ten minutes.
/// - **One fewer** is tried while a limit or the line holds the transfer back for a while: then more slots only divide what
///   there is. A slot whose going makes uploads slower by as much comes back, and the next such try waits longer.
/// - Never more than four times the set number, or 50, and never more than that rule gives.
///
/// It keeps no clock: the controller says the time in seconds, and the tests use their own.
struct UploadSlotTuner: Sendable {
  /// What the controller measured of the last round.
  struct Round: Sendable, Equatable {
    /// Bytes a second that the transfer sent in the round, to all its peers.
    var upload: Double
    /// The regular slots it had.
    var slots: Int
    /// The slots the rate-based rule would give now, with `most(_:)` as the ceiling (`Choker.slots`): before anything was
    /// measured, the slots there are.
    var wanted: Int
    /// Interested peers that wait for a slot.
    var waiting: Int
    /// Nothing held the transfer back: no limit on it was nearly used up, and the line didn't look full.
    var hasRoom: Bool
  }

  /// A slot that was opened or closed to see what it does.
  private struct Trial: Sendable {
    var opened: Bool
    var before: Double
    var slots: Int
  }

  /// Slots above the set number now.
  private(set) var extra = 0
  private var trial: Trial?
  /// After a try that went wrong, no slot is opened before `openAfter`, or closed before `closeAfter`.
  private var openAfter = 0
  private var closeAfter = 0
  private var openWait = UploadSlotTuner.shortestWait
  private var closeWait = UploadSlotTuner.shortestWait
  /// Rounds in a row in which a limit or the line held the transfer back.
  private var heldRounds = 0

  /// Seconds before the next try after one that went wrong, doubled each time up to the longest.
  static let shortestWait = 30
  static let longestWait = 600
  /// Rounds held back in a row before a slot above the set number is taken away to see.
  static let heldFor = 3
  /// What a slot has to add, or takes along when it goes, to count: this share of what each slot carried, at least
  /// `minimumGain` bytes a second.
  static let share = 0.5
  static let minimumGain = 2.0 * 1024
  /// The most slots there are: four times the set number, no more than 50 unless the set number is higher.
  static let factor = 4
  static let largest = 50

  init() {}

  static func most(_ base: Int) -> Int { max(base, min(base * factor, largest)) }

  /// The most regular slots for the next round: the set number, and the slots above it that proved their worth.
  mutating func next(_ round: Round, base: Int, now: Int) -> Int {
    let base = max(base, 1)
    let most = Self.most(base)
    heldRounds = round.hasRoom ? 0 : heldRounds + 1
    var closesNext = false
    if let tried = trial {
      trial = nil
      let worth = max(tried.before / Double(max(tried.slots, 1)) * Self.share, Self.minimumGain)
      if tried.opened {
        if round.slots > tried.slots, round.upload - tried.before >= worth {
          // Uploads got faster: the next one may follow at once.
          openWait = Self.shortestWait
        } else {
          extra -= 1
          openAfter = now + openWait
          openWait = min(openWait * 2, Self.longestWait)
        }
      } else if tried.before - round.upload >= worth {
        // It carried its share after all: it comes back, and the next try waits longer.
        extra += 1
        heldRounds = 0
        closeAfter = now + closeWait
        closeWait = min(closeWait * 2, Self.longestWait)
      } else {
        // Uploads are as fast without it. While they're still held back, the next one goes too.
        closeWait = Self.shortestWait
        closesNext = !round.hasRoom
      }
    }
    if extra > 0, heldRounds >= Self.heldFor || closesNext, now >= closeAfter {
      trial = Trial(opened: false, before: round.upload, slots: round.slots)
      extra -= 1
      heldRounds = 0
    } else if round.hasRoom, round.waiting > 0, round.slots >= base + extra, round.wanted > round.slots, base + extra < most, now >= openAfter {
      trial = Trial(opened: true, before: round.upload, slots: round.slots)
      extra += 1
    }
    // Above the set number too, only as many as each get a useful share of the line.
    extra = min(max(extra, 0), max(min(round.wanted, most) - base, 0))
    return base + extra
  }

  /// Starts again from the set number, such as when the person turns it off or the transfer paused a while.
  mutating func reset() { self = UploadSlotTuner() }
}
