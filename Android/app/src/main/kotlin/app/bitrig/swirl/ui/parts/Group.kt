package app.bitrig.swirl.ui.parts

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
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
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.theme.LocalIsDark

/** Behind everything, a little darker than the cards on it. */
val canvas: Color @Composable get() = if (LocalIsDark.current) MaterialTheme.colorScheme.surface else MaterialTheme.colorScheme.surfaceContainer
val card: Color @Composable get() = if (LocalIsDark.current) MaterialTheme.colorScheme.surfaceContainerHigh else MaterialTheme.colorScheme.surfaceBright

/** Rows that belong together: one rounded container, with a thin gap between the rows, as in Android's own settings. */
@Composable
fun Group(modifier: Modifier = Modifier, title: String? = null, footer: String? = null, rows: GroupScope.() -> Unit) {
  val items = GroupScope().apply(rows).items
  Column(modifier.fillMaxWidth()) {
    if (title != null) SectionTitle(title)
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
      items.forEachIndexed { index, item ->
        Box(Modifier.fillMaxWidth().clip(groupShape(index, items.size)).background(card)) { item() }
      }
    }
    if (footer != null) {
      Text(footer, Modifier.padding(horizontal = 16.dp, vertical = 8.dp), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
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
  Row(modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp, bottom = 8.dp).heightIn(min = 20.dp), verticalAlignment = Alignment.CenterVertically) {
    Text(
      text, Modifier.weight(1f).semantics { heading() }, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall)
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
  Row(
    modifier.fillMaxWidth().heightIn(min = 60.dp).alpha(if (isEnabled) 1f else 0.45f).padding(horizontal = 16.dp, vertical = 8.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    start?.invoke()
    if (icon != null) Icon(painterResource(icon), null, Modifier.size(24.dp), iconColor)
    val detail = detail?.ifBlank { null }
    Column(Modifier.weight(1f)) {
      Text(title, style = MaterialTheme.typography.bodyLarge)
      if (detail != null) Text(detail, color = detailColor, style = MaterialTheme.typography.bodyMedium)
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
  val set = { on: Boolean ->
    // In this order, so that turning haptics on is felt and turning them off isn't.
    change(on)
    haptics.switched(on)
  }
  val interaction = remember { MutableInteractionSource() }
  Row(
    title, Modifier.toggleable(isOn, interaction, androidx.compose.foundation.LocalIndication.current, isEnabled, Role.Switch, set), detail, icon, isEnabled = isEnabled,
  ) {
    Toggle(isOn, null, isEnabled = isEnabled, interaction = interaction)
  }
}

/** Every switch in the app, with a check mark while it's on. */
@Composable
fun Toggle(isOn: Boolean, change: ((Boolean) -> Unit)?, modifier: Modifier = Modifier, isEnabled: Boolean = true, interaction: MutableInteractionSource? = null) = Switch(
  isOn, change, modifier, enabled = isEnabled, interactionSource = interaction,
  thumbContent = if (isOn) { { Icon(painterResource(R.drawable.ic_check), null, Modifier.size(SwitchDefaults.IconSize)) } } else null)

/** A fact, with its value at the end. */
@Composable
fun InfoRow(title: String, value: String, modifier: Modifier = Modifier, valueColor: Color = MaterialTheme.colorScheme.onSurfaceVariant, @DrawableRes icon: Int? = null) {
  Row(modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 16.dp, vertical = 8.dp).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
    if (icon != null) Icon(painterResource(icon), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    Text(title, style = MaterialTheme.typography.bodyLarge)
    Text(value, Modifier.weight(1f), valueColor, textAlign = TextAlign.End, style = LocalTextStyle.current.merge(MaterialTheme.typography.bodyMedium).copy(fontFeatureSettings = "tnum"))
  }
}

/** Picks one of a few things from a menu. */
@Composable
fun <T> ChoiceRow(title: String, choices: List<T>, chosen: T, name: @Composable (T) -> String, detail: String? = null, @DrawableRes icon: Int? = null, isEnabled: Boolean = true, choose: (T) -> Unit) {
  var isOpen by remember { mutableStateOf(false) }
  val haptics = LocalHaptics.current
  Box {
    Row(title, Modifier.clickable(isEnabled, role = Role.DropdownList) { isOpen = true }, detail, icon, isEnabled = isEnabled) {
      Row(verticalAlignment = Alignment.CenterVertically) {
        Text(name(chosen), color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge)
        Icon(painterResource(R.drawable.ic_expand_more), null, Modifier.size(20.dp), MaterialTheme.colorScheme.primary)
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
  val shown = (if (isGrouped) Format.number(value) else value.toString()) + (unit?.let { " $it" } ?: "")
  fun set(new: Int) {
    val next = new.coerceIn(range)
    if (next != value) {
      haptics.step()
      change(next)
    }
  }
  Row(title, isEnabled = isEnabled, detail = detail, modifier = Modifier.semantics { stateDescription = shown }) {
    Row(verticalAlignment = Alignment.CenterVertically) {
      IconButton({ set(value - step) }, enabled = isEnabled && value > range.first) { Icon(painterResource(R.drawable.ic_remove), stringResource(R.string.less)) }
      Text(
        shown,
        Modifier.clip(RoundedCornerShape(10.dp)).background(MaterialTheme.colorScheme.secondaryContainer)
          .clickable(isEnabled, role = Role.Button) { isTyping = true }.padding(horizontal = 12.dp, vertical = 8.dp),
        MaterialTheme.colorScheme.onSecondaryContainer, style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
      IconButton({ set(value + step) }, enabled = isEnabled && value < range.last) { Icon(painterResource(R.drawable.ic_add), stringResource(R.string.add_more)) }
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

/** An icon in a coloured round shape, for the start of a row. */
@Composable
fun Badge(@DrawableRes icon: Int, color: Color, onColor: Color, modifier: Modifier = Modifier) {
  Box(modifier.size(40.dp).clip(CircleShape).background(color), Alignment.Center) { Icon(painterResource(icon), null, Modifier.size(22.dp), onColor) }
}

/** A button that's only an icon, with words for those who can't see it. */
@Composable
fun ActionIcon(@DrawableRes icon: Int, label: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, color: Color = LocalContentColor.current, act: () -> Unit) {
  IconButton(act, modifier, isEnabled) { Icon(painterResource(icon), label, tint = if (isEnabled) color else color.copy(alpha = 0.38f)) }
}

internal fun Modifier.named(text: String) = semantics { contentDescription = text }
