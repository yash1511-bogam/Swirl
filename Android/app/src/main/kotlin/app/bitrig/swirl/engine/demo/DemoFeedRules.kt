package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.util.UUID

/**
 * The sample engine's feed rules, logins, intervals and files of feeds and rules, in memory, with the same methods and the
 * `feedRules` event as the Swift engine. Its words are only English, like the rest of the samples.
 */
internal class DemoFeedRules(private val feeds: () -> FeedState, private val changeFeeds: (FeedState) -> Unit, private val emit: (String, String) -> Unit) {
  private var rules = listOf<FeedRule>()
  private var history = listOf<FeedHistoryEntry>()

  /** With sample rules, unless the app is meant to look empty. */
  fun start(isEmpty: Boolean) {
    if (!isEmpty && rules.isEmpty()) {
      val now = DemoData.now()
      rules = listOf(
        FeedRule("r1", "Linux desktops", feeds = listOf("f1"), conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ALL, "desktop arm64")), origin = "f1", created = now - 86_400, lastMatched = now - 9_400, downloads = 1),
        FeedRule(
          "r2", "Open movies in 4K", feeds = listOf("f2"),
          conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ANY, "4k, 2160p"), FeedCondition(FeedCondition.CONTAINS_NONE, "cam"), FeedCondition(FeedCondition.SIZE, atMost = 20_000_000_000)),
          action = FeedAction(priority = 4, labels = listOf("Video")), created = now - 3_600))
      history = listOf(
        FeedHistoryEntry("h1", now - 9_400, "r1", "Linux desktops", "f1", "Linux Releases", "Ubuntu 26.04 LTS Desktop (arm64)"),
        FeedHistoryEntry("h2", now - 18_800, null, "", "f1", "Linux Releases", "Fedora Workstation 44 Live"))
    }
    send()
  }

  fun send() = emit("feedRules", json.encodeToString(FeedRuleState.serializer(), FeedRuleState(rules, history.take(100))))

  fun answer(method: String, args: JsonObject): JsonElement = when (method) {
    "feed.rule.list" -> EngineClient.json("rules" to json.encodeToJsonElement(ListSerializer(FeedRule.serializer()), rules))
    "feed.rule.save" -> {
      val rule = json.decodeFromJsonElement(FeedRule.serializer(), args["rule"] ?: throw EngineException(null, "No rule.", "missing"))
      rule.conditions.firstNotNullOfOrNull { if (it.type == FeedCondition.MATCHES || it.type == FeedCondition.DOES_NOT_MATCH) problem(it.text.orEmpty()) else null }
        ?.let { throw EngineException(null, it, "pattern") }
      val saved = rule.copy(id = rule.id.ifEmpty { UUID.randomUUID().toString() }, name = rule.name.ifBlank { "New Rule" }, created = rule.created ?: DemoData.now(), problem = null)
      rules = if (rules.any { it.id == saved.id }) rules.map { if (it.id == saved.id) saved else it } else rules + saved
      send()
      json.encodeToJsonElement(FeedRule.serializer(), saved)
    }
    "feed.rule.remove" -> change { rules = rules.filter { it.id != args.text("id") } }
    "feed.rule.setEnabled" -> change { rules = rules.map { if (it.id == args.text("id")) it.copy(isEnabled = args.flag("on", true)) else it } }
    "feed.rule.move" -> change {
      val moving = rules.firstOrNull { it.id == args.text("id") }
      if (moving != null) {
        val rest = rules.filter { it.id != moving.id }
        val to = (args["to"]?.jsonPrimitive?.intOrNull ?: 0).coerceIn(0, rest.size)
        rules = rest.take(to) + moving + rest.drop(to)
      }
    }
    "feed.rule.preview" -> {
      val rule = json.decodeFromJsonElement(FeedRule.serializer(), args["rule"] ?: throw EngineException(null, "No rule.", "missing"))
      json.encodeToJsonElement(FeedPreview.serializer(), FeedPreview(preview(rule)))
    }
    "feed.rule.checkPattern" -> EngineClient.json("problem" to problem(args.text("pattern")))
    "feed.rule.history" -> json.encodeToJsonElement(FeedHistory.serializer(), FeedHistory(history.filter { args.text("id").isEmpty() || it.rule == args.text("id") }))
    "feed.rule.clearHistory" -> change { history = history.filter { args.text("id").isNotEmpty() && it.rule != args.text("id") } }
    "feed.rule.resetEpisodes" -> JsonNull
    "feed.rule.export" -> EngineClient.json("text" to json.encodeToString(ListSerializer(FeedRule.serializer()), rules))
    "feed.rule.import" -> {
      val found = runCatching { json.decodeFromString(ListSerializer(FeedRule.serializer()), contents(args)) }.getOrNull()
        ?: throw EngineException(null, "This file doesn’t have any feed rules that Swirl can read.", "unreadable")
      rules = rules + found.map { it.copy(id = UUID.randomUUID().toString()) }
      send()
      json.encodeToJsonElement(FeedImportResult.serializer(), FeedImportResult(rules = found.size))
    }
    "feed.opml.export" -> EngineClient.json("text" to opml())
    "feed.opml.import" -> {
      val state = feeds()
      val addresses = Regex("xmlUrl=\"([^\"]+)\"", RegexOption.IGNORE_CASE).findAll(contents(args)).map { it.groupValues[1] }.toList()
      if (addresses.isEmpty()) throw EngineException(null, "This file isn’t a list of feeds (OPML) that Swirl can read.", "unreadable")
      val added = addresses.filter { address -> state.feeds.none { it.url == address } }.distinct()
      changeFeeds(state.copy(feeds = state.feeds + added.map { Feed(UUID.randomUUID().toString(), it, it.substringAfter("//").substringBefore('/'), "", null) }))
      json.encodeToJsonElement(FeedImportResult.serializer(), FeedImportResult(feeds = added.size, skipped = addresses.size - added.size))
    }
    "feed.login.set" -> feed(args.text("id")) { it.copy(hasLogin = true, problem = null) }
    "feed.login.remove" -> feed(args.text("id")) { it.copy(hasLogin = false) }
    "feed.setInterval" -> feed(args.text("id")) { it.copy(interval = args["seconds"]?.jsonPrimitive?.doubleOrNull?.coerceIn(300.0, 86_400.0)) }
    "feed.refreshDue" -> JsonNull
    else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
  }

  /** What an import reads: the text a server is sent, or the file on this phone that the app names, as the engine takes both. */
  private fun contents(args: JsonObject): String = args.text("text").ifEmpty {
    val file = java.io.File(args.text("path"))
    if (args.text("path").isNotEmpty() && file.isFile && file.length() <= 16L shl 20) runCatching { file.readText() }.getOrDefault("") else ""
  }

  private fun change(work: () -> Unit): JsonElement {
    work()
    send()
    return JsonNull
  }

  private fun feed(id: String, update: (Feed) -> Feed): JsonElement {
    val state = feeds()
    changeFeeds(state.copy(feeds = state.feeds.map { if (it.id == id) update(it) else it }))
    return JsonNull
  }

  private fun opml(): String {
    fun escape(text: String) = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;")
    val outlines = feeds().feeds.joinToString("\n") { "    <outline type=\"rss\" text=\"${escape(it.title)}\" title=\"${escape(it.title)}\" xmlUrl=\"${escape(it.url)}\"/>" }
    return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<opml version=\"2.0\">\n  <head>\n    <title>Swirl Feeds</title>\n  </head>\n  <body>\n$outlines\n  </body>\n</opml>\n"
  }

  /** What a rule would do with each item of its feeds, judged more simply than the engine does. */
  private fun preview(rule: FeedRule): List<FeedPreviewEntry> {
    val state = feeds()
    val earlier = rules.takeWhile { it.id != rule.id }.filter { it.isEnabled }
    return state.feeds.filter { rule.feeds.isEmpty() || it.id in rule.feeds }.flatMap { feed ->
      state.items[feed.id].orEmpty().map { item ->
        val reasons = rule.conditions.map { check(it, item) }
        val other = earlier.firstOrNull { (it.feeds.isEmpty() || feed.id in it.feeds) && it.conditions.all { condition -> check(condition, item).fits } }
        val decision = when {
          item.isDownloaded -> "downloaded"
          other != null -> "otherRule"
          reasons.all { it.fits } -> "download"
          else -> "noMatch"
        }
        val more = when (decision) {
          "downloaded" -> listOf(FeedReason("decision", true, "It was downloaded already."))
          "otherRule" -> listOf(FeedReason("otherRule", false, "The rule “${other?.name}” comes first and takes it."))
          "download" -> listOf(FeedReason("decision", true, "It would be downloaded."))
          else -> emptyList()
        }
        FeedPreviewEntry("${feed.id}/${item.id}", feed.id, item.id, item.title, feed.title, item.published, decision, reasons + more, otherRule = other?.id)
      }
    }.sortedByDescending { it.published ?: 0.0 }
  }

  private fun check(condition: FeedCondition, item: FeedItem): FeedReason {
    val title = words(item.title)
    val wanted = condition.text.orEmpty().split(' ', ',', ';').map(::words).filter { it.isNotEmpty() }
    fun list(words: List<String>) = words.joinToString(", ") { "“$it”" }
    return when (condition.type) {
      FeedCondition.CONTAINS_ALL -> wanted.filter { it !in title }.let { missing ->
        if (missing.isEmpty()) FeedReason("words", true, "It contains ${list(wanted)}.") else FeedReason("words", false, "It doesn’t contain ${list(missing)}.")
      }
      FeedCondition.CONTAINS_ANY -> wanted.filter { it in title }.let { found ->
        if (found.isNotEmpty() || wanted.isEmpty()) FeedReason("words", true, "It contains ${list(found)}.") else FeedReason("words", false, "It contains none of ${list(wanted)}.")
      }
      FeedCondition.CONTAINS_NONE -> wanted.filter { it in title }.let { found ->
        if (found.isEmpty()) FeedReason("words", true, "It contains none of ${list(wanted)}.") else FeedReason("words", false, "It contains ${list(found)}, which the rule leaves out.")
      }
      FeedCondition.MATCHES, FeedCondition.DOES_NOT_MATCH -> {
        val isNegated = condition.type == FeedCondition.DOES_NOT_MATCH
        when (matches(condition.text.orEmpty(), item.title)) {
          null -> FeedReason("pattern", false, "The pattern “${condition.text}” took too long, so it was stopped.")
          true -> FeedReason("pattern", !isNegated, if (isNegated) "It matches the pattern “${condition.text}”, which the rule leaves out." else "It matches the pattern “${condition.text}”.")
          false -> FeedReason("pattern", isNegated, "It doesn’t match the pattern “${condition.text}”.")
        }
      }
      FeedCondition.SIZE -> {
        val size = item.size
        when {
          size == null -> FeedReason("size", false, "The feed doesn’t say how large it is.")
          condition.atLeast != null && size < condition.atLeast -> FeedReason("size", false, "It’s smaller than the rule wants.")
          condition.atMost != null && size > condition.atMost -> FeedReason("size", false, "It’s larger than the rule wants.")
          else -> FeedReason("size", true, "Its size is within the limits.")
        }
      }
      FeedCondition.AGE -> {
        val age = DemoData.now() - (item.published ?: item.firstSeen ?: DemoData.now())
        if (age <= (condition.atMost ?: Long.MAX_VALUE)) FeedReason("age", true, "It’s new enough.") else FeedReason("age", false, "It was published too long ago.")
      }
      FeedCondition.CATEGORY -> if (item.categories.any { given -> wanted.any { it in words(given) } }) FeedReason("category", true, "It’s in one of the categories.")
        else FeedReason("category", false, "The feed gives it no category the rule wants.")
      FeedCondition.SEEDS -> item.seeds?.let { seeds ->
        if (seeds >= (condition.atLeast ?: 0)) FeedReason("seeds", true, "Seeds: $seeds.") else FeedReason("seeds", false, "Seeds: $seeds, fewer than ${condition.atLeast}.")
      } ?: FeedReason("seeds", false, "The feed doesn’t say how many seeds it has.")
      else -> FeedReason("problem", false, "This version doesn’t know the condition “${condition.type}”.")
    }
  }

  private companion object {
    val json = EngineClient.json

    fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull ?: ""
    fun JsonObject.flag(key: String, usual: Boolean) = this[key]?.jsonPrimitive?.booleanOrNull ?: usual

    fun words(text: String) = text.lowercase().replace('.', ' ').replace('_', ' ').split(' ').filter { it.isNotEmpty() }.joinToString(" ")
  }
}

