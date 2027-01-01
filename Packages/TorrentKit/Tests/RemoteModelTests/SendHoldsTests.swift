import Foundation
import Testing
@testable import RemoteModel

/// What a device keeps seeding for the servers it sent transfers to (SendHolds.swift): each hold ends when that server has the transfer,
/// when the server isn't paired any more, or after a week, and a transfer sent to two servers waits for both.
@Suite struct SendHoldsTests {
  static let film = String(repeating: "ab", count: 20)
  static let song = String(repeating: "cd", count: 20)
  static let start = Date(timeIntervalSince1970: 1_800_000_000)

  @Test func endsWhenTheServerHasIt() {
    var holds = SendHolds()
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start)
    holds.add(server: "mini", there: Self.song, here: Self.song, at: Self.start)
    // Another server's word, or another transfer's, ends nothing.
    let otherServer = holds.finished(server: "nas", there: Self.film)
    let otherTransfer = holds.finished(server: "mini", there: String(repeating: "ef", count: 20))
    let finished = holds.finished(server: "mini", there: Self.film)
    #expect(otherServer.isEmpty)
    #expect(otherTransfer.isEmpty)
    #expect(finished == [Self.film])
    #expect(holds.holds.map(\.here) == [Self.song])
    // Said twice, it ends nothing more.
    let again = holds.finished(server: "mini", there: Self.film)
    #expect(again.isEmpty)
  }

  @Test func aTransferSentToTwoServersWaitsForBoth() {
    var holds = SendHolds()
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start)
    holds.add(server: "nas", there: Self.film, here: Self.film, at: Self.start)
    let first = holds.finished(server: "mini", there: Self.film)
    let second = holds.finished(server: "nas", there: Self.film)
    #expect(first.isEmpty)
    #expect(second == [Self.film])
    #expect(holds.holds.isEmpty)
  }

  @Test func sendingAgainKeepsOneHold() {
    var holds = SendHolds()
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start)
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start.addingTimeInterval(60))
    #expect(holds.holds.count == 1)
    #expect(holds.holds.first?.since == Self.start.addingTimeInterval(60))
  }

  @Test func forgottenServersAndOldHoldsEnd() {
    var holds = SendHolds()
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start)
    holds.add(server: "gone", there: Self.song, here: Self.song, at: Self.start)
    let forgotten = holds.tidy(paired: ["mini"], now: Self.start.addingTimeInterval(3_600))
    #expect(forgotten == [Self.song])
    // Six days on, it still waits; after a week it ends, and so does one from a time the clock was set back from.
    let sixDays = holds.tidy(paired: ["mini"], now: Self.start.addingTimeInterval(6 * 86_400))
    let eightDays = holds.tidy(paired: ["mini"], now: Self.start.addingTimeInterval(8 * 86_400))
    #expect(sixDays.isEmpty)
    #expect(eightDays == [Self.film])
    holds.add(server: "mini", there: Self.film, here: Self.film, at: Self.start)
    let setBack = holds.tidy(paired: ["mini"], now: Self.start.addingTimeInterval(-8 * 86_400))
    #expect(setBack == [Self.film])
  }

  @Test func keepsAtMostItsLimitAndSurvivesBeingKept() throws {
    var holds = SendHolds()
    for index in 0..<(SendHolds.limit + 3) {
      let id = String(format: "%040lx", index)
      holds.add(server: "mini", there: id, here: id, at: Self.start)
    }
    #expect(holds.holds.count == SendHolds.limit)
    #expect(holds.holds.first?.here == String(format: "%040lx", 3))
    let kept = try JSONDecoder().decode(SendHolds.self, from: try JSONEncoder().encode(holds))
    #expect(kept == holds)
  }
}
