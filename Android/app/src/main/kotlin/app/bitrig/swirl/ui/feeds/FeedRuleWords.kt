package app.bitrig.swirl.ui.feeds

import android.icu.text.ListFormatter
import android.icu.text.MeasureFormat
import android.icu.util.Measure
import android.icu.util.MeasureUnit
import androidx.annotation.DrawableRes
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Feed
import app.bitrig.swirl.engine.FeedAction
import app.bitrig.swirl.engine.FeedCondition
import app.bitrig.swirl.engine.FeedRule
import app.bitrig.swirl.engine.QualityPreference
import app.bitrig.swirl.engine.SeriesOptions
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.util.Locale

// What a feed rule reads, looks for and does, in short words for its row, as the Mac app says it (FeedRuleWords in FeedRulesView.swift).

private val Locale.measure get() = MeasureFormat.getInstance(this, MeasureFormat.FormatWidth.WIDE)

/** "3 days", "6 hours" or "1 day, 12 hours", in the person's language. */
fun duration(seconds: Double, locale: Locale): String {
  val total = seconds.toLong().coerceAtLeast(0)
  val parts = listOfNotNull(
    (total / 86_400).takeIf { it > 0 }?.let { Measure(it, MeasureUnit.DAY) },
    (total % 86_400 / 3_600).takeIf { it > 0 }?.let { Measure(it, MeasureUnit.HOUR) },
    (total % 3_600 / 60).takeIf { it > 0 && total < 86_400 }?.let { Measure(it, MeasureUnit.MINUTE) },
  ).take(2)
  return if (parts.isEmpty()) locale.measure.format(Measure(0, MeasureUnit.MINUTE)) else locale.measure.formatMeasures(*parts.toTypedArray())
}

val locale: Locale @Composable get() = LocalResources.current.configuration.locales[0]

@Composable
fun durationWords(seconds: Double): String = duration(seconds, locale)

/** The feeds a rule reads, by name. */
@Composable
fun feedsWords(rule: FeedRule, feeds: List<Feed>): String {
  if (rule.feeds.isEmpty()) return stringResource(R.string.all_feeds)
  val removed = stringResource(R.string.feedrule_removed_feed)
  val names = rule.feeds.map { id -> feeds.firstOrNull { it.id == id }?.title?.ifBlank { null } ?: removed }
  if (names.size <= 2) return ListFormatter.getInstance(locale).format(names)
  return pluralStringResource(R.plurals.feedrule_and_more, names.size - 1, names[0], names.size - 1)
}

/** The feeds, the series and the conditions. */
@Composable
fun ruleWhat(rule: FeedRule, feeds: List<Feed>): String {
  val parts = mutableListOf(feedsWords(rule, feeds))
  rule.series?.let { parts += seriesWords(it) }
  rule.conditions.forEach { parts += conditionWords(it) }
  if (rule.conditions.isEmpty() && rule.series == null) parts += stringResource(R.string.feedrule_every_item)
  return parts.joinToString(" · ")
}

@Composable
fun seriesWords(options: SeriesOptions): String {
  val parts = mutableListOf(if (options.title.isEmpty()) stringResource(R.string.feedrule_each_episode) else stringResource(R.string.feedrule_each_episode_of, options.title))
  options.start?.let { parts += stringResource(R.string.feedrule_from_episode, startTitle(it)) }
  options.quality?.let { quality -> qualityWords(quality).ifEmpty { null }?.let { parts += it } }
  if (options.wait > 0 && options.quality?.let(::hasQuality) == true) parts += stringResource(R.string.feedrule_waits_up_to, durationWords(options.wait))
  return parts.joinToString(", ")
}

private fun hasQuality(quality: QualityPreference) = quality.resolution != null || quality.source != null || quality.codec != null

/** "1080p WEB-DL HEVC". These names are the same in every language. */
fun qualityWords(quality: QualityPreference): String = listOfNotNull(
  quality.resolution?.let { "${it}p" }, sourceChoices.firstOrNull { it.first == quality.source }?.second, codecChoices.firstOrNull { it.first == quality.codec }?.second,
).joinToString(" ")

