import Foundation
import Testing
@testable import TorrentEngine

/// Items that rules turned down only for what their feed can still change, such as too few seeds, are judged again while
/// the feed lists them, for a week at most, and nothing is taken twice.
extension FeedRuleTests {
  static func seeded() -> FeedRule { FeedRule(name: "Seeded Ubuntu", conditions: [.containsAll("ubuntu"), .seeds(atLeast: 10)]) }

  @Test func anItemIsTakenOnceItsSeedsCome() {
    var engine = Self.engine([Self.seeded()])
    var item = Self.item("Ubuntu 26.04 Desktop", seeds: 3)
    #expect(engine.decide([item]).isEmpty)
    #expect(engine.ledger.isUndecided(item))
    // The next look at the feed lists it with more seeds.
    item.seeds = 12
    engine.now = Self.now.addingTimeInterval(3_600)
    let taken = engine.decide([], again: [item])
    #expect(taken.map(\.candidate.title) == ["Ubuntu 26.04 Desktop"])
    #expect(!engine.ledger.isUndecided(item))
    // A third look doesn't take it again, also before the app noted that it was added.
    engine.now = Self.now.addingTimeInterval(7_200)
    #expect(engine.decide([], again: [item]).isEmpty)
    item.isDownloaded = true
    #expect(engine.decide([], again: [item]).isEmpty)
  }

  @Test func whatCantChangeIsNotLookedAtAgain() {
    var engine = Self.engine([Self.seeded(), FeedRule(name: "Large", conditions: [.size(atLeast: 1_000_000_000, atMost: nil)])])
    let other = Self.item("Fedora 44 Workstation", size: 2_000, seeds: 3)
    let small = Self.item("Debian 13", size: 500_000_000, seeds: 50)
    #expect(engine.decide([other, small]).isEmpty)
    #expect(!engine.ledger.isUndecided(other))
    #expect(!engine.ledger.isUndecided(small))
    #expect(engine.ledger.undecided.isEmpty)
  }

  @Test func aSizeTheFeedGivesLaterCounts() {
    var engine = Self.engine([FeedRule(name: "Large", conditions: [.size(atLeast: 1_000_000_000, atMost: nil)])])
    var item = Self.item("Debian 13 DVD")
    #expect(engine.decide([item]).isEmpty)
    #expect(engine.ledger.isUndecided(item))
    item.size = 4_000_000_000
    #expect(engine.decide([], again: [item]).count == 1)
    #expect(engine.ledger.undecided.isEmpty)
  }

  @Test func itemsAreLookedAtAgainForAWeekAtMost() {
    var engine = Self.engine([Self.seeded()])
    var item = Self.item("Ubuntu 26.04 Server", seeds: 1)
    #expect(engine.decide([item]).isEmpty)
    item.seeds = 40
    engine.now = Self.now.addingTimeInterval(SeriesLedger.undecidedLifetime + 60)
    #expect(engine.decide([], again: [item]).isEmpty)
    #expect(engine.ledger.undecided.isEmpty)
    // One first seen more than a week ago isn't noted at all.
    var late = Self.engine([Self.seeded()])
    #expect(late.decide([Self.item("Ubuntu 24.04 Server", seeds: 1, age: 8 * 86_400)]).isEmpty)
    #expect(late.ledger.undecided.isEmpty)
  }

  /// An item a feed lists twice, or that's new and listed again, is judged once.
  @Test func anItemListedTwiceIsTakenOnce() {
    var engine = Self.engine([Self.seeded()])
    var item = Self.item("Ubuntu 26.04 Desktop", seeds: 3)
    _ = engine.decide([item])
    item.seeds = 30
    #expect(engine.decide([item], again: [item, item]).count == 1)
  }

  @Test func onePassWithOneRuleLeavesWhatOthersLeftOpen() {
    let fresh = FeedRule(name: "Fresh and seeded", conditions: [.seeds(atLeast: 10), .age(atMost: 86_400)])
    let words = FeedRule(name: "Fedora", conditions: [.containsAll("fedora")])
    var engine = Self.engine([fresh, words])
    let item = Self.item("Ubuntu 26.04 Desktop", seeds: 3)
    #expect(engine.decide([item]).isEmpty)
    // "Apply now" tries one rule, and leaves what the others turned down for a while as it was.
    #expect(engine.decide([item], only: words.id).isEmpty)
    #expect(engine.ledger.isUndecided(item))
    // A look with every rule settles it once it's too old for the rule that waited for its seeds.
    engine.now = Self.now.addingTimeInterval(2 * 86_400)
    #expect(engine.decide([], again: [item]).isEmpty)
    #expect(!engine.ledger.isUndecided(item))
  }

  /// The rule that comes first still gets an item when its seeds come, as if it had had them at once, and a series rule
  /// that waited with it for a better quality doesn't take it a second time.
  @Test func theFirstRuleStillDecidesLater() {
    let first = FeedRule(name: "Seeded Severance", conditions: [.containsAll("severance"), .seeds(atLeast: 10)])
    let series = Self.severance(SeriesOptions(title: "Severance", quality: QualityPreference(resolution: 2160), wait: 3_600))
    var engine = Self.engine([first, series])
    var item = Self.item("Severance S02E05 1080p WEB h264", seeds: 3)
    #expect(engine.decide([item]).isEmpty)
    #expect(engine.ledger.waiting[series.id.uuidString]?.isEmpty == false)
    #expect(engine.ledger.isUndecided(item))
    item.seeds = 11
    let taken = engine.decide([], again: [item])
    #expect(taken.map(\.rule) == [first.id])
    engine.now = Self.now.addingTimeInterval(2 * 3_600)
    #expect(engine.expire().isEmpty)
  }

  /// A hostile feed can't make the list grow without end.
  @Test func theListOfItemsToLookAtAgainHasALimit() {
    var engine = Self.engine([Self.seeded()])
    let items = (0..<(SeriesLedger.maximumUndecided + 100)).map { Self.item("Ubuntu build \($0)", seeds: 0, age: Double($0)) }
    #expect(engine.decide(items).isEmpty)
    #expect(engine.ledger.undecided.count == SeriesLedger.maximumUndecided)
  }

  /// Ledgers of earlier versions have no such list, and the list is kept.
  @Test func theListIsSavedAndOldLedgersOpen() throws {
    let old = try JSONDecoder().decode(SeriesLedger.self, from: Data(#"{"version":1,"taken":{},"waiting":{}}"#.utf8))
    #expect(old.undecided.isEmpty)
    var engine = Self.engine([Self.seeded()])
    let item = Self.item("Ubuntu 26.04 Desktop", seeds: 3)
    _ = engine.decide([item])
    let reread = try JSONDecoder().decode(SeriesLedger.self, from: try JSONEncoder().encode(engine.ledger))
    #expect(reread == engine.ledger)
    #expect(reread.isUndecided(item))
  }
}
