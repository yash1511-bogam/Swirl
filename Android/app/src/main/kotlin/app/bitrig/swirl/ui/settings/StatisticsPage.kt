package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.HistoryEntry
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Skeleton
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import java.io.File
import java.time.LocalDate
import java.time.YearMonth
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * What moved over time: per day or month, category and tracker, as the engine keeps it on this device only, with a chart drawn in the
 * app's colours, the numbers below it for reading them exactly, and the whole history to share or to delete.
 */
@Composable
fun StatisticsPage(app: AppModel, back: () -> Unit) {
  val queue = app.swirl.queue
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val today = remember { LocalDate.now() }
  // The history of the device that's shown: a server's is read from it, shared as a file made here, and deleted with the right to manage it.
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val mayChange = mayChangeSettings(app)
  val whose = whoseSettingsWords(app, mayChange)
  val serverName = app.swirl.remote.chosenServer?.name.orEmpty()
  var range by rememberSaveable { mutableStateOf(HistoryRange.Week) }
  var grouping by rememberSaveable { mutableStateOf(HistoryGrouping.Days) }
  var entries by remember { mutableStateOf<List<HistoryEntry>?>(null) }
  var hasMenu by remember { mutableStateOf(false) }
  var isDeleting by remember { mutableStateOf(false) }
  LaunchedEffect(range, chosen) {
    entries = null
    entries = try {
      queue.history(firstDay(range, today))
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      emptyList()
    }
  }
  fun share(format: String) = scope.launch {
    try {
      val path = queue.exportHistory(format)
      if (!Folders.share(context, listOf(File(path)))) haptics.failure()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      haptics.failure()
      app.swirl.stores.report(Problem(null, e.localizedMessage ?: e.toString()))
    }
  }
  val bars = entries?.let { historyBars(it, range, grouping, today) }.orEmpty()
  val total = historyTotal(bars)
  ListPage(
    stringResource(R.string.statistics), back,
    actions = {
      Box {
        ActionIcon(R.drawable.ic_share, stringResource(R.string.share), isEnabled = entries?.isNotEmpty() == true) { hasMenu = true }
        DropdownMenu(hasMenu, { hasMenu = false }) {
          MenuItem(R.drawable.ic_text_file, stringResource(R.string.stats_share_csv)) {
            hasMenu = false
            share("csv")
          }
          MenuItem(R.drawable.ic_code, stringResource(R.string.stats_share_json)) {
            hasMenu = false
            share("json")
          }
        }
      }
      ActionIcon(R.drawable.ic_delete, stringResource(R.string.stats_delete_dots), isEnabled = entries?.isNotEmpty() == true && mayChange) { isDeleting = true }
    },
  ) {
    serverSettingsNote(whose)
    item("range") {
      Segments(HistoryRange.entries, range, {
        stringResource(
          when (it) {
            HistoryRange.Week -> R.string.stats_week
            HistoryRange.Month -> R.string.stats_month
            HistoryRange.Year -> R.string.stats_year
          })
      }, Modifier.readable()) { range = it }
    }
    item("grouping") {
      Segments(HistoryGrouping.entries, grouping, {
        stringResource(
          when (it) {
            HistoryGrouping.Days -> R.string.days
            HistoryGrouping.Categories -> R.string.categories
            HistoryGrouping.Trackers -> R.string.trackers
          })
      }, Modifier.readable()) { grouping = it }
    }
    when {
      entries == null -> item("loading") { Skeleton(Modifier.readable(), 4) }
      total.total == 0L && total.finished == 0 -> item("empty") {
        val detail = if (chosen == null) stringResource(R.string.stats_empty_detail) else stringResource(R.string.remote_stats_empty, serverName)
        Empty(stringResource(R.string.stats_empty), detail, Modifier.readable().padding(top = 32.dp), R.drawable.ic_chart)
      }
      else -> {
        item("chart") {
          Group(Modifier.readable()) {
            row {
              if (grouping == HistoryGrouping.Days) TimeChart(bars, range, Modifier.padding(16.dp))
              else Column(Modifier.padding(vertical = 8.dp)) { bars.take(SHOWN_BARS).forEach { bar -> PartBar(app, bar, grouping, bars.maxOf { it.total }) } }
            }
          }
        }
        item("totals") {
          Group(Modifier.readable()) {
            row { InfoRow(stringResource(R.string.downloaded), Format.bytes(total.downloaded), icon = R.drawable.ic_arrow_circle_down) }
            row { InfoRow(stringResource(R.string.uploaded), Format.bytes(total.uploaded), icon = R.drawable.ic_arrow_circle_up) }
            row { InfoRow(stringResource(R.string.stats_finished), Format.number(total.finished), icon = R.drawable.ic_check_circle) }
          }
        }
        if (grouping == HistoryGrouping.Days) item("days") {
          // The same numbers as the chart, the newest first, to be read exactly.
          Group(Modifier.readable()) {
            bars.asReversed().filter { it.total > 0 || it.finished > 0 }.forEach { bar ->
              row { Row(dayTitle(bar.key, range), detail = barWords(bar), icon = R.drawable.ic_calendar) }
            }
          }
        }
      }
    }
  }
  if (isDeleting) {
    LaunchedEffect(Unit) { haptics.warning() }
    AlertDialog(
      { isDeleting = false },
      confirmButton = {
        TextButton({
          isDeleting = false
          queue.deleteHistory()
          entries = emptyList()
        }) { Text(stringResource(R.string.stats_delete), color = MaterialTheme.colorScheme.error) }
      },
      dismissButton = { TextButton({ isDeleting = false }) { Text(stringResource(R.string.cancel)) } },
      title = { Text(stringResource(R.string.stats_delete_title)) },
      text = { Text(if (chosen == null) stringResource(R.string.stats_delete_note) else stringResource(R.string.remote_stats_delete_note, serverName)) })
  }
}

