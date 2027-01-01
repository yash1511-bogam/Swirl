package app.bitrig.swirl.ui.parts

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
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
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.triStateToggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.KeyboardActionHandler
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog as MaterialAlertDialog
import androidx.compose.material3.Button as MaterialButton
import androidx.compose.material3.ButtonColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu as MaterialDropdownMenu
import androidx.compose.material3.DropdownMenuItem as MaterialDropdownMenuItem
import androidx.compose.material3.FilledIconButton as MaterialFilledIconButton
import androidx.compose.material3.FilledTonalButton as MaterialFilledTonalButton
import androidx.compose.material3.FilledTonalIconButton as MaterialFilledTonalIconButton
import androidx.compose.material3.FilterChip as MaterialFilterChip
import androidx.compose.material3.IconButton as MaterialIconButton
import androidx.compose.material3.LoadingIndicator as MaterialLoadingIndicator
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.OutlinedButton as MaterialOutlinedButton
import androidx.compose.material3.OutlinedSecureTextField as MaterialOutlinedSecureTextField
import androidx.compose.material3.OutlinedTextField as MaterialOutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.Slider as MaterialSlider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.SliderState
import androidx.compose.material3.TextButton as MaterialTextButton
import androidx.compose.material3.TextFieldColors
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TriStateCheckbox as MaterialTriStateCheckbox
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.rememberDialogRoom

// Controls with Material's names, so that pages don't have to know how they look. With Material You they're Android's own. Otherwise they look
// and move the way they do in the iPhone app: iOS/App/Look and the system's controls there.

/** Where a control is, for the ones that look different there. */
private enum class Surroundings { Page, Header, Alert }

private val LocalSurroundings = compositionLocalOf { Surroundings.Page }

/** Buttons in a page's title row lie on round pieces of glass. */
@Composable
fun HeaderButtons(content: @Composable () -> Unit) {
  val color = if (isMaterial) LocalContentColor.current else MaterialTheme.colorScheme.onSurface
  CompositionLocalProvider(LocalSurroundings provides Surroundings.Header, LocalContentColor provides color, content = content)
}

/** The accent, a little lighter at the top. */
val accentFill: Brush
  @Composable get() = MaterialTheme.colorScheme.primary.let { Brush.verticalGradient(listOf(lighter(it), it)) }

private fun lighter(color: Color) = Color(
  (color.red + 0.05f).coerceAtMost(1f), (color.green + 0.08f).coerceAtMost(1f), (color.blue + 0.03f).coerceAtMost(1f), color.alpha)

/** The edge and the soft shadow of a card or a round button. */
@Composable
fun Modifier.floats(shape: Shape, color: Color = LocalTones.current.floating, isHigh: Boolean = false): Modifier {
  val isDark = LocalIsDark.current
  return dropShadow(shape, Shadow(radius = if (isHigh) 28.dp else 10.dp, color = Color.Black, alpha = if (isDark) 0.4f else if (isHigh) 0.18f else 0.07f, offset = DpOffset(0.dp, if (isHigh) 12.dp else 3.dp)))
    .background(color, shape).border(0.75.dp, if (isDark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.07f), shape)
}

@Composable
private fun Pill(
  act: () -> Unit, modifier: Modifier, isEnabled: Boolean, fill: Brush, color: Color, height: Dp, sides: Dp, style: TextStyle, content: @Composable RowScope.() -> Unit,
) {
  val interaction = remember { MutableInteractionSource() }
  Row(
    modifier.minimumInteractiveComponentSize().sinks(interaction, 0.96f).heightIn(min = height).clip(CircleShape).background(fill)
      .clickable(interaction, null, isEnabled, role = Role.Button, onClick = act).padding(horizontal = sides, vertical = 6.dp),
    Arrangement.Center, Alignment.CenterVertically,
  ) { CompositionLocalProvider(LocalContentColor provides color) { ProvideTextStyle(style) { content() } } }
}

