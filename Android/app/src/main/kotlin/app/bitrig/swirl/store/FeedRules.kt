package app.bitrig.swirl.store

import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.FeedHistory
import app.bitrig.swirl.engine.FeedHistoryEntry
import app.bitrig.swirl.engine.FeedImportResult
import app.bitrig.swirl.engine.FeedPreview
import app.bitrig.swirl.engine.FeedPreviewEntry
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.FeedRuleState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/**
 * Feeds' rules, what they downloaded and what waits for a better quality, and what goes with feeds beyond `FeedStore`: logins,
 * how often each is looked at, and moving feeds (OPML) and rules in and out.
 */
class FeedRuleStore(private val context: StoreContext) {
  private val current = MutableStateFlow(FeedRuleState())
  val state: StateFlow<FeedRuleState> = current

  internal fun apply(state: FeedRuleState) { current.value = state }

  fun rule(id: String?) = current.value.rules.firstOrNull { it.id == id }

  /**
   * Saves a new or changed rule, and gives it back as it was saved. A pattern that can't be used is refused with the reason.
   * @param applyNow Also downloads what it fits among the items there are now, as the preview showed.
   */
  suspend fun save(rule: FeedRule, applyNow: Boolean = false): FeedRule =
    context.client.call(FeedRule.serializer(), "feed.rule.save", "rule" to encode(rule), "applyNow" to applyNow)

  fun remove(id: String) = context.perform(R.string.feed_error) { call("feed.rule.remove", "id" to id) }
  fun setEnabled(id: String, on: Boolean) = context.perform(R.string.feed_error) { call("feed.rule.setEnabled", "id" to id, "on" to on) }
  /** Moves a rule to another place in the order, which decides when two rules fit the same item. */
  fun move(id: String, to: Int) = context.perform { call("feed.rule.move", "id" to id, "to" to to) }

  /** What a rule, saved or not, would do with every item of its feeds, and why. */
  suspend fun preview(rule: FeedRule): List<FeedPreviewEntry> =
    context.client.call(FeedPreview.serializer(), "feed.rule.preview", "rule" to encode(rule)).entries

  /** Null when a pattern can be used, or why not, while it's typed. */
  suspend fun checkPattern(pattern: String): String? =
    ((context.client.call("feed.rule.checkPattern", "pattern" to pattern) as? JsonObject)?.get("problem") as? JsonPrimitive)?.contentOrNull

  /** Everything that was downloaded, or what one rule downloaded. */
  suspend fun history(rule: String? = null): List<FeedHistoryEntry> = context.client.call(FeedHistory.serializer(), "feed.rule.history", "id" to rule).entries
  fun clearHistory(rule: String? = null) = context.perform { call("feed.rule.clearHistory", "id" to rule) }
  /** Forgets which episodes a series rule took, so that it takes them again. */
  fun resetEpisodes(id: String) = context.perform { call("feed.rule.resetEpisodes", "id" to id) }

  /** Rules as a file another device can import, all of them or these. */
  suspend fun exportRules(ids: Collection<String>? = null): String = text(context.client.call("feed.rule.export", "ids" to ids))
  /** Swirl's own files, and the rules qBittorrent exports. */
  suspend fun importRules(text: String): FeedImportResult = context.client.call(FeedImportResult.serializer(), "feed.rule.import", "text" to text)

  /** Every feed as OPML, without logins. */
  suspend fun exportFeeds(): String = text(context.client.call("feed.opml.export"))
  suspend fun importFeeds(text: String): FeedImportResult = context.client.call(FeedImportResult.serializer(), "feed.opml.import", "text" to text)

  /** Keeps a feed's login in the engine's encrypted store. A password or cookie that's left empty stays what it was. */
  suspend fun setLogin(feed: String, username: String, password: String, cookie: String) {
    context.client.call("feed.login.set", "id" to feed, "username" to username, "password" to password, "cookie" to cookie)
  }

  fun removeLogin(feed: String) = context.perform(R.string.feed_error) { call("feed.login.remove", "id" to feed) }

  /** How often a feed is looked at, between 5 minutes and a day, or null for the usual. */
  fun setInterval(feed: String, seconds: Double?) = context.perform { call("feed.setInterval", "id" to feed, "seconds" to seconds) }

  private fun encode(rule: FeedRule): JsonElement = EngineClient.json.encodeToJsonElement(FeedRule.serializer(), rule)
  private fun text(answer: JsonElement) = ((answer as? JsonObject)?.get("text") as? JsonPrimitive)?.contentOrNull.orEmpty()
}
