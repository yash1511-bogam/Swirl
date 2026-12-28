package app.bitrig.swirl.ui.shell

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.media.ComposerModel
import app.bitrig.swirl.ui.parts.FillingArrow
import app.bitrig.swirl.ui.transfers.FillingAppIcon
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.Speed
import app.bitrig.swirl.ui.transfers.TransferMenu
import app.bitrig.swirl.ui.transfers.canResumeAny
import app.bitrig.swirl.ui.transfers.chosen
import app.bitrig.swirl.ui.transfers.downloadRate
import app.bitrig.swirl.ui.transfers.share
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial

/** Total speeds while something moves, and what can be done with the selection while there is one. */
@Composable
fun FloatingCapsule(app: AppModel, content: Capsule, state: Transfers, media: List<MediaItem>, composer: ComposerModel, isSlow: Boolean, backdrop: Backdrop, modifier: Modifier = Modifier) {
  val glow = rememberTouchGlow()
  val download = state.statistics.downloadRate + media.sumOf { if (it.isRunning) it.bytesPerSecond else 0.0 }
  val upload = state.statistics.uploadRate
  AnimatedContent(
    content, modifier, { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) using SizeTransform(false) { _, _ -> Springs.medium() } }, Alignment.BottomCenter,
    label = "capsule",
  ) { kind ->
    when (kind) {
      Capsule.None -> Box(Modifier)
      Capsule.Overview -> {
        val interaction = remember { MutableInteractionSource() }
        // The shadow needs room inside of the animated content, which clips.
        Row(
          Modifier.padding(horizontal = 20.dp, vertical = 8.dp).height(46.dp).sinks(interaction, 0.95f).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow)
            .clickable(interaction, null, role = Role.Button, onClickLabel = stringResource(R.string.overview_open)) { app.sheet = SheetContent.Overview }
            .padding(start = 12.dp, end = 16.dp),
          Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
        ) {
          // Both speeds have to fit, so they don't follow the largest text sizes.
          val density = LocalDensity.current
          CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.3f))) {
            FillingArrow(26.dp, state.overallProgress)
            Speed(R.drawable.ic_arrow_down, download, LocalStatusColors.current.download, stringResource(R.string.download_speed))
            Speed(R.drawable.ic_arrow_up, upload, LocalStatusColors.current.upload, stringResource(R.string.upload_speed))
            if (isSlow) Icon(painterResource(R.drawable.ic_turtle_fill), stringResource(R.string.alternative_on), Modifier.size(20.dp), MaterialTheme.colorScheme.primary)
          }
        }
      }
      Capsule.Download -> DownloadBar(composer, backdrop, Modifier.widthIn(max = 520.dp).padding(horizontal = 12.dp, vertical = 8.dp), rowHeight)
      Capsule.Actions -> SelectionActions(app, state, Modifier.padding(horizontal = 12.dp, vertical = 8.dp).height(56.dp).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow))
    }
  }
}

/** What floats above the tab bar, and how much room it takes with the space around it. */
enum class Capsule(val height: Dp) { None(0.dp), Overview(62.dp), Actions(72.dp), Download(68.dp) }

/** While a link is being prepared, the speeds make way for its button, which would be far below all the choices otherwise. */
fun Capsule.whileComposing(app: AppModel, composer: ComposerModel) =
  if (this == Capsule.Actions || app.tab != Tab.media || app.pages.isNotEmpty() || composer.links.isEmpty()) this else if (composer.info != null) Capsule.Download else Capsule.None

fun capsule(app: AppModel, state: Transfers, media: List<MediaItem>) = when {
  app.isSelecting -> Capsule.Actions
  state.statistics.downloadRate + media.sumOf { if (it.isRunning) it.bytesPerSecond else 0.0 } >= 1 || state.statistics.uploadRate >= 1 -> Capsule.Overview
  else -> Capsule.None
}

