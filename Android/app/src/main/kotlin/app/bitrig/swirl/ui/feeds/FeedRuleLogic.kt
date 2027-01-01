package app.bitrig.swirl.ui.feeds

import app.bitrig.swirl.engine.FeedCondition
import app.bitrig.swirl.engine.FeedHistoryEntry
import app.bitrig.swirl.engine.FeedPlace
import app.bitrig.swirl.engine.FeedPreviewEntry
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.QualityPreference
import app.bitrig.swirl.engine.SeriesOptions
import app.bitrig.swirl.engine.SeriesStart
import app.bitrig.swirl.ui.categories.SizeUnit
import app.bitrig.swirl.ui.categories.amount
import app.bitrig.swirl.ui.categories.bytes
import app.bitrig.swirl.ui.categories.unitFor
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong

// What the screens of feed rules decide without drawing anything, so that it can be tested: rules while they're edited, the
// first episode as it's typed, a rule made from an item, and what the preview and the history show. The engine checks it all again.

/** The limits the engine keeps to (`FeedRule` in Swift). */
object FeedRuleLimits {
  const val CONDITIONS = 32
  const val RULES = 500
  const val NAME = 200
  const val TEXT = 1_000
  /** The most items the preview lists. Feeds keep up to 300 each. */
  const val SHOWN = 150
}

/** The ages a condition can ask for, in seconds. */
val ageChoices = listOf(3_600L, 6 * 3_600L, 12 * 3_600L, 86_400L, 2 * 86_400L, 3 * 86_400L, 7 * 86_400L, 14 * 86_400L, 30 * 86_400L, 90 * 86_400L, 365 * 86_400L)

/** How long a series rule may wait for its quality, up to the week the engine allows. */
val waitChoices = listOf(3_600.0, 2 * 3_600.0, 6 * 3_600.0, 12 * 3_600.0, 86_400.0, 2 * 86_400.0, 3 * 86_400.0, 7 * 86_400.0)

/** How often a feed can be looked at, between the engine's 5 minutes and a day. */
val intervalChoices = listOf(300.0, 600.0, 900.0, 1_800.0, 3_600.0, 2 * 3_600.0, 3 * 3_600.0, 6 * 3_600.0, 12 * 3_600.0, 86_400.0)

/** The usual break between looks at a feed (`FeedSchedule.usual`). */
const val USUAL_INTERVAL = 1_800.0

val resolutionChoices = listOf(2160, 1440, 1080, 720, 576, 480)

/** Sources worth preferring, by the engine's names, with the names releases have. Copies from a cinema are never preferred. */
val sourceChoices = listOf("remux" to "Remux", "bluray" to "Blu-ray", "web" to "WEB-DL", "webrip" to "WEBRip", "tv" to "HDTV", "dvd" to "DVD")
val codecChoices = listOf("av1" to "AV1", "hevc" to "HEVC", "avc" to "H.264", "xvid" to "XviD")

/** A choice list that also has the value there is, when it's one that can't be chosen. */
fun <T : Comparable<T>> withValue(choices: List<T>, value: T?): List<T> = if (value == null || value in choices) choices else (choices + value).sorted()

/** The kinds of condition, in the order the editor offers them. */
val conditionTypes = listOf(
  FeedCondition.CONTAINS_ALL, FeedCondition.CONTAINS_ANY, FeedCondition.CONTAINS_NONE, FeedCondition.MATCHES, FeedCondition.DOES_NOT_MATCH, FeedCondition.SIZE,
  FeedCondition.AGE, FeedCondition.CATEGORY, FeedCondition.SEEDS,
)

/** Whether a kind of condition is a pattern, which the engine checks while it's typed. */
fun isPattern(type: String) = type == FeedCondition.MATCHES || type == FeedCondition.DOES_NOT_MATCH

/**
 * A condition while it's edited, with a place for what every kind needs, so that switching kinds keeps what was typed.
 * @property key Stays the same while it's edited, so that a list keeps its fields apart.
 */
