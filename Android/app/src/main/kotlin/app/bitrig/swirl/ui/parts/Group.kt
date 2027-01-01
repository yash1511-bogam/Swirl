package app.bitrig.swirl.ui.parts

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.layout.layout
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.theme.Hue
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isMaterial

/** Behind everything, a little darker than the cards on it. */
val canvas: Color @Composable get() = if (LocalIsDark.current) MaterialTheme.colorScheme.surface else MaterialTheme.colorScheme.surfaceContainer
val card: Color @Composable get() = if (LocalIsDark.current) MaterialTheme.colorScheme.surfaceContainerHigh else MaterialTheme.colorScheme.surfaceBright

/**
 * Whether what's shown here may be changed from this device: false where a page shows a server's transfers or settings that its rights
 * don't let this device change. Switches, choices, steps, sliders and checkboxes follow it by themselves, and show their values
 * without taking a touch. Buttons that do something say it each.
 */
val LocalMayChange = compositionLocalOf { true }

/** Rows that belong together: one rounded container, with a thin gap between the rows, as in Android's own settings. */
@Composable
fun Group(modifier: Modifier = Modifier, title: String? = null, footer: String? = null, rows: GroupScope.() -> Unit) {
  val items = GroupScope().apply(rows).items
  Column(modifier.fillMaxWidth()) {
    if (title != null) SectionTitle(title)
    if (!isMaterial) Card { items.forEachIndexed { index, item -> SeparatedRow(index < items.lastIndex, item) } }
    else Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
      items.forEachIndexed { index, item ->
        Box(Modifier.fillMaxWidth().clip(groupShape(index, items.size)).background(card)) { item() }
      }
    }
    if (footer != null) {
      Text(footer, Modifier.padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 8.dp), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
  }
}

/** A sheet of paper on the canvas, in Swirl's own look. */
@Composable
fun Card(modifier: Modifier = Modifier, shape: Shape = cardShape, content: @Composable ColumnScope.() -> Unit) {
  Column(modifier.fillMaxWidth().paper(shape), content = content)
}

val cardShape = RoundedCornerShape(24.dp)

/** What a card is made of: its fill, a fine edge, and a shadow that can hardly be seen. */
@Composable
fun Modifier.paper(shape: Shape = cardShape, color: Color = card): Modifier {
  val isDark = LocalIsDark.current
  return (if (isDark) this else dropShadow(shape, Shadow(radius = 8.dp, color = Color.Black, alpha = 0.045f, offset = DpOffset(0.dp, 3.dp))))
    .clip(shape).background(color).border(0.75.dp, LocalTones.current.hairline, shape)
}

/** Where the words of a row begin. The line below it begins there too. */
private val LocalRowStart = staticCompositionLocalOf<MutableState<Dp>?> { null }

@Composable
private fun SeparatedRow(hasLine: Boolean, content: @Composable () -> Unit) {
  val start = remember { mutableStateOf(20.dp) }
  CompositionLocalProvider(LocalRowStart provides start) {
    Box {
      content()
      if (hasLine) Box(Modifier.align(Alignment.BottomStart).padding(start = start.value, end = 20.dp).fillMaxWidth().height(0.75.dp).background(LocalTones.current.separator))
    }
  }
}

class GroupScope {
  internal val items = mutableListOf<@Composable () -> Unit>()
  fun row(content: @Composable () -> Unit) { items += content }
}

/** Round where the group ends, and nearly square where it goes on. */
fun groupShape(index: Int, count: Int): Shape {
  val outer = 22.dp
  val inner = 5.dp
  val top = if (index == 0) outer else inner
  val bottom = if (index == count - 1) outer else inner
  return RoundedCornerShape(top, top, bottom, bottom)
}

@Composable
fun SectionTitle(text: String, modifier: Modifier = Modifier, trailing: @Composable RowScope.() -> Unit = {}) {
  Row(modifier.fillMaxWidth().padding(start = if (isMaterial) 16.dp else 20.dp, end = 4.dp, top = if (isMaterial) 0.dp else 8.dp, bottom = if (isMaterial) 8.dp else 10.dp).heightIn(min = 20.dp), verticalAlignment = Alignment.CenterVertically) {
    Text(
      text, Modifier.weight(1f).semantics { heading() }, color = if (isMaterial) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.titleSmall)
    // Buttons can be touched over more than the title's height, without pushing the rows away.
    Row(Modifier.layout { measurable, constraints ->
      val row = measurable.measure(constraints.copy(minHeight = 0, maxHeight = Constraints.Infinity))
      val height = row.height.coerceAtMost(20.dp.roundToPx())
      layout(row.width, height) { row.placeRelative(0, (height - row.height) / 2) }
    }, content = trailing)
  }
}