/** What a page is there for. */
@Composable
fun Button(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, colors: ButtonColors? = null, content: @Composable RowScope.() -> Unit) {
  if (isMaterial) return MaterialButton(act, modifier, enabled, colors = colors ?: ButtonDefaults.buttonColors(), content = content)
  if (LocalSurroundings.current == Surroundings.Alert) return TextButton(act, modifier, enabled, content)
  Pill(
    act, modifier, enabled, if (colors != null) SolidColor(colors.containerColor) else if (enabled) accentFill else SolidColor(LocalTones.current.well),
    colors?.contentColor ?: if (enabled) Color.White else MaterialTheme.colorScheme.outline, 48.dp, 22.dp, MaterialTheme.typography.titleMedium, content)
}

@Composable
fun FilledTonalButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable RowScope.() -> Unit) {
  if (isMaterial) return MaterialFilledTonalButton(act, modifier, enabled, content = content)
  Pill(
    act, modifier, enabled, SolidColor(MaterialTheme.colorScheme.primary.copy(alpha = if (enabled) 0.13f else 0.05f)),
    if (enabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline, 40.dp, 18.dp, MaterialTheme.typography.labelLarge, content)
}

@Composable
fun OutlinedButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable RowScope.() -> Unit) {
  if (isMaterial) return MaterialOutlinedButton(act, modifier, enabled, content = content)
  Pill(act, modifier, enabled, SolidColor(LocalTones.current.well), MaterialTheme.colorScheme.onSurface, 36.dp, 16.dp, MaterialTheme.typography.labelLarge, content)
}

/** Only words. In an alert it's as wide as the alert. */
@Composable
fun TextButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable RowScope.() -> Unit) {
  if (isMaterial) return MaterialTextButton(act, modifier, enabled, content = content)
  if (LocalSurroundings.current == Surroundings.Alert) {
    Pill(
      act, modifier.fillMaxWidth(), enabled, SolidColor(LocalTones.current.well), if (enabled) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.outline, 48.dp, 12.dp,
      MaterialTheme.typography.titleMedium, content)
  } else {
    Pill(
      act, modifier, enabled, SolidColor(Color.Transparent), if (enabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline, 36.dp, 8.dp,
      MaterialTheme.typography.bodyLarge, content)
  }
}

@Composable
fun IconButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable () -> Unit) {
  if (isMaterial) return MaterialIconButton(act, modifier, enabled, content = content)
  val isHeader = LocalSurroundings.current == Surroundings.Header
  RoundButton(act, modifier, enabled, if (isHeader) 44.dp else 40.dp, if (isHeader) null else SolidColor(Color.Transparent), if (enabled) LocalContentColor.current else MaterialTheme.colorScheme.outline, content)
}

/** The one round button that matters, filled with the accent. */
@Composable
fun FilledIconButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable () -> Unit) {
  if (isMaterial) return MaterialFilledIconButton(act, modifier, enabled, content = content)
  RoundButton(act, modifier, enabled, 44.dp, if (enabled) accentFill else SolidColor(LocalTones.current.well), if (enabled) Color.White else MaterialTheme.colorScheme.outline, content)
}

