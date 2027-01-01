import Foundation
import Testing
import TorrentEngine
@testable import Swirl

/// "New Rule from This Item…" on the Mac, iPhone and iPad: what the rule that's proposed for a feed's item takes.
@Suite struct FeedRuleFromItemTests {
  private func item(_ title: String) -> FeedItem { FeedItem(id: "1", feedID: UUID(), title: title) }

  @Test func anEpisodeProposesItsSeriesFromThere() {
    let episode = item("Some Show S02E05 1080p WEB-DL")
    let rule = FeedRule.taking(episode)
    #expect(rule.name == "Some Show")
    #expect(rule.feeds == [episode.feedID])
    #expect(rule.series?.title == "Some Show")
    #expect(rule.series?.start == .episode(season: 2, episode: 5))
    #expect(rule.conditions.isEmpty)
  }

  @Test func anythingElseProposesItsName() {
    let rule = FeedRule.taking(item("Fedora Workstation Live"))
    #expect(rule.series == nil)
    #expect(rule.conditions == [.containsAll(rule.name)])
    // A long title still makes a name and words that a rule can have.
    let long = FeedRule.taking(item(String(repeating: "word ", count: 400)))
    #expect(long.name.count <= 80)
    guard case .containsAll(let words)? = long.conditions.first else {
      Issue.record("It has no words")
      return
    }
    #expect(words.count <= FeedCondition.maximumTextLength)
  }
}