/** The layout every row has: an icon, words, and something at the end. */
@Composable
fun Row(
  title: String, modifier: Modifier = Modifier, detail: String? = null, @DrawableRes icon: Int? = null, iconColor: Color = MaterialTheme.colorScheme.onSurfaceVariant,
  isEnabled: Boolean = true, detailColor: Color = MaterialTheme.colorScheme.onSurfaceVariant, below: (@Composable ColumnScope.() -> Unit)? = null, start: (@Composable () -> Unit)? = null,
  end: (@Composable () -> Unit)? = null,
) {
  val isMaterial = isMaterial
  val hasStart = start != null || icon != null
  LocalRowStart.current?.let { SideEffect { it.value = if (hasStart) 64.dp else 20.dp } }
  Row(
    modifier.fillMaxWidth().heightIn(min = if (isMaterial) 60.dp else 54.dp).alpha(if (isEnabled) 1f else 0.45f).padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = if (isMaterial || detail.isNullOrBlank()) 8.dp else 12.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    start?.invoke()
    if (icon != null) Icon(painterResource(icon), null, Modifier.size(24.dp), if (isMaterial || iconColor != MaterialTheme.colorScheme.onSurfaceVariant) iconColor else MaterialTheme.colorScheme.primary)
    val detail = detail?.ifBlank { null }
    Column(Modifier.weight(1f)) {
      Text(title, style = MaterialTheme.typography.bodyLarge)
      if (detail != null) Text(detail, color = detailColor, style = if (isMaterial) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodySmall)
      below?.invoke(this)
    }
    end?.invoke()
  }
}

/** Opens something. */
@Composable
fun LinkRow(title: String, detail: String? = null, @DrawableRes icon: Int? = null, isOutside: Boolean = false, isEnabled: Boolean = true, iconColor: Color = MaterialTheme.colorScheme.onSurfaceVariant, open: () -> Unit) {
  Row(title, Modifier.clickable(isEnabled, role = Role.Button, onClick = open), detail, icon, iconColor, isEnabled) {
    Icon(
      painterResource(if (isOutside) R.drawable.ic_open_in_new else R.drawable.ic_chevron_right), null, Modifier.size(if (isOutside) 18.dp else 22.dp),
      MaterialTheme.colorScheme.outline)
  }
}

@Composable
fun SwitchRow(title: String, isOn: Boolean, detail: String? = null, @DrawableRes icon: Int? = null, isEnabled: Boolean = true, change: (Boolean) -> Unit) {
  val haptics = LocalHaptics.current
  val mayChange = isEnabled && LocalMayChange.current
  val set = { on: Boolean ->
    // In this order, so that turning haptics on is felt and turning them off isn't.
    change(on)
    haptics.switched(on)
  }
  val interaction = remember { MutableInteractionSource() }
  Row(
    title, Modifier.toggleable(isOn, interaction, androidx.compose.foundation.LocalIndication.current, mayChange, Role.Switch, set), detail, icon, isEnabled = mayChange,
  ) {
    Toggle(isOn, null, isEnabled = mayChange, interaction = interaction)
  }
}

/** Every switch in the app. */
@Composable
fun Toggle(isOn: Boolean, change: ((Boolean) -> Unit)?, modifier: Modifier = Modifier, isEnabled: Boolean = true, interaction: MutableInteractionSource? = null) {
  val mayChange = isEnabled && LocalMayChange.current
  if (!isMaterial) return AppleSwitch(isOn, mayChange, if (change == null) modifier else modifier.toggleable(isOn, null, null, mayChange, Role.Switch, change))
  Switch(
    isOn, change, modifier, enabled = mayChange, interactionSource = interaction,
    thumbContent = if (isOn) { { Icon(painterResource(R.drawable.ic_check), null, Modifier.size(SwitchDefaults.IconSize)) } } else null)
}

