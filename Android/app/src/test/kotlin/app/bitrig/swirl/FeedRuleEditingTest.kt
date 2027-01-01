package app.bitrig.swirl

import app.bitrig.swirl.engine.FeedCondition
import app.bitrig.swirl.engine.FeedHistoryEntry
import app.bitrig.swirl.engine.FeedPlace
import app.bitrig.swirl.engine.FeedPreviewEntry
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.QualityPreference
import app.bitrig.swirl.engine.SeriesOptions
import app.bitrig.swirl.engine.SeriesStart
import app.bitrig.swirl.ui.categories.SizeUnit
import app.bitrig.swirl.ui.feeds.ConditionDraft
import app.bitrig.swirl.ui.feeds.HistoryFilter
import app.bitrig.swirl.ui.feeds.RuleBlocker
import app.bitrig.swirl.ui.feeds.RuleDraft
import app.bitrig.swirl.ui.feeds.SeriesDraft
import app.bitrig.swirl.ui.feeds.duplicateOf
import app.bitrig.swirl.ui.feeds.fileName
import app.bitrig.swirl.ui.feeds.labelsOf
import app.bitrig.swirl.ui.feeds.moved
import app.bitrig.swirl.ui.feeds.parseStart
import app.bitrig.swirl.ui.feeds.ruleFrom
import app.bitrig.swirl.ui.feeds.rulesReading
import app.bitrig.swirl.ui.feeds.shownHistory
import app.bitrig.swirl.ui.feeds.shownPreview
import app.bitrig.swirl.ui.feeds.startTitle
import app.bitrig.swirl.ui.feeds.suggestedName
import app.bitrig.swirl.ui.feeds.withValue
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the screens of feed rules decide before the engine sees a rule: what's typed, what a rule made from an item is, and what's shown. */
class FeedRuleEditingTest {
  @Test fun readsTheFirstEpisodeTheWaysPeopleWriteIt() {
    assertEquals(SeriesStart(3, 1), parseStart("S03E01"))
    assertEquals(SeriesStart(3, 1), parseStart(" s3e1 "))
    assertEquals(SeriesStart(3, 1), parseStart("S03 E01"))
    assertEquals(SeriesStart(3, 1), parseStart("3x01"))
    assertEquals(SeriesStart(2, 1), parseStart("S02"))
    assertEquals(SeriesStart(4, 1), parseStart("Season 4"))
    assertEquals(SeriesStart(1, 12), parseStart("E12"))
    assertEquals(SeriesStart(date = "2024-03-01"), parseStart("2024-03-01"))
    assertEquals(SeriesStart(date = "2024-03-01"), parseStart("2024.3.1"))
    assertEquals(SeriesStart(date = "2024-02-29"), parseStart("2024-02-29"))
  }

  @Test fun refusesWhatIsNoEpisode() {
    listOf("", "   ", "soon", "2023-02-29", "2024-13-01", "2024-04-31", "S", "E", "1x", "S03E01 and more", "9".repeat(50)).forEach { assertNull(it, parseStart(it)) }
    assertTrue(SeriesDraft(start = "next week").hasStartProblem)
    assertFalse(SeriesDraft(start = "").hasStartProblem)
  }

  @Test fun writesTheFirstEpisodeAsTheEngineDoes() {
    assertEquals("S03E01", startTitle(SeriesStart(3, 1)))
    assertEquals("S12E105", startTitle(SeriesStart(12, 105)))
    assertEquals("2024-03-01", startTitle(SeriesStart(date = "2024-03-01")))
    assertEquals("", startTitle(null))
    // What's read back is what was written.
    assertEquals(SeriesStart(3, 1), parseStart(startTitle(SeriesStart(3, 1))))
  }

  @Test fun leavesOutConditionsThatAreNotFilledIn() {
    assertNull(ConditionDraft(1, FeedCondition.CONTAINS_ALL, text = "  ").condition)
    assertEquals(FeedCondition(FeedCondition.CONTAINS_ANY, text = "2160p, 4K"), ConditionDraft(2, FeedCondition.CONTAINS_ANY, text = " 2160p, 4K ").condition)
    assertNull(ConditionDraft(3, FeedCondition.SIZE, least = "", most = "").condition)
    assertEquals(FeedCondition(FeedCondition.SIZE, atLeast = 1_500_000_000), ConditionDraft(4, FeedCondition.SIZE, least = "1,5", most = "").condition)
    assertEquals(FeedCondition(FeedCondition.SIZE, atLeast = 700_000_000, atMost = 4_000_000_000), ConditionDraft(5, FeedCondition.SIZE, unit = SizeUnit.MB, least = "700", most = "4000").condition)
    assertEquals(FeedCondition(FeedCondition.AGE, atMost = 86_400), ConditionDraft(6, FeedCondition.AGE, age = 86_400).condition)
    assertEquals(FeedCondition(FeedCondition.SEEDS, atLeast = 0), ConditionDraft(7, FeedCondition.SEEDS, seeds = -3).condition)
    assertEquals(1_000, ConditionDraft(8, FeedCondition.MATCHES, text = "a".repeat(5_000)).condition?.text?.length)
    assertTrue(ConditionDraft(9, FeedCondition.SIZE, least = "5", most = "1").isContradictory)
  }

