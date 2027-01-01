package app.bitrig.swirl.ui.detail

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SliderState
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.add.GroupTitle
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.NumberDialog
import app.bitrig.swirl.ui.parts.Slider
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalTones
import kotlin.math.log2
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlinx.coroutines.delay

// The rows and cards on a transfer's page in Swirl's own look: InfoCard and what's in it in TransferPage.swift. They're lower than the ones
// in the settings, because most of them only tell something.

internal class InfoScope {
  internal val rows = mutableListOf<@Composable () -> Unit>()
  fun row(content: @Composable () -> Unit) { rows += content }
}

/** A titled card of rows. */
@Composable
internal fun InfoCard(title: String? = null, rows: InfoScope.() -> Unit) {
  val all = InfoScope().apply(rows).rows
  Column(Modifier.readable(), Arrangement.spacedBy(8.dp)) {
    if (title != null) GroupTitle(title)
    Column(Modifier.fillMaxWidth().paper(RoundedCornerShape(20.dp))) {
      all.forEachIndexed { index, row ->
        row()
        if (index < all.lastIndex) Line(16.dp)
      }
    }
  }
}

/** A fact, with its value at the end, or below it when the words are very large. */
@Composable
internal fun Fact(title: String, value: String) {
  val modifier = Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}.padding(horizontal = 16.dp, vertical = 12.dp)
  val style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum")
  if (hasLargeText) Column(modifier, Arrangement.spacedBy(2.dp)) {
    Text(title, style = MaterialTheme.typography.bodyLarge)
    Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, style = style)
  } else Row(modifier, Arrangement.spacedBy(12.dp)) {
    Text(title, style = MaterialTheme.typography.bodyLarge)
    Text(value, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.End, style = style)
  }
}

/** Something to touch, with whatever is at its end. */
@Composable
internal fun ActLine(title: String, color: Color = MaterialTheme.colorScheme.onSurface, act: () -> Unit, end: @Composable RowScope.() -> Unit = {}) = Row(
  Modifier.fillMaxWidth().clickable(role = Role.Button, onClick = act).heightIn(min = 48.dp).padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
) {
  Text(title, color = color, style = MaterialTheme.typography.bodyLarge)
  end()
}

@Composable
internal fun SwitchLine(title: String, isOn: Boolean, change: (Boolean) -> Unit) {
  val haptics = LocalHaptics.current
  val mayChange = LocalMayChange.current
  Row(
    Modifier.fillMaxWidth().toggleable(isOn, null, null, mayChange, Role.Switch) {
      change(it)
      haptics.switched(it)
    }.heightIn(min = 52.dp).alpha(if (mayChange) 1f else 0.45f).padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
    Toggle(isOn, null)
  }
}

/** A value with the iPhone's two buttons for one step less or more. Holding one of them goes on. */
@Composable
internal fun StepLine(title: String, value: String, canLess: Boolean, canMore: Boolean, step: (Int) -> Unit) {
  val mayChange = LocalMayChange.current
  Row(Modifier.fillMaxWidth().semantics { stateDescription = value }.heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    if (hasLargeText) Column(Modifier.weight(1f)) {
      Text(title, style = MaterialTheme.typography.bodyLarge)
      Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum"))
    } else {
      Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
      Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum"))
    }
    Row(Modifier.background(LocalTones.current.well, CircleShape), verticalAlignment = Alignment.CenterVertically) {
      StepButton(R.drawable.ic_remove, stringResource(R.string.less), canLess && mayChange) { step(-1) }
      Box(Modifier.size(1.dp, 18.dp).background(LocalTones.current.separator))
      StepButton(R.drawable.ic_add, stringResource(R.string.add_more), canMore && mayChange) { step(1) }
    }
  }
}

@Composable
private fun StepButton(@DrawableRes icon: Int, label: String, isEnabled: Boolean, act: () -> Unit) {
  val haptics = LocalHaptics.current
  val interaction = remember { MutableInteractionSource() }
  val isPressed by interaction.collectIsPressedAsState()
  val now by rememberUpdatedState(act)
  var isRepeating by remember { mutableStateOf(false) }
  LaunchedEffect(isPressed) {
    if (!isPressed) return@LaunchedEffect
    isRepeating = false
    delay(450)
    isRepeating = true
    while (true) {
      haptics.step()
      now()
      delay(90)
    }
  }
  // It can be touched over the whole height of the row.
  Box(
    Modifier.size(48.dp, 34.dp).clickable(interaction, null, isEnabled, role = Role.Button) {
      if (!isRepeating) {
        haptics.step()
        act()
      }
    }.semantics { contentDescription = label }.alpha(if (isEnabled) 1f else 0.35f), Alignment.Center,
  ) { Icon(painterResource(icon), null, Modifier.size(22.dp)) }
}

