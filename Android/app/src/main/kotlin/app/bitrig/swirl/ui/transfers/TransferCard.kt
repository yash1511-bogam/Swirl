package app.bitrig.swirl.ui.transfers

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateColorAsState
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
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Ring
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.color
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.status
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** What can be done with a card, besides swiping it. */
class CardActions(val open: () -> Unit, val hold: () -> Unit, val toggle: () -> Unit, val remove: () -> Unit)

/** One transfer in Android's own design. Its round button pauses and resumes it, and shows how far it is. */
@Composable
fun TransferCard(torrent: Torrent, isSelected: Boolean, isSelecting: Boolean, isCompact: Boolean, actions: CardActions, modifier: Modifier = Modifier, handle: (@Composable () -> Unit)? = null) {
  val resources = LocalResources.current
  val interaction = remember { MutableInteractionSource() }
  val color = torrent.activity.color
  val background by animateColorAsState(if (isSelected) MaterialTheme.colorScheme.secondaryContainer else card, Springs.light(), label = "selected")
  val shape = RoundedCornerShape(if (isCompact) 18.dp else 24.dp)
  val status = torrent.status(resources)
  val toggle = stringResource(if (torrent.activity.isResting) R.string.resume else R.string.pause)
  val select = stringResource(R.string.select)
  val remove = stringResource(R.string.remove)

  Row(
    modifier.fillMaxWidth().sinks(interaction).clip(shape).background(background)
      .then(if (isSelected) Modifier.border(2.dp, MaterialTheme.colorScheme.primary, shape) else Modifier)
      .combinedClickable(interaction, ripple(), onLongClick = actions.hold, onClick = actions.open)
      .semantics(mergeDescendants = true) {
        if (isSelecting) selected = isSelected
        stateDescription = "$status, ${Format.percent(torrent.shownProgress, true)}"
        customActions = listOf(
          CustomAccessibilityAction(toggle) { actions.toggle(); true }, CustomAccessibilityAction(select) { actions.hold(); true },
          CustomAccessibilityAction(remove) { actions.remove(); true })
      }
      .padding(start = 12.dp, end = if (handle != null) 0.dp else 16.dp, top = if (isCompact) 8.dp else 12.dp, bottom = if (isCompact) 8.dp else 12.dp),
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    StateButton(torrent, color, isSelected, isSelecting, if (isCompact) 44 else 52, toggle, if (isSelecting) actions.open else actions.toggle)
    Column(Modifier.weight(1f), Arrangement.spacedBy(if (isCompact) 1.dp else 4.dp)) {
      Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
          torrent.name, Modifier.weight(1f), style = if (isCompact) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.titleMedium,
          maxLines = if (hasLargeText) 4 else if (isCompact) 1 else 3, overflow = TextOverflow.MiddleEllipsis.takeIf { isCompact && !hasLargeText } ?: TextOverflow.Ellipsis, fontWeight = FontWeight.Medium)
        val priority = TransferPriority.of(torrent.priority)
        if (priority != TransferPriority.normal) {
          Icon(
            painterResource(priority.icon), stringResource(priority.title), Modifier.size(18.dp),
            if (priority == TransferPriority.low) MaterialTheme.colorScheme.outline else MaterialTheme.colorScheme.primary)
        }
      }
      if (!isCompact && !torrent.activity.isQueued && torrent.hasMetadata && !(torrent.isComplete && torrent.activity.isResting)) {
        Bar(torrent.shownProgress, color, Modifier.padding(vertical = 2.dp), torrent.downloadRate >= 1)
      }
      Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(
          if (isCompact) "${Format.percent(torrent.shownProgress, true)} · $status" else status, Modifier.weight(1f), if (torrent.errorMessage != null) color else MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), maxLines = if (torrent.errorMessage != null) 3 else if (hasLargeText || !isCompact) 2 else 1, overflow = TextOverflow.Ellipsis)
        if (!isCompact && torrent.hasMetadata) Text(
          if (torrent.isComplete) Format.bytes(torrent.wantedSize) else Format.percent(torrent.shownProgress, true), color = MaterialTheme.colorScheme.onSurfaceVariant,
          style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
      }
      if (torrent.downloadRate >= 1 || torrent.uploadRate >= 1 || (!isCompact && torrent.labels.isNotEmpty())) Speeds(torrent, isCompact)
      // The upload half of a transfer to the cloud, under the download's.
      if (!isCompact) torrent.sending?.let { SendingLine(it) }
      // Why it shares less than it could from the cloud.
      if (!isCompact) torrent.cloudSeeding?.takeIf { it.notice != null }?.let { CloudSeedingLine(it) }
    }
    handle?.invoke()
  }
}

