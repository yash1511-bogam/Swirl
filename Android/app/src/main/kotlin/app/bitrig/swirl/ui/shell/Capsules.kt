package app.bitrig.swirl.ui.shell

import androidx.compose.animation.AnimatedContent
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
import androidx.compose.ui.platform.LocalResources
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
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.remote.RemoteRight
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
import app.bitrig.swirl.ui.media.ComposerModel
import app.bitrig.swirl.ui.media.buttonDetail
import app.bitrig.swirl.ui.media.buttonTitle
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.FillingArrow
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isHandAtEnd
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.transfers.FillingAppIcon
import app.bitrig.swirl.ui.transfers.Moving
import app.bitrig.swirl.ui.transfers.Speed
import app.bitrig.swirl.ui.transfers.TransferMenu
import app.bitrig.swirl.ui.transfers.canResumeAny
import app.bitrig.swirl.ui.transfers.chosen
import app.bitrig.swirl.ui.transfers.downloadRate
import app.bitrig.swirl.ui.transfers.share

/** What's in the bar beside the + button. */
enum class Capsule { None, Overview, Actions, Download }

/** While a link is being prepared, the speeds make way for its button, which would be far below all the choices otherwise. */
fun Capsule.whileComposing(app: AppModel, composer: ComposerModel) =
  if (this == Capsule.Actions || app.tab != Tab.media || app.pages.isNotEmpty() || !composer.isComposing) this
  else if (composer.info != null || !composer.isMedia && composer.web.handler != null) Capsule.Download else Capsule.None

