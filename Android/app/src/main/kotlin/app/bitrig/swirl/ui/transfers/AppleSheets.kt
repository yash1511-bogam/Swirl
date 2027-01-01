package app.bitrig.swirl.ui.transfers

import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.SpeedSample
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.shell.StorageRow
import app.bitrig.swirl.ui.theme.LocalStatusColors

// The sheets that look different on the iPhone: Overview.swift and Filters.swift.

/** Speed over the last minutes, everything that's moving, and the controls for all of it. */
@Composable
internal fun AppleOverview(app: AppModel, close: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val status = LocalStatusColors.current
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  val stats = state.statistics
  val moving = remember(state, media) { Moving.of(state, media) }
  val samples = rememberHistory(app)
  val small = RoundedCornerShape(20.dp)

  Sheet(null, close) {
    Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
      val shape = RoundedCornerShape(24.5.dp)
      FillingAppIcon(moving.progress, 104.dp, Modifier.dropShadow(shape, Shadow(radius = 16.dp, color = Color.Black, alpha = 0.22f, offset = DpOffset(0.dp, 10.dp))))
      Text(
        moving.progress?.let { Format.percent(it) } ?: "—", Modifier.padding(top = 4.dp), textAlign = TextAlign.Center, style = MaterialTheme.typography.headlineLargeEmphasized.copy(fontFeatureSettings = "tnum"))
      Text(
        moving.eta?.let { stringResource(R.string.time_remaining, Format.eta(it)) } ?: stringResource(if (moving.isEmpty) R.string.nothing_moving else R.string.sharing), color = quiet,
        textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
    }
    Card {
      Column(Modifier.padding(16.dp), Arrangement.spacedBy(12.dp)) {
        Figures(listOf(
          Figure(stringResource(R.string.download), Format.rate(downloadRate(state, media), Format.zeroRate), R.drawable.ic_arrow_down, status.download),
          Figure(stringResource(R.string.upload), Format.rate(stats.uploadRate, Format.zeroRate), R.drawable.ic_arrow_up, status.upload)), columns = 2)
        SpeedLines(samples, 3, stringResource(R.string.speed_chart), Modifier.height(128.dp))
      }
    }
    val resume = @Composable { modifier: Modifier ->
      WideButton(R.drawable.ic_play, stringResource(R.string.resume_all), canResumeAny(state, media), modifier) {
        haptics.switched(true)
        app.transfers.resumeAll()
      }
    }
    val pause = @Composable { modifier: Modifier ->
      WideButton(R.drawable.ic_pause, stringResource(R.string.pause_all), canPauseAny(state, media), modifier) {
        haptics.switched(false)
        app.transfers.pauseAll()
      }
    }
    if (hasLargeText) Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
      pause(Modifier.fillMaxWidth())
      resume(Modifier.fillMaxWidth())
    } else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      pause(Modifier.weight(1f))
      resume(Modifier.weight(1f))
    }
    val isSlow = settings.alternativeSpeedsEnabled
    Row(
      Modifier.fillMaxWidth().paper(small).toggleable(isSlow, null, null, role = Role.Switch) {
        haptics.switched(it)
        app.settings.set(EngineSettings::alternativeSpeedsEnabled, it)
      }.heightIn(min = 60.dp).padding(16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
      Icon(painterResource(if (isSlow) R.drawable.ic_turtle_fill else R.drawable.ic_turtle), null, Modifier.size(28.dp))
      Text(stringResource(R.string.alternative_limits), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
      Toggle(isSlow, null)
    }
    if (!moving.isEmpty) Card {
      Column(Modifier.padding(16.dp), Arrangement.spacedBy(12.dp)) { moving.items.forEach { MovingRow(it) } }
    }
    Card {
      Figures(
        listOf(
          Figure(stringResource(R.string.active), Format.number(state.torrents.count(Filter.Kind.Active::matches))), Figure(stringResource(R.string.completed), Format.number(state.torrents.count { it.isComplete })),
          Figure(stringResource(R.string.sort_peers), Format.number(stats.connectedPeers)), Figure(stringResource(R.string.downloaded), Format.bytes(stats.sessionDownloaded)),
          Figure(stringResource(R.string.uploaded), Format.bytes(stats.sessionUploaded)), Figure(stringResource(R.string.dht_nodes), Format.number(stats.dhtNodes))),
        Modifier.padding(16.dp), spacing = 16.dp)
    }
    StorageRow(app)
    Text(
      if (stats.isListening) stringResource(R.string.listening_on, stats.listenPort.toString()) else stringResource(R.string.not_listening), Modifier.fillMaxWidth(), quiet, textAlign = TextAlign.Center,
      style = MaterialTheme.typography.bodySmall)
  }
}

