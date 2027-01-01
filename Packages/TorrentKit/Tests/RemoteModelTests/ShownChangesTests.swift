import Foundation
import Testing
@testable import RemoteModel

/// This device's changes to a paired server's feeds, uploads and the like, as the apps' mirror of a server keeps them
/// (ServerMirror.swift): shown at once over the server's state, taken back when the server refuses, and settled once the
/// server said yes or never answered. Times are given, so nothing waits.
@Suite("Changes shown before a server confirms them", .timeLimit(.minutes(1)))
struct ShownChangesTests {
  enum Topic: Hashable { case feeds, uploads }

  /// A little of what the mirror shows.
  struct Shown: Equatable {
    var feeds: [String] = []
    var isHeld = false
  }

  let start = Date(timeIntervalSince1970: 1_700_000_000)
  let server = Shown(feeds: ["News", "Films", "Music"], isHeld: false)

  @Test func showsAChangeAtOnceAndInOrder() {
    var changes = ShownChanges<Shown, Topic>()
    #expect(changes.isEmpty && changes.shown(over: server) == server)
    let removal = changes.add([.feeds], at: start) { $0.feeds.removeAll { $0 == "Films" } }
    let renaming = changes.add([.feeds], at: start) { shown in shown.feeds = shown.feeds.map { $0 == "Music" ? "Songs" : $0 } }
    #expect(removal != renaming)
    #expect(changes.shown(over: server) == Shown(feeds: ["News", "Songs"], isHeld: false))
    // The server's newer state shows through wherever no change covers it.
    let newer = Shown(feeds: ["News", "Films", "Music", "Talks"], isHeld: true)
    #expect(changes.shown(over: newer) == Shown(feeds: ["News", "Songs", "Talks"], isHeld: true))
  }

  /// A refused change goes at once and puts back what the server has; the others stay.
  @Test func aRefusalPutsBackWhatTheServerHas() {
    var changes = ShownChanges<Shown, Topic>()
    let held = changes.add([.uploads], at: start) { $0.isHeld = true }
    let removal = changes.add([.feeds], at: start) { $0.feeds.removeAll { $0 == "News" } }
    #expect(changes.shown(over: server) == Shown(feeds: ["Films", "Music"], isHeld: true))
    let refused = changes.refuse(removal)
    #expect(refused == [.feeds])
    #expect(changes.shown(over: server) == Shown(feeds: ["News", "Films", "Music"], isHeld: true))
    // An answer that comes twice, or for a change that's gone, shows nothing again.
    let again = changes.refuse(removal), unknown = changes.refuse(9_999)
    #expect(again.isEmpty && unknown.isEmpty)
    let last = changes.refuse(held)
    #expect(last == [.uploads])
    #expect(changes.isEmpty && changes.shown(over: server) == server)
  }

  /// A confirmed change stays until the server's state has had time to show it, then goes, whatever the state says.
  @Test func aConfirmedChangeStaysForItsGrace() {
    var changes = ShownChanges<Shown, Topic>()
    let id = changes.add([.uploads], at: start) { $0.isHeld = true }
    let answered = start.addingTimeInterval(1)
    changes.confirm(id, at: answered)
    #expect(changes.changes.first?.confirmed == answered)
    changes.settle(at: answered.addingTimeInterval(PendingChanges.grace - 0.5))
    #expect(changes.shown(over: server).isHeld)
    changes.settle(at: answered.addingTimeInterval(PendingChanges.grace))
    #expect(changes.isEmpty && !changes.shown(over: server).isHeld)
    // A late answer for a change that settled brings nothing back.
    changes.confirm(id, at: answered.addingTimeInterval(60))
    #expect(changes.isEmpty)
  }

  /// One that never gets an answer, such as when the connection went away mid-call, goes after the patience, not before.
  @Test func anUnansweredChangeGoesAfterThePatience() {
    var changes = ShownChanges<Shown, Topic>()
    _ = changes.add([.feeds], at: start) { $0.feeds = [] }
    let confirmed = changes.add([.uploads], at: start) { $0.isHeld = true }
    changes.confirm(confirmed, at: start)
    changes.settle(at: start.addingTimeInterval(PendingChanges.grace))
    #expect(changes.changes.count == 1 && changes.shown(over: server).feeds.isEmpty)
    changes.settle(at: start.addingTimeInterval(PendingChanges.patience - 1))
    #expect(changes.changes.count == 1)
    changes.settle(at: start.addingTimeInterval(PendingChanges.patience))
    #expect(changes.isEmpty && changes.shown(over: server) == server)
  }

  /// Settling keeps the order of what's left, and numbers are never given twice, also after changes went.
  @Test func keepsOrderAndNumbers() {
    var changes = ShownChanges<Shown, Topic>()
    let first = changes.add([.feeds], at: start) { $0.feeds.append("A") }
    let second = changes.add([.feeds], at: start.addingTimeInterval(10)) { $0.feeds.append("B") }
    changes.refuse(first)
    let third = changes.add([.feeds], at: start.addingTimeInterval(20)) { $0.feeds.append("C") }
    #expect(Set([first, second, third]).count == 3)
    changes.settle(at: start.addingTimeInterval(PendingChanges.patience + 15))
    #expect(changes.changes.map(\.id) == [third])
    #expect(changes.shown(over: Shown()).feeds == ["C"])
  }
}