data class ConditionDraft(
  val key: Long,
  val type: String = FeedCondition.CONTAINS_ALL,
  val text: String = "",
  val unit: SizeUnit = SizeUnit.GB,
  val least: String = "1",
  val most: String = "",
  val age: Long = 7 * 86_400L,
  val seeds: Int = 5,
) {
  /** What the engine gets, or null while it isn't filled in. */
  val condition: FeedCondition?
    get() {
      val words = text.trim().take(FeedRuleLimits.TEXT)
      return when (type) {
        FeedCondition.CONTAINS_ALL, FeedCondition.CONTAINS_ANY, FeedCondition.CONTAINS_NONE, FeedCondition.MATCHES, FeedCondition.DOES_NOT_MATCH, FeedCondition.CATEGORY ->
          if (words.isEmpty()) null else FeedCondition(type, text = words)
        FeedCondition.SIZE -> {
          val atLeast = bytes(least, unit)
          val atMost = bytes(most, unit)
          if (atLeast == null && atMost == null) null else FeedCondition(type, atLeast = atLeast, atMost = atMost)
        }
        FeedCondition.AGE -> FeedCondition(type, atMost = age.coerceAtLeast(60))
        FeedCondition.SEEDS -> FeedCondition(type, atLeast = seeds.coerceIn(0, 1_000_000).toLong())
        else -> null
      }
    }

  /** A size that's more at least than at most can't fit anything. */
  val isContradictory: Boolean
    get() {
      val atLeast = bytes(least, unit) ?: return false
      val atMost = bytes(most, unit) ?: return false
      return type == FeedCondition.SIZE && atLeast > atMost
    }

  companion object {
    fun of(condition: FeedCondition, key: Long): ConditionDraft {
      val draft = ConditionDraft(key, condition.type)
      return when (condition.type) {
        FeedCondition.SIZE -> {
          val unit = unitFor(condition.atLeast ?: condition.atMost)
          draft.copy(unit = unit, least = condition.atLeast?.let { amount(it, unit) }.orEmpty(), most = condition.atMost?.let { amount(it, unit) }.orEmpty())
        }
        FeedCondition.AGE -> draft.copy(age = condition.atMost ?: draft.age)
        FeedCondition.SEEDS -> draft.copy(seeds = (condition.atLeast ?: 0).coerceIn(0, 1_000_000).toInt())
        else -> draft.copy(text = condition.text.orEmpty())
      }
    }
  }
}

/** "S03E01", "3x01", "S03" (its first episode), "E05" (of the first season) or "2024-03-01". Null for anything else. */
fun parseStart(typed: String): SeriesStart? {
  val text = typed.trim()
  if (text.isEmpty() || text.length > 40) return null
  Regex("""(\d{4})[-./ ](\d{1,2})[-./ ](\d{1,2})""").matchEntire(text)?.let { match ->
    val (year, month, day) = match.destructured
    val m = month.toInt()
    val d = day.toInt()
    if (year.toInt() !in 1900..2200 || m !in 1..12 || d !in 1..daysIn(year.toInt(), m)) return null
    return SeriesStart(date = String.format(Locale.ROOT, "%04d-%02d-%02d", year.toInt(), m, d))
  }
  Regex("""[sS](\d{1,3})\s*[ .\-]?\s*[eE](\d{1,4})""").matchEntire(text)?.let { return SeriesStart(it.groupValues[1].toInt(), it.groupValues[2].toInt()) }
  Regex("""(\d{1,2})\s*[xX]\s*(\d{1,3})""").matchEntire(text)?.let { return SeriesStart(it.groupValues[1].toInt(), it.groupValues[2].toInt()) }
  Regex("""(?:[sS]|[sS]eason\s*)(\d{1,3})""").matchEntire(text)?.let { return SeriesStart(it.groupValues[1].toInt(), 1) }
  Regex("""[eE](\d{1,4})""").matchEntire(text)?.let { return SeriesStart(1, it.groupValues[1].toInt()) }
  return null
}

private fun daysIn(year: Int, month: Int) = when (month) {
  2 -> if ((year % 4 == 0 && year % 100 != 0) || year % 400 == 0) 29 else 28
  4, 6, 9, 11 -> 30
  else -> 31
}

/** How the engine writes a first episode for people: "S03E01", or the date. */
fun startTitle(start: SeriesStart?): String = when {
  start == null -> ""
  start.date != null -> start.date
  else -> String.format(Locale.ROOT, "S%02dE%02d", start.season ?: 1, start.episode ?: 1)
}