/** What the engine remembers of everything that's moving, and from then on what it says itself. */
@Composable
private fun rememberHistory(app: AppModel): List<SpeedSample> {
  var samples by remember { mutableStateOf(emptyList<SpeedSample>()) }
  LaunchedEffect(app) {
    val moving = app.transfers.state.value.torrents.filter { it.downloadRate >= 1 || it.uploadRate >= 1 }.sortedByDescending { it.downloadRate + it.uploadRate }.take(12)
    val all = moving.mapNotNull { torrent -> runCatching { app.transfers.details(torrent.id).speedHistory }.getOrNull()?.takeIf { it.isNotEmpty() } }
    samples = List(all.maxOfOrNull { it.size } ?: 0) { index ->
      // They end at the same moment, but not all of them began then.
      val back = all.maxOf { it.size } - index
      val then = all.mapNotNull { it.getOrNull(it.size - back) }
      SpeedSample(then.maxOf { it.date }, then.sumOf { it.download }, then.sumOf { it.upload })
    }
    app.transfers.state.collect { state ->
      samples = (samples + SpeedSample(System.currentTimeMillis() / 1000.0, downloadRate(state, app.swirl.media.items.value), state.statistics.uploadRate)).takeLast(300)
    }
  }
  return samples
}

@Composable
private fun WideButton(icon: Int, title: String, isEnabled: Boolean, modifier: Modifier, act: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  Row(
    modifier.sinks(interaction).alpha(if (isEnabled) 1f else 0.45f).paper(RoundedCornerShape(20.dp)).clickable(interaction, null, isEnabled, role = Role.Button, onClick = act).heightIn(min = 54.dp)
      .padding(horizontal = 12.dp, vertical = 8.dp), Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
  ) {
    Icon(painterResource(icon), null, Modifier.size(22.dp))
    Text(title, style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
  }
}

/** One thing that's moving, with an arrow of its own that fills up. */
@Composable
private fun MovingRow(item: Moving.Item) {
  val status = LocalStatusColors.current
  Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    FillingAppIcon(item.progress, 30.dp)
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
      Text(
        item.name, style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium), maxLines = if (hasLargeText) 3 else 1,
        overflow = if (hasLargeText) TextOverflow.Ellipsis else TextOverflow.MiddleEllipsis)
      if (item.isConverting) Text(stringResource(R.string.converting), color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
      else Speed(
        if (item.isUpload) R.drawable.ic_arrow_up else R.drawable.ic_arrow_down, item.rate, if (item.isUpload) status.upload else status.download,
        stringResource(if (item.isUpload) R.string.upload_speed else R.string.download_speed), style = captionStyle.copy(color = MaterialTheme.colorScheme.onSurfaceVariant))
    }
    val ratio = item.ratio
    if (!item.isConverting) Text(if (ratio != null) stringResource(R.string.ratio) + " " + Format.ratio(ratio) else item.progress?.let { Format.percent(it) } ?: "—", color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"))
  }
}

/** Every filter, label and tracker with how many transfers it has. Holding a label takes it off all of them. */
@Composable
internal fun AppleFilters(app: AppModel, close: () -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val categories = categoriesOf(app)
  Sheet(stringResource(R.string.filters), close) {
    Group(title = stringResource(R.string.transfers)) {
      Filter.Kind.entries.forEach { kind -> row { FilterRow(app, kind, kind.sign, stringResource(kind.title), state.torrents.count(kind::matches), close) } }
    }
    if (categories.isNotEmpty()) Group(title = stringResource(R.string.categories)) {
      categories.forEach { category ->
        row { FilterRow(app, Filter.Category(category.id), R.drawable.ic_line_folder, category.name, state.torrents.count { it.category == category.id }, close) }
      }
    }
    if (state.labels.isNotEmpty()) Group(title = stringResource(R.string.labels)) {
      state.labels.forEach { label ->
        row {
          FilterRow(app, Filter.Label(label.name), R.drawable.ic_line_tag, label.name, label.count, close) {
            if (app.filter == Filter.Label(label.name)) app.filter = Filter.Kind.All
            app.transfers.setLabels(state.torrents.map { it.id }, removing = label.name)
          }
        }
      }
    }
    if (state.trackers.isNotEmpty()) Group(title = stringResource(R.string.trackers)) {
      state.trackers.forEach { tracker -> row { FilterRow(app, Filter.Tracker(tracker.host), R.drawable.ic_tracker, tracker.host, tracker.count, close) } }
    }
  }
}

@Composable
private fun FilterRow(app: AppModel, filter: Filter, icon: Int, title: String, count: Int, close: () -> Unit, remove: (() -> Unit)? = null) {
  val haptics = LocalHaptics.current
  val isChosen = app.filter == filter
  val takeOff = stringResource(R.string.remove_label_everywhere)
  var hasMenu by remember { mutableStateOf(false) }
  Box {
    Row(
      title,
      Modifier.combinedClickable(role = Role.RadioButton, onLongClickLabel = takeOff.takeIf { remove != null }, onLongClick = remove?.let { { hasMenu = true } }) {
        if (!isChosen) haptics.select()
        app.filter = filter
        close()
      }.semantics {
        selected = isChosen
        if (remove != null) customActions = listOf(CustomAccessibilityAction(takeOff) { remove(); true })
      }, icon = icon,
    ) {
      Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(Format.number(count), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum"))
        if (isChosen) Icon(painterResource(R.drawable.ic_check), null, Modifier.size(22.dp), MaterialTheme.colorScheme.primary)
      }
    }
    if (remove != null) DropdownMenu(hasMenu, { hasMenu = false }) {
      MenuItem(R.drawable.ic_line_trash, takeOff, isDangerous = true) {
        hasMenu = false
        remove()
      }
    }
  }
}
