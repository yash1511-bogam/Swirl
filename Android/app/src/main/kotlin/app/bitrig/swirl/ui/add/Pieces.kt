package app.bitrig.swirl.ui.add

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.text.input.KeyboardActionHandler
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.setTextAndPlaceCursorAtEnd
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberTopAppBarState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.HeaderButtons
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row as SwirlRow
import app.bitrig.swirl.ui.parts.accentFill
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalTones

// What Video & Audio, Cloud, Feeds and the sheets for adding share in Swirl's own look, with the sizes from iOS/App. With Material You
// none of it shows.

/** The iPhone's caption is lighter than Material's label, and its digits don't jump. */
internal val captionStyle: TextStyle
  @Composable @ReadOnlyComposable get() = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.Normal, fontFeatureSettings = "tnum")

// Pages

/** A section that uses all the width there is, as on an iPad. `PageFrame` keeps to one that's good for reading. */
@Composable
internal fun WidePage(title: String, actions: @Composable RowScope.() -> Unit = {}, content: @Composable (PaddingValues) -> Unit) {
  val scroll = TopAppBarDefaults.pinnedScrollBehavior(rememberTopAppBarState())
  val style = MaterialTheme.typography.headlineLargeEmphasized
  val height = with(LocalDensity.current) { style.lineHeight.toDp() + 12.dp }.coerceAtLeast(60.dp)
  Scaffold(
    Modifier.nestedScroll(scroll.nestedScrollConnection),
    topBar = {
      TopAppBar(
        { Text(title, Modifier.semantics { heading() }, style = style, maxLines = 1, overflow = TextOverflow.Ellipsis, autoSize = TextAutoSize.StepBased(18.sp, style.fontSize, 1.sp)) },
        actions = { HeaderButtons { actions() } }, expandedHeight = height, scrollBehavior = scroll, windowInsets = WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal),
        colors = TopAppBarDefaults.topAppBarColors(containerColor = canvas, scrolledContainerColor = canvas))
    },
    containerColor = canvas, contentWindowInsets = WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom), content = content)
}

/** Around the content of a page that scrolls under what floats at its end. */
@Composable
internal fun roomAround(padding: PaddingValues, top: Dp = padding.calculateTopPadding()): PaddingValues {
  val direction = LocalLayoutDirection.current
  return PaddingValues(
    16.dp + padding.calculateStartPadding(direction), top, 16.dp + padding.calculateEndPadding(direction), 16.dp + padding.calculateBottomPadding() + LocalFloatingSpace.current)
}

/** Pulling down looks for what's new. The list makes room for the spinner instead of having it on top. */
@Composable
internal fun Refreshable(isRefreshing: Boolean, refresh: () -> Unit, modifier: Modifier = Modifier, isEnabled: Boolean = true, content: @Composable () -> Unit) {
  if (!isEnabled) return Box(modifier) { content() }
  val pull = rememberPullToRefreshState()
  val isPulled by remember(pull) { derivedStateOf { pull.distanceFraction > 0f } }
  PullToRefreshBox(
    isRefreshing, refresh, modifier, pull,
    indicator = {
      if (isPulled) Box(Modifier.align(Alignment.TopCenter).height(52.dp).graphicsLayer { alpha = pull.distanceFraction.coerceIn(0f, 1f) }, Alignment.Center) {
        CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.onSurfaceVariant) { LoadingIndicator() }
      }
    }) { Box(Modifier.graphicsLayer { translationY = pull.distanceFraction.coerceIn(0f, 1.5f) * 52.dp.toPx() }) { content() } }
}

