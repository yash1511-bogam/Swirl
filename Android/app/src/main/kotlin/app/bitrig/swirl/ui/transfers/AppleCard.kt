package app.bitrig.swirl.ui.transfers

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularWavyProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.FittingText
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.color
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.status
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones

/** What a card is there for at the moment. */
sealed interface CardMode {
  data object Usual : CardMode
  data class Choosing(val isChosen: Boolean) : CardMode
  /** @property position Its place in the queue, from 1. */
  data class Ordering(val position: Int, val isHeld: Boolean) : CardMode
}

/**
 * One transfer as on the iPhone: TransferCard.swift. Its ring pauses and resumes it.
 * @param isOpen Whether its page is beside the list.
 * @param handle What moves it in the queue.
 */
@Composable
fun AppleCard(
  torrent: Torrent, isCompact: Boolean, actions: CardActions, modifier: Modifier = Modifier, mode: CardMode = CardMode.Usual, isOpen: Boolean = false,
  spoken: List<CustomAccessibilityAction>? = null, handle: @Composable () -> Unit = {},
) {
  val interaction = remember { MutableInteractionSource() }
  val shape = RoundedCornerShape(if (isCompact) 18.dp else 24.dp)
  val status = torrent.status(LocalResources.current)
  val toggle = stringResource(if (torrent.activity.isResting) R.string.resume else R.string.pause)
  val select = stringResource(R.string.select)
  val remove = stringResource(R.string.remove)
  val isChosen = (mode as? CardMode.Choosing)?.isChosen
  val isHeld = (mode as? CardMode.Ordering)?.isHeld == true
  val touch = if (mode is CardMode.Ordering) Modifier
  else Modifier.combinedClickable(interaction, null, onLongClickLabel = select, onLongClick = actions.hold, onClick = actions.open)

  Row(
    modifier.fillMaxWidth().sinks(interaction).then(if (isHeld) Modifier.floats(shape, card, isHigh = true) else Modifier.paper(shape))
      .then(if (isChosen == true || isOpen) Modifier.border(2.dp, MaterialTheme.colorScheme.primary, shape) else Modifier).then(touch)
      .semantics(mergeDescendants = true) {
        if (isChosen != null) selected = isChosen
        stateDescription = "$status, ${Format.percent(torrent.shownProgress, true)}"
        customActions = spoken ?: listOf(
          CustomAccessibilityAction(toggle) { actions.toggle(); true }, CustomAccessibilityAction(select) { actions.hold(); true },
          CustomAccessibilityAction(remove) { actions.remove(); true })
      },
    verticalAlignment = Alignment.CenterVertically,
  ) {
    Row(Modifier.weight(1f).padding(if (isCompact) 12.dp else 16.dp), Arrangement.spacedBy(12.dp), if (isCompact) Alignment.CenterVertically else Alignment.Top) {
      Beginning(torrent, mode, if (isCompact) 38.dp else 50.dp, toggle, if (mode is CardMode.Choosing) actions.open else actions.toggle)
      Column(Modifier.weight(1f), Arrangement.spacedBy(if (isCompact) 2.dp else 4.dp)) {
        Text(
          torrent.name, style = if (isCompact) MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium) else MaterialTheme.typography.titleMedium,
          maxLines = if (hasLargeText) 4 else if (isCompact) 1 else 2, overflow = if (isCompact && !hasLargeText) TextOverflow.MiddleEllipsis else TextOverflow.Ellipsis)
        if (isCompact) Status(torrent, compactStatus(torrent), captionStyle, 15.dp)
        else {
          // While it's moving, the line of speeds has no room for the size.
          val isMoving = torrent.isMoving && torrent.hasMetadata && !torrent.isComplete
          Status(torrent, status, MaterialTheme.typography.bodyMedium, 18.dp, if (isMoving) "$status · ${Format.bytes(torrent.wantedSize)}" else null)
          Numbers(torrent)
        }
      }
    }
    handle()
  }
}

private val Torrent.isMoving get() = downloadRate >= 1 || uploadRate >= 1

/**
 * The words, and small signs for what's special about it.
 * @param more The same with the size after it, where that fits.
 */