/** Categories and trackers beyond these are few enough to be left out of the chart; "Others" has them on the engine's side. */
private const val SHOWN_BARS = 12

@Composable
private fun barWords(bar: HistoryBar): String = listOfNotNull(
  "↓ " + Format.bytes(bar.downloaded), "↑ " + Format.bytes(bar.uploaded), (stringResource(R.string.stats_finished) + ": " + Format.number(bar.finished)).takeIf { bar.finished > 0 },
).joinToString(" · ")

/** A day as "29 Mar 2026", or a month of a year as "March 2026", in the person's language. */
@Composable
private fun dayTitle(key: String, range: HistoryRange): String {
  val locale = LocalResources.current.configuration.locales[0]
  return runCatching {
    if (range == HistoryRange.Year) YearMonth.parse(key).format(DateTimeFormatter.ofPattern("LLLL yyyy", locale))
    else LocalDate.parse(key).format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale))
  }.getOrDefault(key)
}

/** What a bar is called under the chart: the weekday, every fifth day, or every third month. */
private fun shortLabel(key: String, index: Int, count: Int, range: HistoryRange, locale: java.util.Locale): String = runCatching {
  when (range) {
    HistoryRange.Week -> LocalDate.parse(key).dayOfWeek.getDisplayName(java.time.format.TextStyle.SHORT, locale)
    HistoryRange.Month -> if ((count - 1 - index) % 5 == 0) LocalDate.parse(key).dayOfMonth.toString() else ""
    HistoryRange.Year -> if ((count - 1 - index) % 3 == 0) YearMonth.parse(key).month.getDisplayName(java.time.format.TextStyle.SHORT_STANDALONE, locale) else ""
  }
}.getOrDefault("")