  @Test fun keepsWhatWasTypedWhenTheKindChanges() {
    val words = ConditionDraft(1, FeedCondition.CONTAINS_ALL, text = "expanse")
    assertEquals("expanse", words.copy(type = FeedCondition.SIZE).copy(type = FeedCondition.CONTAINS_NONE).text)
  }

  @Test fun bringsConditionsBackAsTheyWere() {
    listOf(
      FeedCondition(FeedCondition.CONTAINS_ALL, text = "ubuntu lts"), FeedCondition(FeedCondition.SIZE, atLeast = 1_000_000_000, atMost = 4_000_000_000),
      FeedCondition(FeedCondition.SIZE, atMost = 700_000_000), FeedCondition(FeedCondition.AGE, atMost = 7 * 86_400), FeedCondition(FeedCondition.SEEDS, atLeast = 5),
      FeedCondition(FeedCondition.MATCHES, text = """S\d{2}E\d{2}"""), FeedCondition(FeedCondition.CATEGORY, text = "TV"),
    ).forEach { assertEquals(it, ConditionDraft.of(it, 1).condition) }
  }

  @Test fun savesTheRuleAsItIsEdited() {
    val rule = FeedRule(
      "R1", " The Expanse ", feeds = listOf("F1"), conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ALL, text = "expanse")),
      series = SeriesOptions("The Expanse", SeriesStart(3, 1), QualityPreference(1080, "web"), 6 * 3_600.0),
    )
    val draft = RuleDraft.of(rule)
    assertEquals(rule.copy(name = "The Expanse"), draft.current)
    // Turned off, a series and the limits are left out; a place is only there while it's chosen.
    val changed = draft.copy(followsSeries = false, hasPlace = false, place = FeedPlace(folder = "/x"), limitsDownload = true, downloadKB = 500, readsAll = true)
    assertNull(changed.current.series)
    assertNull(changed.current.action.place)
    assertEquals(512_000L, changed.current.action.downloadLimit)
    assertEquals(emptyList<String>(), changed.current.feeds)
    assertEquals(FeedPlace(folder = "/x"), changed.copy(hasPlace = true).current.action.place)
  }

  @Test fun waitsForQualityOnlyWithOne() {
    assertEquals(0.0, SeriesDraft(wait = 86_400.0).options.wait, 0.0)
    assertNull(SeriesDraft().options.quality)
    assertEquals(QualityPreference(avoidsPoorCopies = false), SeriesDraft(avoidsPoorCopies = false).options.quality)
    assertEquals(86_400.0, SeriesDraft(resolution = 2160, wait = 86_400.0).options.wait, 0.0)
    assertEquals(7 * 86_400.0, SeriesDraft(codec = "hevc", wait = 30 * 86_400.0).options.wait, 0.0)
  }

  @Test fun saysWhyARuleCantBeSaved() {
    val rule = RuleDraft.of(FeedRule(feeds = listOf("F1")))
    assertNull(rule.blocker(emptyMap()))
    assertEquals(RuleBlocker.NoFeed, rule.copy(readsAll = false, rule = rule.rule.copy(feeds = emptyList())).blocker(emptyMap()))
    val pattern = ConditionDraft(42, FeedCondition.MATCHES, text = "(")
    assertEquals(RuleBlocker.Pattern("Unbalanced"), rule.copy(conditions = listOf(pattern)).blocker(mapOf(42L to "Unbalanced")))
    // A problem of a condition that's no pattern any more doesn't count.
    assertNull(rule.copy(conditions = listOf(pattern.copy(type = FeedCondition.CONTAINS_ALL))).blocker(mapOf(42L to "Unbalanced")))
    assertEquals(RuleBlocker.Start, rule.copy(followsSeries = true, series = SeriesDraft(start = "soon")).blocker(emptyMap()))
  }

  @Test fun makesARuleFromAnItem() {
    val series = ruleFrom("The.Expanse.S03E01.1080p.WEB.h264-GROUP", "F1")
    assertEquals("The Expanse", series.series?.title)
    assertEquals(listOf("F1"), series.feeds)
    assertTrue(series.conditions.isEmpty())
    assertEquals("", series.id)

    val tagged = ruleFrom("[SubsPlease] Frieren - 12 (1080p) [ABCD1234].mkv", "F2")
    assertEquals(FeedCondition(FeedCondition.CONTAINS_ALL, text = "Frieren - 12"), tagged.conditions.single())

    val film = ruleFrom("Dune Part Two 2024 2160p UHD BluRay x265", "F3")
    assertEquals("Dune Part Two", film.conditions.single().text)
    assertNull(film.series)

    val daily = ruleFrom("The Daily Show 2024 03 01 720p", "F4")
    assertEquals("The Daily Show", daily.name)

    val plain = ruleFrom("ubuntu-24.04-desktop-amd64.iso", "F5")
    assertEquals("ubuntu-24 04-desktop-amd64 iso", plain.conditions.single().text)
    assertTrue(ruleFrom("x".repeat(5_000), "F6").name.length <= 80)
  }

  @Test fun copiesARuleAsANewOne() {
    val copy = duplicateOf(FeedRule("R1", "TV", downloads = 7, lastMatched = 1.0, problem = "Slow", created = 2.0, origin = "F1"))
    assertEquals(FeedRule(name = "TV"), copy)
  }

  @Test fun namesARuleByWhatItFollows() {
    assertEquals("The Expanse", suggestedName(FeedRule(series = SeriesOptions(" The Expanse "))))
    assertEquals("ubuntu lts", suggestedName(FeedRule(conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ALL, text = "\"ubuntu lts\"")))))
    assertNull(suggestedName(FeedRule(conditions = listOf(FeedCondition(FeedCondition.SEEDS, atLeast = 3)))))
  }

  @Test fun countsTheRulesOfAFeed() {
    val rules = listOf(FeedRule("A"), FeedRule("B", feeds = listOf("F1")), FeedRule("C", feeds = listOf("F2")), FeedRule("D", isEnabled = false))
    assertEquals(2, rulesReading(rules, "F1"))
    assertEquals(1, rulesReading(rules, "F3"))
  }

  @Test fun movesARowWhereItIsDropped() {
    assertEquals(listOf("b", "a", "c"), moved(listOf("a", "b", "c"), "a", "b"))
    assertEquals(listOf("c", "a", "b"), moved(listOf("a", "b", "c"), "c", "a"))
    assertEquals(listOf("a", "b", "c"), moved(listOf("a", "b", "c"), "x", "a"))
    assertEquals(listOf("a", "b", "c"), moved(listOf("a", "b", "c"), "a", "a"))
  }

  @Test fun showsWhatThePreviewAndHistoryAreAsked() {
    val entries = listOf(FeedPreviewEntry("1", decision = "download"), FeedPreviewEntry("2", decision = "noMatch"), FeedPreviewEntry("3", decision = "wait"))
    assertEquals(listOf("1", "3"), shownPreview(entries, false).map { it.id })
    assertEquals(3, shownPreview(entries, true).size)

    val history = listOf(
      FeedHistoryEntry("a", 10.0, "R1", feed = "F1"), FeedHistoryEntry("b", 30.0, null, feed = "F1"), FeedHistoryEntry("c", 20.0, "R2", feed = "F2"),
    )
    assertEquals(listOf("b", "c", "a"), shownHistory(history, HistoryFilter.All, null).map { it.id })
    assertEquals(listOf("b"), shownHistory(history, HistoryFilter.ByHand, null).map { it.id })
    assertEquals(listOf("c"), shownHistory(history, HistoryFilter.Rule("R2"), null).map { it.id })
    assertEquals(listOf("b", "a"), shownHistory(history, HistoryFilter.All, "F1").map { it.id })
  }

  @Test fun readsLabelsAndMakesFileNames() {
    assertEquals(listOf("TV", "Films"), labelsOf(" TV, Films ,, TV "))
    assertEquals(20, labelsOf((1..40).joinToString(",")).size)
    assertEquals("TV a b", fileName("TV/a:b", "Rules"))
    assertEquals("Rules", fileName(" \u0000/ ", "Rules"))
  }

  @Test fun offersTheValueThereIsAmongTheChoices() {
    assertEquals(listOf(1, 2, 3), withValue(listOf(1, 3), 2))
    assertEquals(listOf(1, 3), withValue(listOf(1, 3), 3))
    assertEquals(listOf(1, 3), withValue(listOf(1, 3), null))
  }
}
