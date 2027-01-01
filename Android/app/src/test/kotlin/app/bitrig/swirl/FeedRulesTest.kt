package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.FeedCondition
import app.bitrig.swirl.engine.FeedPreview
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.FeedRuleState
import app.bitrig.swirl.engine.FeedState
import app.bitrig.swirl.engine.demo.matches
import app.bitrig.swirl.engine.demo.problem
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the engine says about feeds and their rules, and what the app sends back, as Docs/MOBILE.md describes them. */
class FeedRulesTest {
  @Test fun readsTheRulesTheEngineSends() {
    val text = """
      {"rules":[{"id":"R1","name":"The Expanse","isEnabled":true,"feeds":["F1"],
        "conditions":[{"type":"containsAll","text":"expanse 1080p"},{"type":"size","atMost":4000000000},{"type":"age","atMost":86400},{"type":"seeds","atLeast":5}],
        "series":{"title":"The Expanse","start":{"season":3,"episode":1},"quality":{"resolution":1080,"source":"web","avoidsPoorCopies":true},"wait":21600,
          "takesCorrections":true,"takesSeasonPacks":false},
        "action":{"category":"C1","place":{"cloud":{"account":"A1","path":"TV"}},"startsPaused":false,"priority":4,"downloadLimit":1000000,"labels":["TV"]},
        "created":1735600000,"lastMatched":1735700000.5,"downloads":3,"problem":"The pattern took too long.","fromALaterVersion":true}],
       "history":[{"id":"H1","date":1735700000,"rule":"R1","ruleName":"The Expanse","feed":"F1","feedTitle":"TV","title":"The.Expanse.S03E01.1080p.WEB.h264",
         "episode":"S03E01","outcome":"added","torrent":"abc"},
        {"id":"H2","date":1735600000,"ruleName":"","feed":"F1","feedTitle":"TV","title":"By hand","outcome":"failed","message":"No."}],
       "waiting":[{"id":"R1|the expanse|S3E2","rule":"R1","show":"The Expanse","episode":"S03E02","until":1735720000,"best":"The.Expanse.S03E02.720p"}]}
    """
    val state = EngineClient.json.decodeFromString(FeedRuleState.serializer(), text)
    val rule = state.rules.single()
    assertEquals("The Expanse", rule.name)
    assertEquals(listOf("containsAll", "size", "age", "seeds"), rule.conditions.map { it.type })
    assertEquals(4_000_000_000L, rule.conditions[1].atMost)
    assertEquals(86_400L, rule.conditions[2].atMost)
    assertEquals(5L, rule.conditions[3].atLeast)
    assertEquals(3, rule.series?.start?.season)
    assertEquals(21_600.0, rule.series?.wait ?: 0.0, 0.0)
    assertEquals("A1", rule.action.place?.cloud?.account)
    assertEquals(4, rule.action.priority)
    assertEquals(3, rule.downloads)
    assertNull(state.history[1].rule)
    assertEquals("failed", state.history[1].outcome)
    assertEquals("S03E02", state.waiting.single().episode)
  }

  /** A new rule has no ID yet, and nothing the engine doesn't need is sent. */
  @Test fun sendsRulesTheWayTheEngineReadsThem() {
    val rule = FeedRule(name = "Linux", conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ALL, "ubuntu lts"), FeedCondition(FeedCondition.SEEDS, atLeast = 5)))
    val json = EngineClient.json.encodeToJsonElement(FeedRule.serializer(), rule).jsonObject
    val conditions = json["conditions"]!!.jsonArray
    assertEquals("containsAll", conditions[0].jsonObject["type"]!!.jsonPrimitive.content)
    assertEquals("5", conditions[1].jsonObject["atLeast"]!!.jsonPrimitive.content)
    assertFalse("atMost" in conditions[1].jsonObject)
    assertFalse("series" in json)
    assertEquals("", json["id"]!!.jsonPrimitive.content)
  }

  @Test fun feedsSayHowOftenTheyAreLookedAt() {
    val text = """{"feeds":[{"id":"F1","url":"https://example.org/rss","title":"X","interval":600,"askedInterval":3600,"failures":2,"hasLogin":true},
      {"id":"F2","url":"https://example.org/b","title":"Y","askedInterval":604800}],"downloadsAutomatically":true}"""
    val state = EngineClient.json.decodeFromString(FeedState.serializer(), text)
    assertTrue(state.downloadsAutomatically)
    // Not more often than the feed asks, but its wish only counts up to six hours.
    assertEquals(3_600.0, state.feeds[0].refreshInterval, 0.0)
    assertEquals(21_600.0, state.feeds[1].refreshInterval, 0.0)
    assertTrue(state.feeds[0].hasLogin)
    assertFalse(state.feeds[1].hasLogin)
    assertEquals(2, state.feeds[0].failures)
  }

  @Test fun readsAPreview() {
    val text = """{"entries":[{"id":"F1/1","feedID":"F1","itemID":"1","title":"Show S01E02","feedTitle":"TV","decision":"wait","waitsUntil":1735720000,
      "reasons":[{"kind":"words","fits":true,"text":"It contains “show”."},{"kind":"waiting","fits":true,"text":"It waits up to 6 h for 1080p."}],"episode":"S01E02"}]}"""
    val entry = EngineClient.json.decodeFromString(FeedPreview.serializer(), text).entries.single()
    assertEquals("wait", entry.decision)
    assertEquals(2, entry.reasons.size)
    assertTrue(entry.reasons.all { it.fits })
  }

  /** The sample engine counts the steps of Java's regular expressions, so that a pattern that would take forever is stopped on any phone. */
  @Test fun theSampleEngineStopsAPatternThatWouldTakeForever() {
    // Newer versions of Java remember what they tried for `(a+)+$`, but not for this one.
    assertNull(matches("a*a*a*a*a*a*c", "a".repeat(40) + "b", steps = 100_000))
    assertEquals(true, matches("s\\d+e\\d+", "Show.S01E02.1080p"))
    assertEquals(false, matches("2160p", "Show.S01E02.1080p"))
    assertNotNull(problem("(a)\\1"))
    assertNotNull(problem("(?=a)b"))
    assertNull(problem("(?i)^show[ .]s\\d{2}"))
  }
}
