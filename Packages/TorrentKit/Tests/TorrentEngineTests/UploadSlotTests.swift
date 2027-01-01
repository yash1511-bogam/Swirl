import Foundation
import Testing
@testable import TorrentEngine

/// Automatic upload slots (UploadSlots.swift) on a line that's simulated in rounds of ten seconds of its own time.
@Suite("Upload slots", .timeLimit(.minutes(1)))
struct UploadSlotTests {
  /// A transfer whose peers all want everything and each take at most `peer` bytes a second, on a line that carries
  /// `capacity`. With `isKnown`, a limit or uTP says when it's nearly full, as the controller measures it; without, nothing
  /// does.
  struct Line {
    var capacity: Double
    var peer = 100.0 * 1024
    var isKnown = true

    /// What a round with `slots` regular slots and the optimistic one carries.
    func round(slots: Int) -> (upload: Double, rates: [(rate: Double, wantedMore: Bool)], hasRoom: Bool) {
      let peers = slots + 1
      let upload = min(capacity, Double(peers) * peer)
      let rates = Array(repeating: (rate: upload / Double(peers), wantedMore: true), count: peers)
      // At 85% of a limit, a transfer counts as held back by it (TorrentController.heldShare).
      return (upload, rates, !isKnown || upload < capacity * 0.85)
    }
  }

  /// Rounds as the controller has them: the rate-based rule with the most as its ceiling, then the tuner. The ceilings, one
  /// a round.
  static func run(_ tuner: inout UploadSlotTuner, slots: inout Int, base: Int, line: Line, rounds: Range<Int>) -> [Int] {
    var ceilings: [Int] = []
    for round in rounds {
      let measured = line.round(slots: slots)
      let wanted = Choker.slots(rates: measured.rates, ceiling: UploadSlotTuner.most(base))
      let ceiling = tuner.next(
        UploadSlotTuner.Round(upload: measured.upload, slots: slots, wanted: wanted, waiting: 40, hasRoom: measured.hasRoom), base: base, now: round * 10)
      slots = min(wanted, ceiling)
      ceilings.append(ceiling)
    }
    return ceilings
  }

  @Test func goesAboveTheSetNumberWhileTheLineHasRoomAndBackWhenItHasNone() {
    var tuner = UploadSlotTuner()
    var slots = 6
    // 10 MiB/s has room for a hundred peers of 100 KiB/s: one more slot a round, up to four times the set number.
    let wide = Self.run(&tuner, slots: &slots, base: 6, line: Line(capacity: 10 * 1024 * 1024), rounds: 0..<30)
    let reached = wide.firstIndex(of: 24) ?? wide.count
    #expect(wide.first == 7)
    #expect(reached <= 20, "Slots: \(wide)")
    #expect(wide.max() == 24 && wide.last == 24 && slots == 24)
    // The line narrows to 500 KiB/s, which five peers fill: the slots above the set number only divide it, and go again.
    let narrow = Self.run(&tuner, slots: &slots, base: 6, line: Line(capacity: 500 * 1024), rounds: 30..<80)
    let neverOpens = zip(narrow, narrow.dropFirst()).allSatisfy { pair in pair.0 >= pair.1 }
    #expect(narrow.last == 6 && slots == 6, "Slots: \(narrow)")
    #expect(neverOpens, "It never opens one while the line is full: \(narrow)")
    // Wide again: they open again.
    let again = Self.run(&tuner, slots: &slots, base: 6, line: Line(capacity: 10 * 1024 * 1024), rounds: 80..<110)
    #expect(again.last == 24 && slots == 24, "Slots: \(again)")
  }

  @Test func slotsThatAddNothingCloseAgainAndAreTriedLessOften() {
    // Seven peers fill 700 KiB/s, and nothing says so: no limit, and no uTP. Each slot more is a try that's taken back, and
    // the tries come ever more rarely, so slots that add nothing are open for only a few rounds of the hour.
    var tuner = UploadSlotTuner()
    var slots = 6
    let hour = Self.run(&tuner, slots: &slots, base: 6, line: Line(capacity: 700 * 1024, isKnown: false), rounds: 0..<360)
    let opened = hour.filter { $0 > 6 }.count
    #expect(hour.max() == 7 && hour.last == 6)
    #expect(opened <= 12, "Slots above the set number in \(opened) rounds")
    // A limit that the set number fills already: nothing above it is ever tried.
    var limited = UploadSlotTuner()
    var held = 6
    let capped = Self.run(&limited, slots: &held, base: 6, line: Line(capacity: 600 * 1024), rounds: 0..<60)
    #expect(capped.allSatisfy { $0 == 6 })
  }

  @Test func opensNothingForNobodyAndNeverMoreThanTheMost() {
    #expect(UploadSlotTuner.most(1) == 4 && UploadSlotTuner.most(6) == 24 && UploadSlotTuner.most(13) == 50 && UploadSlotTuner.most(80) == 80)
    // Nobody waits for a slot: there's no one to give another to.
    var idle = UploadSlotTuner()
    let alone = UploadSlotTuner.Round(upload: 700 * 1024, slots: 6, wanted: 8, waiting: 0, hasRoom: true)
    var ceilings: [Int] = []
    for round in 0..<20 { ceilings.append(idle.next(alone, base: 6, now: round * 10)) }
    #expect(ceilings.allSatisfy { $0 == 6 })
    // 50 set: there's nothing above it.
    var full = UploadSlotTuner()
    let busy = UploadSlotTuner.Round(upload: 5000 * 1024, slots: 50, wanted: 51, waiting: 10, hasRoom: true)
    ceilings = []
    for round in 0..<20 { ceilings.append(full.next(busy, base: 50, now: round * 10)) }
    #expect(ceilings.allSatisfy { $0 == 50 })
    // A slow line, where the rate-based rule gives fewer than the set number: nothing above it either.
    var slow = UploadSlotTuner()
    let thin = UploadSlotTuner.Round(upload: 6 * 1024, slots: 2, wanted: 2, waiting: 10, hasRoom: true)
    ceilings = []
    for round in 0..<20 { ceilings.append(slow.next(thin, base: 6, now: round * 10)) }
    #expect(ceilings.allSatisfy { $0 == 6 } && slow.extra == 0)
  }
}