@Composable
fun FilledTonalIconButton(act: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, content: @Composable () -> Unit) {
  if (isMaterial) return MaterialFilledTonalIconButton(act, modifier, enabled, content = content)
  RoundButton(
    act, modifier, enabled, 44.dp, SolidColor(MaterialTheme.colorScheme.primary.copy(alpha = 0.13f)), if (enabled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline, content)
}

/** @param fill Without one it floats, like the buttons beside a title. */
@Composable
private fun RoundButton(act: () -> Unit, modifier: Modifier, isEnabled: Boolean, size: Dp, fill: Brush?, color: Color, content: @Composable () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  Box(
    modifier.minimumInteractiveComponentSize().sinks(interaction, 0.9f).size(size).then(if (fill == null) Modifier.floats(CircleShape) else Modifier.background(fill, CircleShape))
      .clip(CircleShape).clickable(interaction, null, isEnabled, role = Role.Button, onClick = act),
    Alignment.Center,
  ) { CompositionLocalProvider(LocalContentColor provides color, content = content) }
}

/** Something's going on, and nobody knows for how long. */
@Composable
fun LoadingIndicator(modifier: Modifier = Modifier) {
  if (isMaterial) return MaterialLoadingIndicator(modifier)
  val color = LocalContentColor.current
  val turn = if (LocalReduceMotion.current) null else rememberInfiniteTransition("spinner").animateFloat(0f, 8f, infiniteRepeatable(tween(1000, easing = LinearEasing), RepeatMode.Restart), "spinner")
  Box(modifier.size(28.dp).drawBehind {
    val now = (turn?.value ?: 0f).toInt()
    val reach = size.minDimension / 2
    repeat(8) { index ->
      val age = (now - index + 8) % 8
      rotate(index * 45f) {
        drawLine(color.copy(alpha = color.alpha * (0.75f - age * 0.08f)), Offset(center.x, center.y - reach * 0.46f), Offset(center.x, center.y - reach * 0.88f), reach * 0.19f, StrokeCap.Round)
      }
    }
  })
}

/** One of a few choices, all of which can be seen at once. */
@Composable
fun FilterChip(
  selected: Boolean, act: () -> Unit, label: @Composable () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, leadingIcon: (@Composable () -> Unit)? = null,
  trailingIcon: (@Composable () -> Unit)? = null, shape: Shape? = null, isOnCard: Boolean = false, holdLabel: String? = null, hold: (() -> Unit)? = null,
) {
  if (isMaterial) return if (shape != null) MaterialFilterChip(selected, act, label, modifier, enabled, leadingIcon, trailingIcon, shape) else MaterialFilterChip(selected, act, label, modifier, enabled, leadingIcon, trailingIcon)
  val interaction = remember { MutableInteractionSource() }
  val tones = LocalTones.current
  Row(
    modifier.minimumInteractiveComponentSize().sinks(interaction, 0.94f).heightIn(min = 36.dp).clip(CircleShape)
      .background(if (selected) accentFill else SolidColor(if (isOnCard) tones.well else card), CircleShape)
      .then(if (selected || isOnCard) Modifier else Modifier.border(0.75.dp, tones.hairline, CircleShape))
      .combinedClickable(interaction, null, enabled, role = Role.RadioButton, onLongClickLabel = holdLabel, onLongClick = hold, onClick = act).semantics { this.selected = selected }.padding(horizontal = 16.dp),
    Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
  ) {
    CompositionLocalProvider(LocalContentColor provides if (selected) Color.White else MaterialTheme.colorScheme.onSurface) {
      ProvideTextStyle(MaterialTheme.typography.labelLarge.copy(fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium)) {
        if (leadingIcon != null) Box(Modifier.size(18.dp), Alignment.Center) { leadingIcon() }
        label()
        if (trailingIcon != null) Box(Modifier.size(18.dp), Alignment.Center) { trailingIcon() }
      }
    }
  }
}

/** A few words that exclude each other, side by side in one piece. */
@Composable
fun <T> SegmentedControl(choices: List<T>, chosen: T, name: @Composable (T) -> String, modifier: Modifier = Modifier, choose: (T) -> Unit) {
  val at by animateFloatAsState(choices.indexOf(chosen).coerceAtLeast(0).toFloat(), Springs.medium(), label = "segment")
  val tones = LocalTones.current
  val thumb = if (LocalIsDark.current) Color(0xFF5F6066) else Color.White
  val mayChange = LocalMayChange.current
  // The pill stays as it is, and the row around it is as tall as a finger needs, as for the chips.
  Row(modifier.minimumInteractiveComponentSize().fillMaxWidth().heightIn(min = 36.dp).alpha(if (mayChange) 1f else 0.45f).clip(CircleShape).background(tones.well).drawBehind {
    val inset = 2.dp.toPx()
    val step = (size.width - inset * 2) / choices.size
    val height = size.height - inset * 2
    drawRoundRect(Color.Black.copy(alpha = 0.06f), Offset(inset + at * step, inset + 1.dp.toPx()), Size(step, height), CornerRadius(height / 2))
    drawRoundRect(thumb, Offset(inset + at * step, inset), Size(step, height), CornerRadius(height / 2))
  }.padding(2.dp)) {
    choices.forEach { choice ->
      Box(Modifier.weight(1f).heightIn(min = 32.dp).selectable(choice == chosen, null, null, mayChange, Role.RadioButton) { choose(choice) }.padding(horizontal = 6.dp), Alignment.Center) {
        androidx.compose.material3.Text(
          name(choice), style = MaterialTheme.typography.labelLarge.copy(fontWeight = if (choice == chosen) FontWeight.SemiBold else FontWeight.Medium), maxLines = 1,
          overflow = androidx.compose.ui.text.style.TextOverflow.Ellipsis)
      }
    }
  }
}

/** A switch as wide as a thumb. */
@Composable
internal fun AppleSwitch(isOn: Boolean, isEnabled: Boolean, modifier: Modifier = Modifier) {
  val tones = LocalTones.current
  val at by animateFloatAsState(if (isOn) 1f else 0f, Springs.medium(), label = "switch")
  val track by animateColorAsState(if (isOn) tones.on else tones.off, Springs.medium(), label = "track")
  Box(modifier.size(63.dp, 28.dp).alpha(if (isEnabled) 1f else 0.5f).drawBehind {
    drawRoundRect(track, cornerRadius = CornerRadius(size.height / 2))
    val inset = 2.dp.toPx()
    val thumb = Size(39.dp.toPx(), size.height - inset * 2)
    val x = inset + (size.width - inset * 2 - thumb.width) * at.coerceIn(0f, 1f)
    drawRoundRect(Color.Black.copy(alpha = 0.10f), Offset(x, inset + 1.dp.toPx()), thumb, CornerRadius(thumb.height / 2))
    drawRoundRect(Color.White, Offset(x, inset), thumb, CornerRadius(thumb.height / 2))
  })
}

/** Checked, not checked, or some of what's inside. */
@Composable
fun TriStateCheckbox(state: ToggleableState, act: (() -> Unit)?, modifier: Modifier = Modifier, enabled: Boolean = true) {
  val mayChange = enabled && LocalMayChange.current
  if (isMaterial) return MaterialTriStateCheckbox(state, act, modifier, mayChange)
  val accent = MaterialTheme.colorScheme.primary
  val empty = MaterialTheme.colorScheme.outline
  val toggle = if (act == null) Modifier else Modifier.minimumInteractiveComponentSize().clip(CircleShape).triStateToggleable(state = state, enabled = mayChange, role = Role.Checkbox, onClick = act)
  Box(modifier.then(toggle).alpha(if (mayChange) 1f else 0.45f), Alignment.Center) {
    Box(Modifier.size(24.dp).drawBehind {
      if (state == ToggleableState.Off) drawCircle(empty, size.minDimension / 2 - 1.dp.toPx(), style = Stroke(1.75.dp.toPx())) else drawCircle(accent)
    }, Alignment.Center) {
      if (state != ToggleableState.Off) {
        androidx.compose.material3.Icon(painterResource(if (state == ToggleableState.On) R.drawable.ic_check else R.drawable.ic_remove), null, Modifier.size(16.dp), Color.White)
      }
    }
  }
}

@Composable
fun Slider(state: SliderState, change: ((Float) -> Unit)?, modifier: Modifier = Modifier, enabled: Boolean = true, onValueChangeFinished: (() -> Unit)? = null, isOnFilm: Boolean = false) {
  val interaction = remember { MutableInteractionSource() }
  val mayChange = enabled && LocalMayChange.current
  if (isMaterial || isOnFilm) {
    val colors = if (isOnFilm) SliderDefaults.colors(Color.White, Color.White, inactiveTrackColor = Color.White.copy(alpha = 0.28f)) else SliderDefaults.colors()
    return MaterialSlider(state = state, onValueChange = change ?: {}, modifier = modifier, enabled = mayChange, onValueChangeFinished = onValueChangeFinished, colors = colors, interactionSource = interaction)
  }
  val accent = MaterialTheme.colorScheme.primary
  val rest = LocalTones.current.off
  MaterialSlider(
    state = state, onValueChange = change ?: {}, modifier = modifier, enabled = mayChange, onValueChangeFinished = onValueChangeFinished, interactionSource = interaction,
    thumb = { Box(Modifier.size(38.dp, 24.dp).floats(CircleShape, Color.White)) },
    track = { slider ->
      Box(Modifier.fillMaxWidth().height(6.dp).drawBehind {
        val part = slider.coercedValueAsFraction
        drawRoundRect(rest, cornerRadius = CornerRadius(size.height / 2))
        drawRoundRect(accent, size = Size(size.width * part, size.height), cornerRadius = CornerRadius(size.height / 2))
      })
    })
}

// What opens over a page

@Composable
fun DropdownMenu(isOpen: Boolean, close: () -> Unit, modifier: Modifier = Modifier, shape: Shape = MenuDefaults.shape, content: @Composable ColumnScope.() -> Unit) {
  if (isMaterial) return MaterialDropdownMenu(isOpen, close, modifier, shape = shape, content = content)
  val isDark = LocalIsDark.current
  MaterialDropdownMenu(
    isOpen, close, modifier.widthIn(min = 220.dp).padding(vertical = 4.dp), shape = RoundedCornerShape(28.dp), containerColor = LocalTones.current.floating, tonalElevation = 0.dp, shadowElevation = 20.dp,
    border = BorderStroke(0.75.dp, if (isDark) Color.White.copy(alpha = 0.12f) else Color.Black.copy(alpha = 0.06f)), content = content)
}

@Composable
fun DropdownMenuItem(
  text: @Composable () -> Unit, act: () -> Unit, modifier: Modifier = Modifier, leadingIcon: (@Composable () -> Unit)? = null, trailingIcon: (@Composable () -> Unit)? = null, enabled: Boolean = true,
) {
  if (isMaterial) return MaterialDropdownMenuItem(text, act, modifier, leadingIcon, trailingIcon, enabled)
  Row(
    modifier.fillMaxWidth().clickable(enabled, role = Role.Button, onClick = act).heightIn(min = 46.dp).padding(horizontal = 20.dp, vertical = 8.dp).alpha(if (enabled) 1f else 0.4f),
    Arrangement.spacedBy(14.dp), Alignment.CenterVertically,
  ) {
    ProvideTextStyle(MaterialTheme.typography.bodyLarge) {
      if (leadingIcon != null) Box(Modifier.size(22.dp), Alignment.Center) { leadingIcon() }
      Box(Modifier.weight(1f)) { text() }
      if (trailingIcon != null) Box(Modifier.size(20.dp), Alignment.Center) { trailingIcon() }
    }
  }
}

/** Asks or tells something that can't wait. Two answers are beside each other, and more of them below each other. */
@Composable
fun AlertDialog(
  close: () -> Unit, confirmButton: @Composable () -> Unit, modifier: Modifier = Modifier, dismissButton: (@Composable () -> Unit)? = null, icon: (@Composable () -> Unit)? = null,
  title: (@Composable () -> Unit)? = null, text: (@Composable () -> Unit)? = null, properties: DialogProperties = DialogProperties(),
) {
  // Its answers are in its own window, from which it can be moved.
  if (isMaterial) {
    // Material's own doesn't scroll what it says, which large text or a phone on its side can need, as in Swirl's own look below.
    val scrolling = text?.let { words -> @Composable { Column(Modifier.verticalScroll(rememberScrollState())) { words() } } }
    return MaterialAlertDialog(close, {
      rememberDialogRoom()
      confirmButton()
    }, modifier, dismissButton, icon, title, scrolling, properties = properties)
  }
  Dialog(close, properties) {
    // The page behind it stays easy to see.
    val window = (LocalView.current.parent as? DialogWindowProvider)?.window
    SideEffect { window?.setDimAmount(0.26f) }
    val (wide, tall) = rememberDialogRoom()
    Column(
      modifier.widthIn(min = 280.dp, max = minOf(340.dp, wide)).heightIn(max = tall).floats(RoundedCornerShape(34.dp), isHigh = true).clip(RoundedCornerShape(34.dp)).padding(16.dp),
      Arrangement.spacedBy(16.dp),
    ) {
      Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(horizontal = 10.dp).padding(top = 6.dp), Arrangement.spacedBy(8.dp)) {
        CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurface) {
          if (title != null) ProvideTextStyle(MaterialTheme.typography.titleMedium) { title() }
          if (text != null) CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurfaceVariant, LocalIsInDialog provides true) { ProvideTextStyle(MaterialTheme.typography.bodyMedium) { text() } }
        }
      }
      CompositionLocalProvider(LocalSurroundings provides Surroundings.Alert) {
        if (dismissButton == null) Column(verticalArrangement = Arrangement.spacedBy(8.dp)) { confirmButton() }
        else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
          Box(Modifier.weight(1f)) { dismissButton() }
          Box(Modifier.weight(1f)) { confirmButton() }
        }
      }
    }
  }
}