@Composable
private fun SelectionActions(app: AppModel, state: Transfers, modifier: Modifier) {
  val ids = app.selection
  val chosen = state.torrents.filter { it.id in ids }
  // What the server that's shown would refuse isn't offered there.
  val controls = shownRight(app) >= RemoteRight.control
  Row(modifier.padding(horizontal = 8.dp), verticalAlignment = Alignment.CenterVertically) {
    ActionIcon(R.drawable.ic_close, stringResource(R.string.cancel)) { app.endSelecting() }
    Text(
      pluralStringResource(R.plurals.selected_count, ids.size, ids.size), Modifier.weight(1f, fill = false).padding(end = 8.dp), style = MaterialTheme.typography.labelLarge, maxLines = 1,
      autoSize = TextAutoSize.StepBased(10.sp, MaterialTheme.typography.labelLarge.fontSize, 0.5.sp))
    if (controls) {
      if (chosen.any { it.activity.isResting }) ActionIcon(R.drawable.ic_play, stringResource(R.string.resume)) { app.transfers.resume(ids) }
      else ActionIcon(R.drawable.ic_pause, stringResource(R.string.pause)) { app.transfers.pause(ids) }
    }
    ActionIcon(R.drawable.ic_link, stringResource(R.string.copy_magnet)) { app.copyMagnets(ids) }
    if (controls) ActionIcon(R.drawable.ic_delete, stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    ActionIcon(R.drawable.ic_more, stringResource(R.string.more)) { app.sheet = SheetContent.Actions(ids) }
  }
}

// Swirl's own look

fun capsule(app: AppModel, moving: Moving) = if (app.isSelecting) Capsule.Actions else if (moving.isEmpty) Capsule.None else Capsule.Overview

/**
 * What's moving, all together, or what can be done with the transfers that are chosen: iOS/App/Transfers/Overview.swift.
 * Material You has it, too.
 */
@Composable
fun OverviewBar(app: AppModel, kind: Capsule, state: Transfers, media: List<MediaItem>, moving: Moving, backdrop: Backdrop, modifier: Modifier = Modifier) {
  val glow = rememberTouchGlow()
  Box(modifier.fillMaxWidth().height(rowHeight).testTag("speeds").lightsUpWhenTouched(glow).then(if (isMaterial) Modifier.glass(backdrop, glassTint(), glow = glow) else Modifier.appleGlass(backdrop, glow))) {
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
    // The button is on the side of the hand.
    val isTurned = isHandAtEnd
    val pause = @Composable {
      if (hasPause) {
        val resumes = moving.isEmpty && canResumeAny(state, media)
        BarButton(if (resumes) R.drawable.ic_play else R.drawable.ic_pause, stringResource(if (resumes) R.string.resume_all else R.string.pause_all), Modifier.width(48.dp)) {
          haptics.switched(resumes)
          if (resumes) app.transfers.resumeAll() else app.transfers.pauseAll()
        }
      }
    }
    Row(Modifier.fillMaxSize().padding(start = if (hasPause && !isTurned) 4.dp else 16.dp, end = if (hasPause && isTurned) 4.dp else 16.dp), verticalAlignment = Alignment.CenterVertically) {
      if (!isTurned) pause()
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
      if (isTurned) pause()
    }
  }
}

@Composable
private fun ChosenActions(app: AppModel, state: Transfers) {
  val ids = app.chosen
  val isResting = state.torrents.any { it.id in ids && it.activity.isResting }
  val isOn = ids.isNotEmpty()
  var hasMenu by remember { mutableStateOf(false) }
  // What the server that's shown would refuse isn't offered there.
  val controls = shownRight(app) >= RemoteRight.control
  Row(Modifier.fillMaxSize().padding(horizontal = 8.dp).alpha(if (isOn) 1f else 0.4f), verticalAlignment = Alignment.CenterVertically) {
    val each = Modifier.weight(1f)
    if (!controls) Unit
    else if (isResting) BarButton(R.drawable.ic_play, stringResource(R.string.resume), each, isOn) { app.transfers.resume(ids) }
    else BarButton(R.drawable.ic_pause, stringResource(R.string.pause), each, isOn) { app.transfers.pause(ids) }
    if (controls) BarButton(R.drawable.ic_force_start, stringResource(R.string.force_start), each, isOn) { app.transfers.forceStart(ids) }
    BarButton(R.drawable.ic_link, stringResource(R.string.copy_magnet), each, isOn) { app.copyMagnets(ids) }
    BarButton(R.drawable.ic_line_share, stringResource(R.string.share), each, isOn) { share(app, ids) }
    if (controls) BarButton(R.drawable.ic_line_trash, stringResource(R.string.remove), each, isOn, MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    Box(each) {
      BarButton(R.drawable.ic_more, stringResource(R.string.more), Modifier.fillMaxWidth(), isOn, turn = 90f) { hasMenu = true }
      TransferMenu(app, ids, hasMenu) { hasMenu = false }
    }
  }
}

/** Starts what was chosen for a link. */
@Composable
fun DownloadBar(composer: ComposerModel, backdrop: Backdrop, modifier: Modifier = Modifier) {
  // It keeps what it says while it leaves.
  var info by remember { mutableStateOf(composer.info) }
  composer.info?.let { info = it }
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  val color = MaterialTheme.colorScheme.onPrimary
  val density = LocalDensity.current
  // Files, a page's files and torrents have their own words (WebParts.kt).
  val isFiles = !composer.isMedia
  val size = if (isFiles) composer.web.buttonDetail(LocalResources.current) else info?.let(composer::size)?.let(Format::bytes)
  val isEnabled = if (isFiles) composer.web.canAdd else !composer.isLooking
  Row(
    modifier.fillMaxWidth().height(rowHeight).alpha(if (isEnabled) 1f else 0.6f).sinks(interaction, 0.96f).lightsUpWhenTouched(glow).glass(backdrop, MaterialTheme.colorScheme.primary.copy(alpha = 0.94f), glow = glow)
      .clickable(interaction, null, isEnabled, role = Role.Button, onClick = if (isFiles) composer::addFiles else composer::download).padding(horizontal = 16.dp),
    Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically,
  ) {
    // The bar has one height, so its words don't follow the largest text sizes.
    CompositionLocalProvider(LocalDensity provides Density(density.density, density.fontScale.coerceAtMost(1.15f))) {
      Icon(painterResource(if (isMaterial) R.drawable.ic_download else R.drawable.ic_arrow_down), null, Modifier.size(24.dp), color)
      Text(
        stringResource(if (isFiles) composer.web.buttonTitle() else if (composer.ready.size == 1 && info?.entries.isNullOrEmpty()) R.string.download_file else R.string.download_all), Modifier.weight(1f, fill = false), color,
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