/** A fact, with its value at the end. */
@Composable
fun InfoRow(title: String, value: String, modifier: Modifier = Modifier, valueColor: Color = MaterialTheme.colorScheme.onSurfaceVariant, @DrawableRes icon: Int? = null) {
  val isMaterial = isMaterial
  LocalRowStart.current?.let { SideEffect { it.value = if (icon != null) 64.dp else 20.dp } }
  Row(modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = if (isMaterial) 16.dp else 20.dp, vertical = 8.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
    if (icon != null) Icon(painterResource(icon), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Text(title, style = MaterialTheme.typography.bodyLarge)
    Text(value, Modifier.weight(1f), valueColor, textAlign = TextAlign.End, style = LocalTextStyle.current.merge(if (isMaterial) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodyLarge).copy(fontFeatureSettings = "tnum"))
  }
}

/** Picks one of a few things from a menu. */
@Composable
fun <T> ChoiceRow(title: String, choices: List<T>, chosen: T, name: @Composable (T) -> String, detail: String? = null, @DrawableRes icon: Int? = null, isEnabled: Boolean = true, choose: (T) -> Unit) {
  var isOpen by remember { mutableStateOf(false) }
  val haptics = LocalHaptics.current
  val mayChange = isEnabled && LocalMayChange.current
  Box {
    Row(title, Modifier.clickable(mayChange, role = Role.DropdownList) { isOpen = true }, detail, icon, isEnabled = mayChange) {
      Row(verticalAlignment = Alignment.CenterVertically) {
        val color = if (isMaterial) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
        Text(name(chosen), color = color, style = if (isMaterial) MaterialTheme.typography.labelLarge else MaterialTheme.typography.bodyLarge)
        Icon(painterResource(if (isMaterial) R.drawable.ic_expand_more else R.drawable.ic_unfold), null, Modifier.size(20.dp), color)
      }
    }
    Box(Modifier.align(Alignment.BottomEnd)) {
      DropdownMenu(isOpen, { isOpen = false }, shape = MaterialTheme.shapes.large) {
        choices.forEach { choice ->
          DropdownMenuItem(
            { Text(name(choice)) },
            {
              if (choice != chosen) haptics.select()
              choose(choice)
              isOpen = false
            },
            trailingIcon = { if (choice == chosen) Icon(painterResource(R.drawable.ic_check), null, tint = MaterialTheme.colorScheme.primary) })
        }
      }
    }
  }
}

/** A number with buttons for one step less or more. Touching the number types it. */
@Composable
fun StepperRow(
  title: String, value: Int, range: IntRange, step: Int = 1, unit: String? = null, isEnabled: Boolean = true, isGrouped: Boolean = true, detail: String? = null,
  change: (Int) -> Unit,
) {
  val haptics = LocalHaptics.current
  var isTyping by remember { mutableStateOf(false) }
  val mayChange = isEnabled && LocalMayChange.current
  val shown = (if (isGrouped) Format.number(value) else value.toString()) + (unit?.let { " $it" } ?: "")
  fun set(new: Int) {
    val next = new.coerceIn(range)
    if (next != value) {
      haptics.step()
      change(next)
    }
  }
  Row(title, isEnabled = mayChange, detail = detail, modifier = Modifier.semantics { stateDescription = shown }) {
    Row(verticalAlignment = Alignment.CenterVertically) {
      IconButton({ set(value - step) }, enabled = mayChange && value > range.first) { Icon(painterResource(R.drawable.ic_remove), stringResource(R.string.less)) }
      Text(
        shown,
        Modifier.clip(RoundedCornerShape(10.dp)).background(if (isMaterial) MaterialTheme.colorScheme.secondaryContainer else LocalTones.current.well)
          .clickable(mayChange, role = Role.Button) { isTyping = true }.padding(horizontal = 12.dp, vertical = 8.dp),
        MaterialTheme.colorScheme.onSecondaryContainer, style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
      IconButton({ set(value + step) }, enabled = mayChange && value < range.last) { Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add_more)) }
    }
  }
  if (isTyping) {
    NumberDialog(title, value, range, unit, { isTyping = false }) {
      isTyping = false
      change(it)
    }
  }
}

@Composable
fun NumberDialog(title: String, value: Int, range: IntRange, unit: String?, dismiss: () -> Unit, done: (Int) -> Unit) {
  var text by remember { mutableStateOf(value.toString()) }
  val number = text.toIntOrNull()
  AlertDialog(
    dismiss,
    confirmButton = { TextButton({ number?.let { done(it.coerceIn(range)) } }, enabled = number != null) { Text(stringResource(R.string.ok)) } },
    dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(title) },
    text = {
      OutlinedTextField(
        text, { text = it.filter(Char::isDigit).take(9) }, singleLine = true, suffix = unit?.let { { Text(it) } },
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), shape = MaterialTheme.shapes.medium)
    })
}

/** What a row or a card is about, as a sign in its colour. */
@Composable
fun Sign(@DrawableRes icon: Int, hue: Hue, modifier: Modifier = Modifier, size: Dp = 26.dp) = Icon(painterResource(icon), null, modifier.size(size), hue.color)

/** A button that's only an icon, with words for those who can't see it. */
@Composable
fun ActionIcon(@DrawableRes icon: Int, label: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, color: Color = LocalContentColor.current, size: Dp = 24.dp, act: () -> Unit) {
  IconButton(act, modifier, isEnabled) { Icon(painterResource(icon), label, Modifier.size(size), if (isEnabled) color else color.copy(alpha = 0.38f)) }
}

internal fun Modifier.named(text: String) = semantics { contentDescription = text }