// Text

/** Without an outline, on a shade of the card that it's on. What it's for is in the empty field instead of above it. */
@Composable
private fun wellColors(isOnCard: Boolean): TextFieldColors {
  val back = if (isOnCard) LocalTones.current.well else card
  val hint = MaterialTheme.colorScheme.outline
  return TextFieldDefaults.colors(
    focusedContainerColor = back, unfocusedContainerColor = back, disabledContainerColor = back, errorContainerColor = back, focusedIndicatorColor = Color.Transparent,
    unfocusedIndicatorColor = Color.Transparent, disabledIndicatorColor = Color.Transparent, errorIndicatorColor = Color.Transparent, focusedPlaceholderColor = hint, unfocusedPlaceholderColor = hint,
    focusedLeadingIconColor = MaterialTheme.colorScheme.onSurfaceVariant, unfocusedLeadingIconColor = MaterialTheme.colorScheme.onSurfaceVariant)
}

private val fieldShape = RoundedCornerShape(24.dp)

@Composable
fun OutlinedTextField(
  value: String, change: (String) -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true, textStyle: TextStyle = LocalTextStyle.current, label: (@Composable () -> Unit)? = null,
  placeholder: (@Composable () -> Unit)? = null, leadingIcon: (@Composable () -> Unit)? = null, trailingIcon: (@Composable () -> Unit)? = null, suffix: (@Composable () -> Unit)? = null,
  supportingText: (@Composable () -> Unit)? = null, isError: Boolean = false, keyboardOptions: KeyboardOptions = KeyboardOptions.Default,
  keyboardActions: KeyboardActions = KeyboardActions.Default, singleLine: Boolean = false, maxLines: Int = if (singleLine) 1 else Int.MAX_VALUE, minLines: Int = 1,
  shape: Shape = OutlinedTextFieldDefaults.shape,
) {
  if (isMaterial) {
    return MaterialOutlinedTextField(
      value, change, modifier, enabled, textStyle = textStyle, label = label?.let { { it() } }, placeholder = placeholder, leadingIcon = leadingIcon, trailingIcon = trailingIcon, suffix = suffix, supportingText = supportingText,
      isError = isError, keyboardOptions = keyboardOptions, keyboardActions = keyboardActions, singleLine = singleLine, maxLines = maxLines, minLines = minLines, shape = shape)
  }
  val isInAlert = LocalSurroundings.current != Surroundings.Page || LocalIsInDialog.current
  androidx.compose.material3.TextField(
    value, change, modifier, enabled, textStyle = MaterialTheme.typography.bodyLarge.merge(textStyle.copy(color = Color.Unspecified, fontSize = MaterialTheme.typography.bodyLarge.fontSize)), placeholder = placeholder ?: label,
    leadingIcon = leadingIcon, trailingIcon = trailingIcon, suffix = suffix, supportingText = supportingText, isError = isError, keyboardOptions = keyboardOptions,
    keyboardActions = keyboardActions, singleLine = singleLine, maxLines = maxLines, minLines = minLines, shape = fieldShape, colors = wellColors(isInAlert))
}

