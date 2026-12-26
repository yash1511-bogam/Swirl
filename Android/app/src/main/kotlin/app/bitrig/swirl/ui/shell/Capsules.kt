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
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.Backdrop
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.store.Transfers
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.transfers.Speed
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** Total speeds while something moves, and what can be done with the selection while there is one. */
@Composable
fun FloatingCapsule(app: AppModel, state: Transfers, media: List<MediaItem>, isSlow: Boolean, backdrop: Backdrop, modifier: Modifier = Modifier) {
  val glow = rememberTouchGlow()
  val download = state.statistics.downloadRate + media.sumOf { if (it.isRunning) it.bytesPerSecond else 0.0 }
  val upload = state.statistics.uploadRate
  val content = when {
    app.isSelecting -> Capsule.Actions
    download >= 1 || upload >= 1 -> Capsule.Overview
    else -> Capsule.None
  }
  AnimatedContent(
    content, modifier, { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) using SizeTransform(false) { _, _ -> Springs.medium() } }, Alignment.BottomCenter,
    label = "capsule",
  ) { kind ->
    when (kind) {
      Capsule.None -> Box(Modifier)
      Capsule.Overview -> {
        val interaction = remember { MutableInteractionSource() }
        val haptics = LocalHaptics.current
        // The shadow needs room inside of the animated content, which clips.
        Row(
          Modifier.padding(horizontal = 20.dp, vertical = 10.dp).height(46.dp).sinks(interaction, 0.95f).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow)
            .clickable(interaction, null, role = Role.Button, onClickLabel = stringResource(R.string.overview_open)) {
              haptics.click()
              app.sheet = SheetContent.Overview
            }
            .padding(start = 12.dp, end = 18.dp),
          Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
        ) {
          LayeredArrow(26.dp, level = state.overallProgress?.toFloat() ?: 1f)
          Speed(R.drawable.ic_arrow_down, download, LocalStatusColors.current.download, stringResource(R.string.download_speed))
          Speed(R.drawable.ic_arrow_up, upload, LocalStatusColors.current.upload, stringResource(R.string.upload_speed))
          if (isSlow) Icon(painterResource(R.drawable.ic_turtle_fill), stringResource(R.string.alternative_on), Modifier.size(20.dp), MaterialTheme.colorScheme.primary)
        }
      }
      Capsule.Actions -> SelectionActions(app, state, Modifier.padding(horizontal = 12.dp, vertical = 10.dp).height(56.dp).lightsUpWhenTouched(glow).glass(backdrop, glassTint(), glow = glow))
    }
  }
}

private enum class Capsule { None, Overview, Actions }

@Composable
private fun SelectionActions(app: AppModel, state: Transfers, modifier: Modifier) {
  val ids = app.selection
  val chosen = state.torrents.filter { it.id in ids }
  Row(modifier.padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically) {
    ActionIcon(R.drawable.ic_close, stringResource(R.string.cancel)) { app.endSelecting() }
    Text(pluralStringResource(R.plurals.selected_count, ids.size, ids.size), Modifier.padding(end = 6.dp), style = MaterialTheme.typography.labelLarge, maxLines = 1)
    if (chosen.any { it.activity.isResting }) ActionIcon(R.drawable.ic_play, stringResource(R.string.resume)) { app.transfers.resume(ids) }
    else ActionIcon(R.drawable.ic_pause, stringResource(R.string.pause)) { app.transfers.pause(ids) }
    ActionIcon(R.drawable.ic_link, stringResource(R.string.copy_magnet)) { app.copyMagnets(ids) }
    ActionIcon(R.drawable.ic_delete, stringResource(R.string.remove), color = MaterialTheme.colorScheme.error) { app.requestRemoval(ids) }
    ActionIcon(R.drawable.ic_more, stringResource(R.string.more)) { app.sheet = SheetContent.Actions(ids) }
  }
}