/** Downloads in the accent and uploads in green, side by side for each day or month, the newest at the end. */
@Composable
private fun TimeChart(bars: List<HistoryBar>, range: HistoryRange, modifier: Modifier) {
  val locale = LocalResources.current.configuration.locales[0]
  val down = MaterialTheme.colorScheme.primary
  val up = LocalStatusColors.current.upload
  val track = LocalTones.current.well
  val largest = bars.maxOfOrNull { maxOf(it.downloaded, it.uploaded) }?.coerceAtLeast(1) ?: 1L
  val described = bars.filter { it.total > 0 }.map { bar -> stringResource(R.string.stats_bar_label, dayTitle(bar.key, range), Format.bytes(bar.downloaded), Format.bytes(bar.uploaded)) }
  Column(modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = described.joinToString("\n") }, Arrangement.spacedBy(6.dp)) {
    Text(Format.bytes(largest), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelSmall.copy(fontFeatureSettings = "tnum"))
    Canvas(Modifier.fillMaxWidth().height(if (hasLargeText) 200.dp else 160.dp)) {
      val slot = size.width / bars.size.coerceAtLeast(1)
      val gap = (slot * 0.18f).coerceAtMost(6.dp.toPx())
      val width = ((slot - gap) / 2).coerceAtLeast(1f)
      val radius = CornerRadius(width.coerceAtMost(4.dp.toPx()) / 2)
      // A line at the top for the largest, and one at the bottom to stand on.
      drawLine(track, Offset(0f, 0f), Offset(size.width, 0f), 1.dp.toPx())
      drawLine(track, Offset(0f, size.height), Offset(size.width, size.height), 1.dp.toPx())
      bars.forEachIndexed { index, bar ->
        val x = index * slot + gap / 2
        fun column(value: Long, left: Float, color: androidx.compose.ui.graphics.Color) {
          if (value <= 0) return
          val height = (size.height * value / largest.toFloat()).coerceAtLeast(2.dp.toPx())
          drawRoundRect(color, Offset(left, size.height - height), Size(width, height), radius)
        }
        column(bar.downloaded, x, down)
        column(bar.uploaded, x + width, up)
      }
    }
    Row(Modifier.fillMaxWidth()) {
      bars.forEachIndexed { index, bar ->
        Text(
          shortLabel(bar.key, index, bars.size, range, locale), Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
          style = MaterialTheme.typography.labelSmall, maxLines = 1, overflow = TextOverflow.Visible, softWrap = false)
      }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
      Legend(stringResource(R.string.downloaded), down)
      Legend(stringResource(R.string.uploaded), up)
    }
  }
}

@Composable
private fun Legend(title: String, color: androidx.compose.ui.graphics.Color) = Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
  Canvas(Modifier.size(10.dp)) { drawCircle(color) }
  Text(title, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
}

/** A category or a tracker with what moved for it, the largest as wide as there's room. */
@Composable
private fun PartBar(app: AppModel, bar: HistoryBar, grouping: HistoryGrouping, largest: Long) {
  val categories by app.swirl.categories.state.collectAsStateWithLifecycle()
  val down = MaterialTheme.colorScheme.primary
  val up = LocalStatusColors.current.upload
  val track = LocalTones.current.well
  val name = when {
    bar.key == "*" -> stringResource(R.string.stats_others)
    grouping == HistoryGrouping.Categories && bar.key.isEmpty() -> stringResource(R.string.no_category)
    grouping == HistoryGrouping.Categories -> categories.settings.category(bar.key)?.name?.ifBlank { null } ?: stringResource(R.string.removed_category)
    bar.key.isEmpty() -> stringResource(R.string.stats_no_tracker)
    else -> bar.key
  }
  val words = barWords(bar)
  Column(
    Modifier.fillMaxWidth().clearAndSetSemantics { contentDescription = "$name: $words" }.padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(4.dp),
  ) {
    Text(name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
    Canvas(Modifier.fillMaxWidth().height(10.dp)) {
      val radius = CornerRadius(size.height / 2)
      drawRoundRect(track, cornerRadius = radius)
      val scale = size.width / largest.coerceAtLeast(1).toFloat()
      val downWidth = bar.downloaded * scale
      val upWidth = bar.uploaded * scale
      if (upWidth > 0) drawRoundRect(up, Offset(0f, 0f), Size((downWidth + upWidth).coerceAtLeast(size.height), size.height), radius)
      if (downWidth > 0) drawRoundRect(down, Offset(0f, 0f), Size(downWidth.coerceAtLeast(size.height), size.height), radius)
    }
    Text(words, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"))
  }
}