/** A series rule's options while they're edited, with the first episode as it's typed. */
data class SeriesDraft(
  val title: String = "",
  val start: String = "",
  val resolution: Int? = null,
  val source: String? = null,
  val codec: String? = null,
  val avoidsPoorCopies: Boolean = true,
  val wait: Double = 0.0,
  val takesCorrections: Boolean = true,
  val takesSeasonPacks: Boolean = false,
) {
  val hasQuality get() = resolution != null || source != null || codec != null

  /** A first episode was typed that Swirl can't read. */
  val hasStartProblem get() = start.isNotBlank() && parseStart(start) == null

  val options: SeriesOptions
    get() {
      // Without a quality, copies from a cinema are left out anyway; only turning that off needs a preference.
      val quality = if (hasQuality || !avoidsPoorCopies) QualityPreference(resolution, source, codec, avoidsPoorCopies) else null
      return SeriesOptions(title.trim().take(FeedRuleLimits.NAME), parseStart(start), quality, if (hasQuality) wait.coerceIn(0.0, 7 * 86_400.0) else 0.0, takesCorrections, takesSeasonPacks)
    }

  companion object {
    fun of(options: SeriesOptions?): SeriesDraft = if (options == null) SeriesDraft() else SeriesDraft(
      options.title, startTitle(options.start), options.quality?.resolution, options.quality?.source, options.quality?.codec, options.quality?.avoidsPoorCopies ?: true,
      options.wait, options.takesCorrections, options.takesSeasonPacks)
  }
}

/** Why a rule can't be saved as it is. */
sealed interface RuleBlocker {
  data object NoFeed : RuleBlocker
  data object Start : RuleBlocker
  /** The engine's words about a pattern. */
  data class Pattern(val problem: String) : RuleBlocker
}

/**
 * A rule while it's edited: everything the editor shows, also what isn't part of the rule until it's turned on, such as the limits.
 * @property hasPlace Whether it has a place of its own, which `place` is then.
 */
data class RuleDraft(
  val rule: FeedRule,
  val conditions: List<ConditionDraft>,
  val readsAll: Boolean,
  val followsSeries: Boolean,
  val series: SeriesDraft,
  val hasPlace: Boolean,
  val place: FeedPlace?,
  val limitsDownload: Boolean,
  val limitsUpload: Boolean,
  /** KB/s, as the limits are typed everywhere else. */
  val downloadKB: Int,
  val uploadKB: Int,
) {
  /** The rule as it would be saved: conditions that aren't filled in yet are left out. */
  val current: FeedRule
    get() = rule.copy(
      name = rule.name.trim().take(FeedRuleLimits.NAME),
      feeds = if (readsAll) emptyList() else rule.feeds,
      conditions = conditions.mapNotNull { it.condition }.take(FeedRuleLimits.CONDITIONS),
      series = if (followsSeries) series.options else null,
      action = rule.action.copy(
        place = place.takeIf { hasPlace },
        downloadLimit = if (limitsDownload) downloadKB.coerceAtLeast(1) * 1024L else null,
        uploadLimit = if (limitsUpload) uploadKB.coerceAtLeast(1) * 1024L else null,
        labels = rule.action.labels.map { it.trim() }.filter { it.isNotEmpty() }.distinct(),
      ),
    )

  /** Why it can't be saved, with what the engine said about patterns. */
  fun blocker(patternProblems: Map<Long, String>): RuleBlocker? = when {
    !readsAll && rule.feeds.isEmpty() -> RuleBlocker.NoFeed
    else -> conditions.firstNotNullOfOrNull { draft -> patternProblems[draft.key]?.takeIf { isPattern(draft.type) && draft.text.isNotBlank() } }?.let { RuleBlocker.Pattern(it) }
      ?: RuleBlocker.Start.takeIf { followsSeries && series.hasStartProblem }
  }

  fun reads(feed: String, on: Boolean) = copy(rule = rule.copy(feeds = if (on) (rule.feeds + feed).distinct() else rule.feeds - feed))

  companion object {
    /** Keys for conditions, different for every one while the app runs. */
    private val keys = AtomicLong()

    fun nextKey(): Long = keys.incrementAndGet()

    fun of(rule: FeedRule): RuleDraft = RuleDraft(
      rule, rule.conditions.map { ConditionDraft.of(it, nextKey()) }, rule.feeds.isEmpty(), rule.series != null, SeriesDraft.of(rule.series), rule.action.place != null,
      rule.action.place, rule.action.downloadLimit != null, rule.action.uploadLimit != null, ((rule.action.downloadLimit ?: 1_024_000L) / 1024).toInt().coerceAtLeast(1),
      ((rule.action.uploadLimit ?: 102_400L) / 1024).toInt().coerceAtLeast(1))
  }
}

/** What a new rule is called while it has no name of its own: its series, or the words it looks for. */
fun suggestedName(rule: FeedRule): String? {
  rule.series?.title?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
  val words = rule.conditions.firstOrNull { it.type == FeedCondition.CONTAINS_ALL || it.type == FeedCondition.CONTAINS_ANY }?.text?.trim()
  return words?.takeIf { it.isNotEmpty() }?.replace("\"", "")?.take(60)
}