@Composable
private fun Status(torrent: Torrent, text: String, style: TextStyle, sign: Dp, more: String? = null) {
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  val accent = MaterialTheme.colorScheme.primary
  val isError = torrent.activity == Activity.error
  Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
    if (more != null && !hasLargeText) FittingText(listOf(more, text), Modifier.weight(1f, fill = false), quiet, style.copy(fontFeatureSettings = "tnum"))
    else Text(
      more ?: text, Modifier.weight(1f, fill = false), if (isError) LocalStatusColors.current.error else quiet, style = style.copy(fontFeatureSettings = "tnum"), maxLines = if (hasLargeText || isError) 3 else 1,
      overflow = TextOverflow.Ellipsis)
    val priority = TransferPriority.of(torrent.priority)
    if (priority == TransferPriority.highest || priority == TransferPriority.high) Icon(painterResource(priority.icon), stringResource(priority.title), Modifier.size(sign), accent)
    if (torrent.isForceStarted) Icon(painterResource(R.drawable.ic_force_start), stringResource(R.string.force_start), Modifier.size(sign), accent)
    if (torrent.destination != null) Icon(painterResource(R.drawable.ic_cloud), stringResource(R.string.in_the_cloud), Modifier.size(sign), quiet)
    if (torrent.isPrivate) Icon(painterResource(R.drawable.ic_lock), stringResource(R.string.private_word), Modifier.size(sign), quiet)
  }
}

@Composable
private fun compactStatus(torrent: Torrent) = listOfNotNull(
  Format.percent(torrent.shownProgress), "↓ ${Format.rate(torrent.downloadRate)}".takeIf { torrent.downloadRate >= 1 }, "↑ ${Format.rate(torrent.uploadRate)}".takeIf { torrent.uploadRate >= 1 },
  stringResource(torrent.activity.title).takeIf { !torrent.isMoving }).joinToString("  ")

@Composable
private fun Numbers(torrent: Torrent) {
  val status = LocalStatusColors.current
  val style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum")
  Column(Modifier.padding(top = 2.dp), Arrangement.spacedBy(6.dp)) {
    // As tall as a wave, so nothing moves when it lies down.
    Box(Modifier.height(10.dp), Alignment.Center) { Bar(torrent.shownProgress, torrent.activity.color, isMoving = torrent.downloadRate >= 1) }
    val speeds: @Composable () -> Unit = {
      if (torrent.downloadRate >= 1) Speed(R.drawable.ic_arrow_down, torrent.downloadRate, status.download, stringResource(R.string.download_speed), style = style)
      if (torrent.uploadRate >= 1) Speed(R.drawable.ic_arrow_up, torrent.uploadRate, status.upload, stringResource(R.string.upload_speed), style = style)
      if (!torrent.isMoving && torrent.isComplete && torrent.ratio > 0) Ratio(torrent.ratio, style)
    }
    val amount: @Composable () -> Unit = { Text(amount(torrent), color = MaterialTheme.colorScheme.onSurfaceVariant, style = style, maxLines = 1) }
    if (hasLargeText) Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
      speeds()
      amount()
    } else Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      // Where there's no room for both speeds the second one goes, and nothing is cut.
      FlowRow(Modifier.weight(1f), Arrangement.spacedBy(8.dp), maxLines = 1) { speeds() }
      amount()
    }
    if (torrent.labels.isNotEmpty()) Row(Modifier.padding(top = 2.dp), Arrangement.spacedBy(8.dp)) { torrent.labels.take(3).forEach { Tag(it) } }
    // The upload half of a transfer to the cloud, under the download's.
    torrent.sending?.let { SendingLine(it) }
    // Why it shares less than it could from the cloud.
    torrent.cloudSeeding?.takeIf { it.notice != null }?.let { CloudSeedingLine(it) }
  }
}

@Composable
private fun amount(torrent: Torrent): String {
  if (!torrent.hasMetadata) return "—"
  val size = Format.bytes(torrent.wantedSize)
  return if (torrent.isComplete) size else if (torrent.isMoving) Format.percent(torrent.shownProgress, true) else stringResource(R.string.of_amount, Format.bytes(torrent.completedSize), size)
}

@Composable
private fun Ratio(ratio: Double, style: TextStyle) {
  val spoken = "${stringResource(R.string.ratio)} ${Format.ratio(ratio)}"
  Row(Modifier.clearAndSetSemantics { contentDescription = spoken }, Arrangement.spacedBy(3.dp), Alignment.CenterVertically) {
    Icon(painterResource(R.drawable.ic_swap), null, Modifier.size(16.dp))
    Text(Format.ratio(ratio), style = style, maxLines = 1)
  }
}