@Composable
fun OutlinedTextField(
  value: TextFieldValue, change: (TextFieldValue) -> Unit, modifier: Modifier = Modifier, label: (@Composable () -> Unit)? = null, placeholder: (@Composable () -> Unit)? = null,
  keyboardOptions: KeyboardOptions = KeyboardOptions.Default, keyboardActions: KeyboardActions = KeyboardActions.Default, singleLine: Boolean = false, shape: Shape = OutlinedTextFieldDefaults.shape,
) {
  if (isMaterial) {
    return MaterialOutlinedTextField(value, change, modifier, label = label?.let { { it() } }, placeholder = placeholder, keyboardOptions = keyboardOptions, keyboardActions = keyboardActions, singleLine = singleLine, shape = shape)
  }
  androidx.compose.material3.TextField(
    value, change, modifier, textStyle = MaterialTheme.typography.bodyLarge, placeholder = placeholder ?: label, keyboardOptions = keyboardOptions, keyboardActions = keyboardActions, singleLine = singleLine, shape = fieldShape,
    colors = wellColors(true))
}

/** A password or another secret, hidden while it's typed. What's typed is in `state`, which Android doesn't keep when it closes the app. */
@Composable
fun OutlinedSecureTextField(
  state: TextFieldState, modifier: Modifier = Modifier, enabled: Boolean = true, label: (@Composable () -> Unit)? = null, placeholder: (@Composable () -> Unit)? = null,
  trailingIcon: (@Composable () -> Unit)? = null, textObfuscationMode: TextObfuscationMode = TextObfuscationMode.RevealLastTyped,
  keyboardOptions: KeyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password), onKeyboardAction: KeyboardActionHandler? = null,
  shape: Shape = OutlinedTextFieldDefaults.shape,
) {
  if (isMaterial) {
    return MaterialOutlinedSecureTextField(
      state, modifier, enabled, label = label?.let { { it() } }, placeholder = placeholder, trailingIcon = trailingIcon, textObfuscationMode = textObfuscationMode,
      keyboardOptions = keyboardOptions, onKeyboardAction = onKeyboardAction, shape = shape)
  }
  val isInAlert = LocalSurroundings.current != Surroundings.Page || LocalIsInDialog.current
  androidx.compose.material3.SecureTextField(
    state, modifier, enabled, textStyle = MaterialTheme.typography.bodyLarge, placeholder = placeholder ?: label, trailingIcon = trailingIcon,
    textObfuscationMode = textObfuscationMode, keyboardOptions = keyboardOptions, onKeyboardAction = onKeyboardAction, shape = fieldShape, colors = wellColors(isInAlert))
}

/** Fields in a dialog lie on it like on a card. */
val LocalIsInDialog = compositionLocalOf { false }