@Composable
private fun SelectionActions(app: AppModel, state: Transfers, modifier: Modifier) {
  val ids = app.selection
  val chosen = state.torrents.filter { it.id in ids }
  Row(modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
    ActionIcon(R.drawable.ic_close, stringResource(R.string.cancel)) { app.endSelecting() }
    Text(
      pluralStringResource(R.plurals.selected_count, ids.size, ids.size), Modifier.weight(1f, fill = false).padding(end = 8.dp), style = MaterialTheme.typography.labelLarge, maxLines = 1,
      autoSize = TextAutoSize.StepBased(10.sp, MaterialTheme.typography.labelLarge.fontSize, 0.5.sp))
    if (chosen.any { it.activity.isResting }) ActionIcon(R.drawable.ic_play, stringResource(R.string.resume)) { app.transfers.resume(ids) }
    else ActionIcon(R.drawable.ic_pause, stringResource(R.string.pause)) { app.transfers.pause(ids) }
    ActionIcon(R.drawable.ic_link, stringResource(R.string.copy_magnet)) { app.copyMagnets(ids) }
    ActionIcon(R.drawable.ic_delete, stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    ActionIcon(R.drawable.ic_more, stringResource(R.string.more)) { app.sheet = SheetContent.Actions(ids) }
  }
}

// Swirl's own look

fun capsule(app: AppModel, moving: Moving) = if (app.isSelecting) Capsule.Actions else if (moving.isEmpty) Capsule.None else Capsule.Overview

/** How tall the bar above the tabs is on an iPhone. */
val overviewHeight = 48.dp

/**
 * What's moving, all together, or what can be done with the transfers that are chosen: iOS/App/Transfers/Overview.swift.
 * In the row of a wide window Material You has it, too.
 */
@Composable
fun OverviewBar(app: AppModel, kind: Capsule, state: Transfers, media: List<MediaItem>, moving: Moving, backdrop: Backdrop, modifier: Modifier = Modifier, tall: Dp = overviewHeight) {
  val glow = rememberTouchGlow()
  Box(modifier.fillMaxWidth().height(tall).testTag("speeds").lightsUpWhenTouched(glow).then(if (isMaterial) Modifier.glass(backdrop, glassTint(), glow = glow) else Modifier.appleGlass(backdrop, glow))) {
    // The bar has one height, so its words don't follow the largest text sizes.
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
      AnimatedContent(kind == Capsule.Actions, transitionSpec = { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "bar") { isChoosing ->
        if (isChoosing && isMaterial) SelectionActions(app, state, Modifier.fillMaxSize()) else if (isChoosing) ChosenActions(app, state) else Summary(app, state, media, moving)
      }
    }
  }
}

@Composable
private fun Summary(app: AppModel, state: Transfers, media: List<MediaItem>, moving: Moving) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val status = LocalStatusColors.current
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  val parts = listOfNotNull(
    pluralStringResource(R.plurals.transfer_count, moving.items.size, moving.items.size), moving.progress?.takeIf { moving.isDownloading }?.let { Format.percent(it) }, moving.eta?.let { stringResource(R.string.time_remaining, Format.eta(it)) })
  // What doesn't fit is left out rather than cut, first the word after the time. How many there are matters least.
  val time = moving.eta?.let { Format.eta(it) }
  val choices = (listOf(parts) + (if (time != null) parts.dropLast(1) + time else parts).let { short -> short.indices.map(short::drop) }).map { it.joinToString(" · ") }
  val measurer = rememberTextMeasurer()
  BoxWithConstraints {
    // Both speeds are always there. The picture goes first where there isn't room for everything, and then the button, which the list has in its menu, too.
    val speeds = 210.dp * LocalDensity.current.fontScale.coerceAtLeast(1f) + if (settings.alternativeSpeedsEnabled) 26.dp else 0.dp
    val hasPause = maxWidth >= 16.dp + speeds + 52.dp
    val hasPicture = maxWidth >= 16.dp + 42.dp + speeds + 52.dp
    val most = with(LocalDensity.current) { (maxWidth - 16.dp - (if (hasPicture) 42.dp else 0.dp) - if (hasPause) 52.dp else 16.dp).toPx() }
    val words = choices.firstOrNull { measurer.measure(it, captionStyle, softWrap = false).size.width <= most } ?: choices.last()
    Row(Modifier.fillMaxSize().padding(start = 16.dp, end = if (hasPause) 4.dp else 16.dp), verticalAlignment = Alignment.CenterVertically) {
      Row(
        Modifier.weight(1f).fillMaxHeight().clickable(null, null, role = Role.Button, onClickLabel = stringResource(R.string.overview_open)) { app.sheet = SheetContent.Overview },
        Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
      ) {
        if (hasPicture) if (isMaterial) FillingArrow(28.dp, moving.progress) else FillingAppIcon(moving.progress, 30.dp)
        Column {
          Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
            Speed(R.drawable.ic_arrow_down, downloadRate(state, media), status.download, stringResource(R.string.download_speed))
            Speed(R.drawable.ic_arrow_up, state.statistics.uploadRate, status.upload, stringResource(R.string.upload_speed))
            if (settings.alternativeSpeedsEnabled) Icon(painterResource(R.drawable.ic_turtle_fill), stringResource(R.string.alternative_on), Modifier.size(18.dp), quiet)
          }
          Text(words, color = quiet, style = captionStyle, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
      }
      if (hasPause) {
        val resumes = moving.isEmpty && canResumeAny(state, media)
        BarButton(if (resumes) R.drawable.ic_play else R.drawable.ic_pause, stringResource(if (resumes) R.string.resume_all else R.string.pause_all), Modifier.width(48.dp)) {
          haptics.switched(resumes)
          if (resumes) app.transfers.resumeAll() else app.transfers.pauseAll()
        }
      }
    }
  }
}

@Composable
private fun ChosenActions(app: AppModel, state: Transfers) {
  val ids = app.chosen
  val isResting = state.torrents.any { it.id in ids && it.activity.isResting }
  val isOn = ids.isNotEmpty()
  var hasMenu by remember { mutableStateOf(false) }
  Row(Modifier.fillMaxSize().padding(horizontal = 8.dp).alpha(if (isOn) 1f else 0.4f), verticalAlignment = Alignment.CenterVertically) {
    val each = Modifier.weight(1f)
    if (isResting) BarButton(R.drawable.ic_play, stringResource(R.string.resume), each, isOn) { app.transfers.resume(ids) }
    else BarButton(R.drawable.ic_pause, stringResource(R.string.pause), each, isOn) { app.transfers.pause(ids) }
    BarButton(R.drawable.ic_force_start, stringResource(R.string.force_start), each, isOn) { app.transfers.forceStart(ids) }
    BarButton(R.drawable.ic_link, stringResource(R.string.copy_magnet), each, isOn) { app.copyMagnets(ids) }
    BarButton(R.drawable.ic_line_share, stringResource(R.string.share), each, isOn) { share(app, ids) }
    BarButton(R.drawable.ic_line_trash, stringResource(R.string.remove), each, isOn, MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    Box(each) {
      BarButton(R.drawable.ic_more, stringResource(R.string.more), Modifier.fillMaxWidth(), isOn, turn = 90f) { hasMenu = true }
      TransferMenu(app, ids, hasMenu) { hasMenu = false }
    }
  }
}

/** Starts what was chosen for a link. */
@Composable
fun DownloadBar(composer: ComposerModel, backdrop: Backdrop, modifier: Modifier = Modifier, tall: Dp = overviewHeight) {
  // It keeps what it says while it leaves.
  var info by remember { mutableStateOf(composer.info) }
  composer.info?.let { info = it }
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val color = MaterialTheme.colorScheme.onPrimary
  val density = LocalDensity.current
  val size = info?.let(composer::size)?.let(Format::bytes)
  Row(
    modifier.fillMaxWidth().height(tall).alpha(if (composer.isLooking) 0.6f else 1f).sinks(interaction, 0.96f).lightsUpWhenTouched(glow).glass(backdrop, MaterialTheme.colorScheme.primary.copy(alpha = 0.94f), glow = glow)
      .clickable(interaction, null, !composer.isLooking, role = Role.Button, onClick = composer::download).padding(horizontal = 16.dp),
    Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
  ) {
    // The bar has one height, so its words don't follow the largest text sizes.
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
      Icon(painterResource(if (isMaterial) R.drawable.ic_download else R.drawable.ic_arrow_down), null, Modifier.size(24.dp), color)
      Text(
        stringResource(if (composer.ready.size == 1 && info?.entries.isNullOrEmpty()) R.string.download_file else R.string.download_all), Modifier.weight(1f, fill = false), color,
        style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
      if (size != null) Text(size, color = color.copy(alpha = 0.8f), style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), maxLines = 1)
    }
  }
}

/** An icon on a bar, which can be touched over the bar's whole height. */
@Composable
private fun BarButton(icon: Int, label: String, modifier: Modifier, isEnabled: Boolean = true, color: Color = MaterialTheme.colorScheme.onSurface, turn: Float = 0f, act: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  Box(modifier.fillMaxHeight().sinks(interaction, 0.86f).clickable(interaction, null, isEnabled, role = Role.Button, onClick = act).semantics { contentDescription = label }, Alignment.Center) {
    Icon(painterResource(icon), null, Modifier.size(24.dp).rotate(turn), color)
  }
}