@Composable
private fun Speeds(torrent: Torrent, isCompact: Boolean) {
  FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp), itemVerticalAlignment = Alignment.CenterVertically) {
    if (torrent.downloadRate >= 1) Speed(R.drawable.ic_arrow_down, torrent.downloadRate, LocalStatusColors.current.download, stringResource(R.string.download_speed))
    if (torrent.uploadRate >= 1) Speed(R.drawable.ic_arrow_up, torrent.uploadRate, LocalStatusColors.current.upload, stringResource(R.string.upload_speed))
    if (!isCompact) torrent.labels.forEach { LabelTag(it) }
  }
}

@Composable
fun Speed(icon: Int, rate: Double, color: Color, label: String, modifier: Modifier = Modifier, style: TextStyle = MaterialTheme.typography.labelLarge) {
  val shown = Format.rate(rate, Format.zeroRate)
  Row(modifier.clearAndSetSemantics { contentDescription = "$label $shown" }, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp)) {
    Icon(painterResource(icon), null, Modifier.size(16.dp), color)
    Text(shown, style = style.copy(fontFeatureSettings = "tnum"), maxLines = 1)
  }
}

@Composable
fun LabelTag(name: String) {
  Text(
    name, Modifier.clip(CircleShape).background(MaterialTheme.colorScheme.tertiaryContainer).padding(horizontal = 8.dp, vertical = 2.dp),
    MaterialTheme.colorScheme.onTertiaryContainer, style = MaterialTheme.typography.labelMedium, maxLines = 1)
}

/** Progress in a ring, with the state's icon inside. While selecting it becomes a check mark. */
@Composable
private fun StateButton(torrent: Torrent, color: Color, isSelected: Boolean, isSelecting: Boolean, size: Int, label: String, act: () -> Unit) {
  val haptics = LocalHaptics.current
  val interaction = remember { MutableInteractionSource() }
  val fill by animateColorAsState(if (isSelected) MaterialTheme.colorScheme.primary else color.copy(alpha = 0.13f), Springs.light(), label = "fill")
  val grown by animateFloatAsState(if (isSelecting) 0.86f else 1f, Springs.light(), label = "grown")
  Box(
    Modifier.size(size.dp).sinks(interaction, 0.86f).clip(CircleShape)
      .clickable(interaction, ripple(), role = Role.Button, onClickLabel = label) {
        // While selecting, the card itself answers.
        if (!isSelecting) haptics.switched(torrent.activity.isResting)
        act()
      }
      .semantics { role = Role.Button; contentDescription = label },
    Alignment.Center,
  ) {
    Ring(if (isSelecting) (if (isSelected) 1.0 else 0.0) else torrent.shownProgress, if (isSelecting) MaterialTheme.colorScheme.primary else color, size.dp, isMoving = !isSelecting && torrent.downloadRate >= 1)
    Box(Modifier.size((size * 0.68f * grown).dp).clip(CircleShape).background(fill), Alignment.Center) {
      AnimatedContent(
        if (isSelecting) (if (isSelected) R.drawable.ic_check else 0) else if (torrent.activity.isResting && !torrent.isComplete && torrent.errorMessage == null) R.drawable.ic_play else torrent.activity.icon,
        transitionSpec = { (scaleIn(Springs.light(), 0.4f) + fadeIn()) togetherWith (scaleOut(targetScale = 0.4f) + fadeOut()) }, label = "icon",
      ) { icon ->
        if (icon != 0) Icon(painterResource(icon), null, Modifier.size((size * 0.44f).dp), if (isSelecting) MaterialTheme.colorScheme.onPrimary else color)
        else Box(Modifier.size((size * 0.44f).dp))
      }
    }
  }
}