/** The search field under a page's title. It's always there, so it doesn't take the keyboard by itself. */
@Composable
internal fun FindField(text: String, change: (String) -> Unit, hint: String, modifier: Modifier = Modifier) {
  val manager = LocalFocusManager.current
  val ink = MaterialTheme.colorScheme.onSurface
  Row(
    modifier.fillMaxWidth().heightIn(min = 44.dp).clip(CircleShape).background(ink.copy(alpha = if (LocalIsDark.current) 0.11f else 0.063f)).padding(start = 14.dp),
    Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
  ) {
    Icon(painterResource(R.drawable.ic_search), null, Modifier.size(22.dp), ink)
    PlainField(
      text, change, hint, Modifier.weight(1f).heightIn(min = 44.dp), hint, hintColor = MaterialTheme.colorScheme.onSurfaceVariant, keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
      done = { manager.clearFocus() })
    if (text.isNotEmpty()) IconButton({ change("") }, Modifier.takes(44.dp)) { Icon(painterResource(R.drawable.ic_cancel), stringResource(R.string.clear), Modifier.size(20.dp), MaterialTheme.colorScheme.onSurfaceVariant) }
    else Box(Modifier.size(6.dp))
  }
}

/** What a section is for, while there's nothing in it. */
@Composable
internal fun Introduction(@DrawableRes icon: Int, title: String, detail: String, modifier: Modifier = Modifier) {
  Column(modifier.fillMaxWidth().padding(top = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
    Icon(painterResource(icon), null, Modifier.size(60.dp), MaterialTheme.colorScheme.primary)
    Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized, textAlign = TextAlign.Center)
    Text(detail, Modifier.widthIn(max = 560.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
  }
}

/** The title above cards on a page. The ones above the groups of a form are quieter: `SectionTitle`. */
@Composable
internal fun GroupTitle(text: String, modifier: Modifier = Modifier) =
  Text(text, modifier.padding(horizontal = 4.dp).semantics { heading() }, MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.titleMedium)

/** What explains a card, below it. */
@Composable
internal fun Footer(text: String, modifier: Modifier = Modifier) =
  Text(text, modifier.fillMaxWidth().padding(horizontal = 20.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)

// Cards and what's on them

/** A card that sinks under the finger. */
@Composable
internal fun Modifier.touchCard(shape: Shape, label: String? = null, holdLabel: String? = null, hold: (() -> Unit)? = null, act: () -> Unit): Modifier {
  val interaction = remember { MutableInteractionSource() }
  return sinks(interaction).paper(shape).combinedClickable(interaction, null, onClickLabel = label, role = Role.Button, onLongClickLabel = holdLabel, onLongClick = hold, onClick = act)
}

/** The fine line between two rows. */
@Composable
internal fun Line(start: Dp = 0.dp, end: Dp = 0.dp) = Box(Modifier.padding(start = start, end = end).fillMaxWidth().height(0.75.dp).background(LocalTones.current.separator))

/** Says that something opens. */
@Composable
internal fun Chevron(modifier: Modifier = Modifier) = Icon(painterResource(R.drawable.ic_chevron_right), null, modifier.size(22.dp), MaterialTheme.colorScheme.outline)

/** What a file or folder is, on a shade of its card. */
@Composable
internal fun IconTile(@DrawableRes icon: Int, color: Color, modifier: Modifier = Modifier, back: Color = LocalTones.current.well, size: Dp = 42.dp, corner: Dp = 12.dp) =
  Box(modifier.size(size).background(back, RoundedCornerShape(corner)), Alignment.Center) { Icon(painterResource(icon), null, Modifier.size(size * 0.54f), color) }

/** Three dots side by side. Android's are above each other. */
@Composable
internal fun MoreIcon(color: Color = MaterialTheme.colorScheme.primary) = Icon(painterResource(R.drawable.ic_more), stringResource(R.string.more), Modifier.size(24.dp).rotate(90f), color)

/** Takes up less height than it needs for being touched, so that it doesn't push away what's around it. */
internal fun Modifier.takes(height: Dp) = layout { measurable, constraints ->
  val placeable = measurable.measure(constraints.copy(minHeight = 0, maxHeight = Constraints.Infinity))
  // Large words need more.
  val shown = placeable.height.coerceAtMost((height * fontScale.coerceAtLeast(1f)).roundToPx())
  layout(placeable.width, shown) { placeable.place(0, (shown - placeable.height) / 2) }
}

// Forms

/** Keeps a field and the text that it's for the same, whichever of them changes. */
@Composable
private fun rememberField(text: String, change: (String) -> Unit): TextFieldState {
  val state = remember { TextFieldState(text) }
  val changed by rememberUpdatedState(change)
  /** What both had last. Comparing with it, and not with the field, never takes back what was typed a moment ago. */
  val shared = remember { mutableStateOf(text) }
  SideEffect {
    if (text != shared.value) {
      shared.value = text
      state.setTextAndPlaceCursorAtEnd(text)
    }
  }
  LaunchedEffect(state) {
    snapshotFlow { state.text.toString() }.collect { typed ->
      if (typed != shared.value) {
        shared.value = typed
        changed(typed)
      }
    }
  }
  return state
}

/**
 * Text that's typed onto a card, without a box of its own.
 * @param done What the keyboard's own button does, if it isn't the usual.
 */
@Composable
internal fun PlainField(
  text: String, change: (String) -> Unit, label: String, modifier: Modifier = Modifier, hint: String = "", isEnabled: Boolean = true, style: TextStyle = MaterialTheme.typography.bodyLarge,
  isAtEnd: Boolean = false, lines: IntRange = 1..1, hintColor: Color = MaterialTheme.colorScheme.outline, keyboardOptions: KeyboardOptions = KeyboardOptions.Default, done: (() -> Unit)? = null,
) {
  val state = rememberField(text, change)
  BasicTextField(
    state, modifier, isEnabled, textStyle = style.copy(color = MaterialTheme.colorScheme.onSurface, textAlign = if (isAtEnd) TextAlign.End else TextAlign.Start), keyboardOptions = keyboardOptions,
    onKeyboardAction = done?.let { act -> KeyboardActionHandler { act() } },
    lineLimits = if (lines.last == 1) TextFieldLineLimits.SingleLine else TextFieldLineLimits.MultiLine(lines.first, lines.last), cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
    decorator = { field -> HintBox(state.text.isEmpty(), label, hint, hintColor, style, isAtEnd, isTall = lines.first > 1, content = field) })
}

/** The hint in an empty field, and the field's name for those who can't see it. */
@Composable
internal fun HintBox(isEmpty: Boolean, label: String, hint: String, color: Color, style: TextStyle, isAtEnd: Boolean, isTall: Boolean = false, content: @Composable () -> Unit) {
  Box(contentAlignment = if (isAtEnd) Alignment.CenterEnd else if (isTall) Alignment.TopStart else Alignment.CenterStart) {
    if (label != hint) Box(Modifier.semantics { this.text = AnnotatedString(label) })
    if (isEmpty && hint.isNotEmpty()) {
      Text(hint, color = color, style = style, textAlign = if (isAtEnd) TextAlign.End else TextAlign.Start, maxLines = if (isTall) 3 else 1, overflow = TextOverflow.Ellipsis)
    }
    content()
  }
}

/** A row whose value opens a menu. The value is below its name when the words are too large for both. */
@Composable
internal fun MenuRow(
  title: String, value: @Composable RowScope.() -> Unit, modifier: Modifier = Modifier, sides: Dp = 20.dp, isEnabled: Boolean = true, color: Color = MaterialTheme.colorScheme.onSurfaceVariant,
  menu: @Composable ColumnScope.(close: () -> Unit) -> Unit,
) {
  var isOpen by remember { mutableStateOf(false) }
  val shown: @Composable RowScope.() -> Unit = {
    CompositionLocalProvider(LocalContentColor provides color) {
      value()
      Icon(painterResource(R.drawable.ic_unfold), null, Modifier.size(20.dp))
    }
  }
  Box(modifier) {
    val mayChange = isEnabled && LocalMayChange.current
    val row = Modifier.fillMaxWidth().clickable(mayChange, role = Role.DropdownList) { isOpen = true }.heightIn(min = 54.dp).alpha(if (mayChange) 1f else 0.45f).padding(horizontal = sides, vertical = 8.dp)
    if (hasLargeText) Column(row, Arrangement.spacedBy(4.dp, Alignment.CenterVertically)) {
      Text(title, style = MaterialTheme.typography.bodyLarge)
      Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically, content = shown)
    } else Row(row, Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      Text(title, style = MaterialTheme.typography.bodyLarge)
      Row(Modifier.weight(1f), Arrangement.spacedBy(6.dp, Alignment.End), Alignment.CenterVertically, shown)
    }
    Box(Modifier.align(Alignment.BottomEnd)) { DropdownMenu(isOpen, { isOpen = false }) { menu { isOpen = false } } }
  }
}

/** Something to do, as a row of a form. */
@Composable
internal fun ActRow(title: String, @DrawableRes icon: Int, act: () -> Unit) = CompositionLocalProvider(LocalContentColor provides MaterialTheme.colorScheme.primary) {
  SwirlRow(title, Modifier.clickable(role = Role.Button, onClick = act), icon = icon)
}

/** Takes what was copied. */
@Composable
internal fun PasteButton(modifier: Modifier = Modifier, act: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  Row(
    modifier.minimumInteractiveComponentSize().sinks(interaction, 0.94f).heightIn(min = 36.dp).clip(CircleShape).background(accentFill).clickable(interaction, null, role = Role.Button, onClick = act)
      .padding(horizontal = 14.dp), Arrangement.spacedBy(6.dp), Alignment.CenterVertically,
  ) {
    Icon(painterResource(R.drawable.ic_paste), null, Modifier.size(18.dp), Color.White)
    Text(stringResource(R.string.paste), color = Color.White, style = MaterialTheme.typography.bodyLarge)
  }
}

/**
 * The one thing a sheet is for, wide and at the bottom where the thumb is.
 * @param isOnCard Whether it's the last thing on a card instead.
 */
@Composable
internal fun BigButton(text: String, @DrawableRes icon: Int?, isEnabled: Boolean, detail: String?, isOnCard: Boolean, act: () -> Unit) {
  val interaction = remember { MutableInteractionSource() }
  val color = if (isEnabled || isOnCard) Color.White else MaterialTheme.colorScheme.outline
  val back = if (isOnCard) Modifier.clip(CircleShape).background(accentFill)
  else if (isEnabled) Modifier.clip(CircleShape).background(MaterialTheme.colorScheme.primary) else Modifier.floats(CircleShape).clip(CircleShape)
  Column(
    Modifier.fillMaxWidth().sinks(interaction).alpha(if (isOnCard && !isEnabled) 0.5f else 1f).heightIn(min = if (isOnCard) 54.dp else 56.dp).then(back)
      .clickable(interaction, null, isEnabled, role = Role.Button, onClick = act).padding(horizontal = 20.dp, vertical = 8.dp),
    Arrangement.spacedBy(1.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
  ) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      if (icon != null) Icon(painterResource(icon), null, Modifier.size(22.dp), color)
      Text(text, color = color, textAlign = TextAlign.Center, style = MaterialTheme.typography.titleMedium)
    }
    if (detail != null) Text(detail, color = color.copy(alpha = color.alpha * 0.85f), textAlign = TextAlign.Center, style = captionStyle)
  }
}

// Menus

/** What the next part of a menu is about. */
@Composable
internal fun MenuTitle(text: String) = Text(
  text, Modifier.padding(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 4.dp).semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)

@Composable
internal fun MenuLine() = HorizontalDivider(Modifier.padding(horizontal = 20.dp, vertical = 6.dp), 0.75.dp, LocalTones.current.separator)

/** @param tint The icon's colour, when it isn't the words'. */
@Composable
internal fun MenuItem(@DrawableRes icon: Int?, title: String, isChecked: Boolean = false, isDangerous: Boolean = false, isEnabled: Boolean = true, tint: Color? = null, act: () -> Unit) {
  val color = if (isDangerous) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface
  DropdownMenuItem(
    { Text(title, color = color) }, act, leadingIcon = icon?.let { { Icon(painterResource(it), null, tint = tint ?: color) } }, enabled = isEnabled,
    trailingIcon = if (isChecked) { { Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on), tint = MaterialTheme.colorScheme.primary) } } else null)
}