@Composable
fun conditionWords(condition: FeedCondition): String {
  val text = condition.text.orEmpty()
  return when (condition.type) {
    FeedCondition.CONTAINS_ALL -> stringResource(R.string.feedrule_says_contains, text)
    FeedCondition.CONTAINS_ANY -> stringResource(R.string.feedrule_says_any, text)
    FeedCondition.CONTAINS_NONE -> stringResource(R.string.feedrule_says_none, text)
    FeedCondition.MATCHES -> stringResource(R.string.feedrule_says_matches, text)
    FeedCondition.DOES_NOT_MATCH -> stringResource(R.string.feedrule_says_not_matches, text)
    FeedCondition.SIZE -> {
      val least = condition.atLeast
      val most = condition.atMost
      when {
        least != null && most != null -> stringResource(R.string.feedrule_says_between, Format.bytes(least), Format.bytes(most))
        least != null -> stringResource(R.string.feedrule_says_least, Format.bytes(least))
        most != null -> stringResource(R.string.feedrule_says_most, Format.bytes(most))
        else -> stringResource(R.string.feedrule_says_any_size)
      }
    }
    FeedCondition.AGE -> stringResource(R.string.feedrule_says_age, durationWords((condition.atMost ?: 0).toDouble()))
    FeedCondition.CATEGORY -> stringResource(R.string.feedrule_says_category, text)
    FeedCondition.SEEDS -> stringResource(R.string.feedrule_says_seeds, condition.atLeast ?: 0)
    else -> condition.type
  }
}

/** Where it goes and how it's added. */
@Composable
fun actionWords(action: FeedAction, categoryName: String?): String {
  val parts = mutableListOf<String>()
  categoryName?.let { parts += it }
  action.place?.let { place ->
    if (place.cloud != null) parts += stringResource(R.string.feedrule_to_cloud)
    else place.folder?.let { parts += it.trimEnd('/').substringAfterLast('/').ifEmpty { it } }
  }
  if (action.startsPaused) parts += stringResource(R.string.paused)
  action.priority?.let(TransferPriority::of)?.takeIf { it != TransferPriority.normal }?.let { parts += stringResource(it.title) }
  action.downloadLimit?.let { parts += "↓ " + Format.rate(it.toDouble()) }
  action.uploadLimit?.let { parts += "↑ " + Format.rate(it.toDouble()) }
  parts += action.labels
  return if (parts.isEmpty()) stringResource(R.string.feedrule_as_usual) else parts.joinToString(" · ")
}

/** How it did. */
@Composable
fun factsWords(rule: FeedRule, waiting: Int): String = listOfNotNull(
  stringResource(R.string.feedrule_downloads, rule.downloads).takeIf { rule.downloads > 0 },
  rule.lastMatched?.let { stringResource(R.string.feedrule_last_fit, Format.agoInside(it)) },
  stringResource(R.string.feedrule_waiting_count, waiting).takeIf { waiting > 0 },
).joinToString(" · ")

/** A rule's name, or what it would be called. */
@Composable
fun ruleName(rule: FeedRule): String = rule.name.ifBlank { null } ?: suggestedName(rule) ?: stringResource(R.string.rule)

@Composable
fun conditionName(type: String): String = stringResource(
  when (type) {
    FeedCondition.CONTAINS_ANY -> R.string.feedrule_contains_any
    FeedCondition.CONTAINS_NONE -> R.string.feedrule_contains_none
    FeedCondition.MATCHES -> R.string.feedrule_matches
    FeedCondition.DOES_NOT_MATCH -> R.string.feedrule_not_matches
    FeedCondition.SIZE -> R.string.size
    FeedCondition.AGE -> R.string.feedrule_age
    FeedCondition.CATEGORY -> R.string.feedrule_feed_category
    FeedCondition.SEEDS -> R.string.sort_seeds
    else -> R.string.feedrule_contains_all
  })

/** What a rule would do with an item, as the preview says it. */
@Composable
fun decisionName(decision: String): String = stringResource(
  when (decision) {
    "download" -> R.string.feedrule_decision_download
    "wait" -> R.string.feedrule_decision_wait
    "skip" -> R.string.feedrule_decision_skip
    "downloaded" -> R.string.downloaded
    "otherRule" -> R.string.feedrule_decision_other
    else -> R.string.feedrule_decision_no
  })

@DrawableRes
fun decisionIcon(decision: String): Int = when (decision) {
  "download" -> R.drawable.ic_arrow_circle_down
  "wait" -> R.drawable.ic_schedule
  "skip" -> R.drawable.ic_arrow_forward
  "downloaded" -> R.drawable.ic_check_circle
  "otherRule" -> R.drawable.ic_swap
  else -> R.drawable.ic_remove
}

/** Only what happens stands out: green for a download, orange for waiting. */
@Composable
fun decisionColor(decision: String): Color = when (decision) {
  "download" -> LocalStatusColors.current.upload
  "wait" -> LocalStatusColors.current.warning
  else -> MaterialTheme.colorScheme.onSurfaceVariant
}

/** "Every 30 minutes", for how often a feed is looked at. */
@Composable
fun intervalWords(seconds: Double?): String =
  if (seconds == null) stringResource(R.string.feed_every_usual, durationWords(USUAL_INTERVAL)) else stringResource(R.string.feed_every, durationWords(seconds))