/** Episode numbers, dates and seasons in a title, where a series' name ends. */
private val episodeMark = Regex("""(?i)\b(s\d{1,3}\s*e\d{1,4}|\d{1,2}x\d{2,3}|(19|20)\d{2}[ \-]\d{2}[ \-]\d{2}|season\s*\d{1,3}|s\d{1,3})\b""")

/** What releases add after a name: the year, the resolution, the source and the codec. */
private val qualityMark = Regex("""(?i)(\(?\b(19|20)\d{2}\b\)?|\b(2160p|1440p|1080p|720p|576p|480p|4k|uhd|web[ \-]?dl|webrip|web|blu[ \-]?ray|bdrip|remux|hdtv|dvdrip|x264|x265|h ?264|h ?265|hevc|av1|xvid)\b)""")

/**
 * A rule made from a feed's item: one that follows its series when the title has an episode, and otherwise one that looks for the words
 * of its name. It reads the item's feed, and is new until it's saved.
 */
fun ruleFrom(title: String, feed: String): FeedRule {
  // Dots and underscores stand for spaces in release names, and a group's tag in brackets at the start isn't part of the name.
  val words = title.replace('.', ' ').replace('_', ' ').replace(Regex("""^\s*(\[[^\]]{0,60}]\s*)+"""), "").replace(Regex("""\s+"""), " ").trim()
  val episode = episodeMark.find(words)
  val end = episode?.range?.first ?: qualityMark.find(words)?.range?.first ?: words.length
  val name = words.take(end).trim().trimEnd('-', '(', '[', ' ', '–').trim().ifEmpty { words }.take(FeedRuleLimits.NAME)
  val base = FeedRule(name = name.take(80), feeds = listOf(feed))
  return if (episode != null && end > 0) base.copy(series = SeriesOptions(title = name))
  else base.copy(conditions = listOf(FeedCondition(FeedCondition.CONTAINS_ALL, text = name.take(FeedRuleLimits.TEXT))))
}

/** A copy of a rule that's new until it's saved, with nothing of how the original did. */
fun duplicateOf(rule: FeedRule) = rule.copy(id = "", created = null, lastMatched = null, downloads = 0, problem = null, origin = null)

/** Whether a rule reads a feed: one without feeds reads all of them. */
fun FeedRule.reads(feed: String) = feeds.isEmpty() || feed in feeds

/** The rules that download from a feed now. */
fun rulesReading(rules: List<FeedRule>, feed: String) = rules.count { it.isEnabled && it.reads(feed) }

/** The new place of a row that's dragged over another one. */
fun moved(order: List<String>, from: String, over: String): List<String> {
  val target = order.indexOf(over)
  if (target < 0 || from !in order || from == over) return order
  val list = order.toMutableList()
  list.remove(from)
  list.add(target.coerceIn(0, list.size), from)
  return list
}

/** What the preview lists: the items a rule does something with, or all of them, most at a time. */
fun shownPreview(entries: List<FeedPreviewEntry>, showsAll: Boolean): List<FeedPreviewEntry> = if (showsAll) entries else entries.filter { it.decision != "noMatch" }

/** Whose downloads the history shows. */
sealed interface HistoryFilter {
  data object All : HistoryFilter
  data object ByHand : HistoryFilter
  data class Rule(val id: String) : HistoryFilter

  fun includes(entry: FeedHistoryEntry) = when (this) {
    All -> true
    ByHand -> entry.rule == null
    is Rule -> entry.rule == id
  }
}

/** The history, newest first, of what a filter and a feed take in. */
fun shownHistory(entries: List<FeedHistoryEntry>, filter: HistoryFilter, feed: String?): List<FeedHistoryEntry> =
  entries.filter { filter.includes(it) && (feed == null || it.feed == feed) }.sortedByDescending { it.date }

/** A file name from a rule's name, without what file systems don't take. */
fun fileName(name: String, fallback: String): String {
  val clean = name.replace(Regex("""[\\/:*?"<>|\u0000-\u001f]"""), " ").replace(Regex("""\s+"""), " ").trim().take(80)
  return clean.ifEmpty { fallback }
}

/** Typed labels, separated by commas, as the list the engine keeps. */
fun labelsOf(typed: String): List<String> = typed.split(',').map { it.trim() }.filter { it.isNotEmpty() }.distinct().take(20)