/** The methods the sample engine hands to [DemoFeedRules]. */
internal val feedRuleMethods = setOf(
  "feed.rule.list", "feed.rule.save", "feed.rule.remove", "feed.rule.setEnabled", "feed.rule.move", "feed.rule.preview", "feed.rule.checkPattern",
  "feed.rule.history", "feed.rule.clearHistory", "feed.rule.resetEpisodes", "feed.rule.export", "feed.rule.import", "feed.opml.export", "feed.opml.import",
  "feed.login.set", "feed.login.remove", "feed.setInterval", "feed.refreshDue",
)

/** Why a pattern can't be used, as the engine says it, or null. The engine matches without going back, so it refuses what needs that. */
internal fun problem(pattern: String): String? = when {
  pattern.isEmpty() -> "The pattern is empty."
  pattern.length > 1_000 -> "The pattern is too long. Patterns can have up to 1,000 characters."
  Regex("""\\[1-9kg]""").containsMatchIn(pattern) -> "Patterns can’t refer back to what a group found, because that can make them take forever."
  Regex("""\(\?<?[=!]""").containsMatchIn(pattern) -> "Patterns can’t look ahead or behind, as (?=…) does, because that can make them take forever."
  else -> runCatching { Regex(pattern) }.exceptionOrNull()?.let { "The pattern has a mistake." }
}

/**
 * Whether a pattern is in a title, without capital letters counting, or null when it was stopped. Java's regular expressions go
 * back and forth, so a pattern such as `(a+)+$` could take forever; reading the title counts its steps instead, and stops at a
 * fixed number of them, the same on any phone.
 */
internal fun matches(pattern: String, title: String, steps: Int = 2_000_000): Boolean? {
  if (problem(pattern) != null) return false
  val budget = intArrayOf(steps)
  val counted = object : CharSequence {
    override val length get() = title.length
    override fun get(index: Int): Char {
      if (--budget[0] < 0) throw StoppedPattern()
      return title[index]
    }
    override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = title.subSequence(startIndex, endIndex)
    override fun toString() = title
  }
  return try {
    Regex(pattern, RegexOption.IGNORE_CASE).containsMatchIn(counted)
  } catch (stopped: StoppedPattern) {
    null
  }
}

private class StoppedPattern : RuntimeException()