/** A speed in kilobytes per second: typed, or dragged on a slider that's finer for small numbers. */
@Composable
internal fun SpeedLimitLine(title: String, value: Int, side: Dp = 16.dp, change: (Int) -> Unit) {
  val haptics = LocalHaptics.current
  var shown by remember(value) { mutableIntStateOf(value) }
  var isTyping by remember { mutableStateOf(false) }
  var tick by remember { mutableIntStateOf(0) }
  val unit = stringResource(R.string.kbps_unit)
  val mayChange = LocalMayChange.current
  Column(Modifier.fillMaxWidth().alpha(if (mayChange) 1f else 0.45f).padding(horizontal = side, vertical = 4.dp)) {
    Row(Modifier.fillMaxWidth().heightIn(min = 40.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
      Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
      Text(
        Format.number(shown),
        Modifier.minimumInteractiveComponentSize().clip(RoundedCornerShape(10.dp)).clickable(mayChange, role = Role.Button) { isTyping = true }.background(LocalTones.current.well).padding(horizontal = 10.dp, vertical = 6.dp),
        style = MaterialTheme.typography.bodyLarge.copy(fontFeatureSettings = "tnum"))
      Text(unit, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
    }
    val state = remember { SliderState(place(value), 0, 3f..17f) }
    LaunchedEffect(value) { state.value = place(value) }
    Slider(
      state,
      {
        state.value = it
        shown = rounded(2.0.pow(it.toDouble()))
        if (it.toInt() != tick) haptics.step()
        tick = it.toInt()
      }, Modifier.semantics { contentDescription = title }, onValueChangeFinished = { change(shown) })
  }
  if (isTyping) NumberDialog(title, shown, 1..1_000_000, unit, { isTyping = false }) {
    isTyping = false
    change(it)
  }
}

private fun place(value: Int) = log2(value.coerceIn(8, 131_072).toDouble()).toFloat()

private fun rounded(value: Double): Int {
  val step = if (value < 100) 5 else if (value < 1_000) 25 else if (value < 10_000) 100 else 1_000
  return ((value / step).roundToInt() * step).coerceAtLeast(1)
}

/** The line above a list on a transfer's page. */
@Composable
internal fun PartTitle(modifier: Modifier = Modifier, content: @Composable RowScope.() -> Unit) =
  Row(modifier.readable().padding(horizontal = 4.dp).padding(bottom = 8.dp).heightIn(min = 24.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically, content)

/** Words to touch in it. They can be hit well above and below, without taking up that room. */
@Composable
internal fun PartAct(text: String, @DrawableRes icon: Int? = null, isEnabled: Boolean = true, act: () -> Unit) {
  val color = if (isEnabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline
  Row(Modifier.takes(24.dp).clickable(null, null, isEnabled, role = Role.Button, onClick = act).heightIn(min = 48.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically) {
    if (icon != null) Icon(painterResource(icon), null, Modifier.size(20.dp), color)
    Text(text, color = color, style = MaterialTheme.typography.bodyMedium)
  }
}

/** One of the rows of a card in a long list, where the card can't be drawn as a whole. */
@Composable
internal fun Modifier.cardPiece(index: Int, count: Int): Modifier {
  val round = 20.dp
  val isFirst = index == 0
  val isLast = index == count - 1
  val top = if (isFirst) round else 0.dp
  val bottom = if (isLast) round else 0.dp
  val edge = LocalTones.current.hairline
  return clip(RoundedCornerShape(top, top, bottom, bottom)).background(card).drawWithContent {
    drawContent()
    // The edge of the whole card, of which only this piece shows.
    clipRect {
      val line = 0.75.dp.toPx()
      val beyond = round.toPx() * 2
      val from = if (isFirst) line / 2 else -beyond
      val to = if (isLast) size.height - line / 2 else size.height + beyond
      drawRoundRect(edge, Offset(line / 2, from), Size(size.width - line, to - from), CornerRadius(round.toPx()), Stroke(line))
    }
  }
}