/** A label, small and grey. */
@Composable
private fun RowScope.Tag(name: String) {
  val color = MaterialTheme.colorScheme.onSurfaceVariant
  Row(
    Modifier.weight(1f, fill = false).background(LocalTones.current.well, CircleShape).padding(horizontal = 8.dp, vertical = 4.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
  ) {
    Icon(painterResource(R.drawable.ic_line_tag), null, Modifier.size(12.dp), color)
    Text(name, color = color, style = MaterialTheme.typography.labelSmallEmphasized, maxLines = 1, overflow = TextOverflow.Ellipsis)
  }
}

/** A ring, a mark while transfers are being chosen, or its number in the queue. */
@Composable
private fun Beginning(torrent: Torrent, mode: CardMode, size: Dp, label: String, act: () -> Unit) = AnimatedContent(
  mode, transitionSpec = { (scaleIn(Springs.light(), 0.7f) + fadeIn()) togetherWith (scaleOut(targetScale = 0.7f) + fadeOut()) }, contentKey = { it.javaClass }, label = "beginning",
) { shown ->
  when (shown) {
    CardMode.Usual -> Dial(torrent, size, label, act)
    is CardMode.Choosing -> Box(Modifier.size(size), Alignment.Center) { ChoiceMark(shown.isChosen, size * 0.56f) }
    is CardMode.Ordering -> Box(Modifier.size(size).background(LocalTones.current.well, CircleShape), Alignment.Center) {
      // The circle doesn't grow with the words.
      val number = with(LocalDensity.current) { (size * 0.4f).toSp() }
      Text(Format.number(shown.position), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.titleMedium.copy(fontSize = number, fontWeight = FontWeight.Bold))
    }
  }
}

@Composable
private fun ChoiceMark(isOn: Boolean, size: Dp) {
  val accent = MaterialTheme.colorScheme.primary
  val empty = MaterialTheme.colorScheme.outline
  val full by animateFloatAsState(if (isOn) 1f else 0f, Springs.light(), label = "chosen")
  Box(Modifier.size(size).drawBehind {
    val reach = this.size.minDimension / 2
    drawCircle(empty.copy(alpha = empty.alpha * (1 - full.coerceIn(0f, 1f))), reach - 1.dp.toPx(), style = Stroke(2.dp.toPx()))
    drawCircle(accent, reach * full.coerceAtLeast(0f), alpha = full.coerceIn(0f, 1f))
  }, Alignment.Center) {
    Icon(painterResource(R.drawable.ic_check), null, Modifier.size(size * 0.68f).graphicsLayer { alpha = full.coerceIn(0f, 1f) }, Color.White)
  }
}

/** Progress around a button that pauses or resumes. The ring waves on Android, in whichever look. */
@Composable
private fun Dial(torrent: Torrent, size: Dp, label: String, act: () -> Unit) {
  val haptics = LocalHaptics.current
  val interaction = remember { MutableInteractionSource() }
  val color = torrent.activity.color
  Box(
    // It can be hit well around it, because nothing clips it.
    Modifier.size(size).sinks(interaction, 0.86f).clickable(interaction, null, role = Role.Button, onClickLabel = label) {
      haptics.switched(torrent.activity.isResting)
      act()
    }.semantics { contentDescription = label },
    Alignment.Center,
  ) {
    // Nothing is known about the size yet, so a short piece travels around.
    if (torrent.activity == Activity.fetchingMetadata && !LocalReduceMotion.current) {
      CircularWavyProgressIndicator(Modifier.size(size).clearAndSetSemantics {}, color, MaterialTheme.colorScheme.surfaceVariant)
    } else Ring(torrent.shownProgress, color, size, isMoving = torrent.downloadRate >= 1)
    Box(Modifier.size(size * 0.7f).background(color.copy(alpha = 0.12f), CircleShape), Alignment.Center) {
      AnimatedContent(
        dialSign(torrent), transitionSpec = { (scaleIn(Springs.light(), 0.4f) + fadeIn()) togetherWith (scaleOut(targetScale = 0.4f) + fadeOut()) }, label = "sign",
      ) { sign -> Icon(painterResource(sign), null, Modifier.size(size * 0.5f), color) }
    }
  }
}

/** What the transfer is doing, or what touching the ring would do where that says more. */
private fun dialSign(torrent: Torrent) = when (torrent.activity) {
  Activity.downloading, Activity.fetchingMetadata -> R.drawable.ic_pause
  Activity.seeding -> R.drawable.ic_arrow_up
  Activity.paused, Activity.stopped -> if (torrent.isComplete) R.drawable.ic_check else R.drawable.ic_play
  Activity.queuedForDownload, Activity.queuedForSeeding -> R.drawable.ic_schedule
  Activity.checking -> R.drawable.ic_sync
  Activity.error -> R.drawable.ic_line_exclamation
}
