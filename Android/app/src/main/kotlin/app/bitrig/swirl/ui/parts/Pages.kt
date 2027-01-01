package app.bitrig.swirl.ui.parts

import androidx.annotation.DrawableRes
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.exclude
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyItemScope
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.material3.rememberTopAppBarState
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.composed
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.isTinyWindow
import kotlinx.coroutines.flow.drop

/** Room that lists leave at their end for what floats over them. */
val LocalFloatingSpace = compositionLocalOf { 0.dp }

/** Text and rows never get wider than this, so they stay easy to read on a tablet. */
val readableWidth = 720.dp

/** How far that leaves a page's content from its sides, for what runs across the whole page. */
val LocalPageSide = compositionLocalOf { 0.dp }

/** Whether words need so much room that what's beside each other should go below each other. */
val hasLargeText: Boolean @Composable get() = LocalDensity.current.fontScale > 1.35f

/**
 * A page with its title beside its buttons, so that nothing above the content is empty.
 * @param isWide Whether it uses all the width there is, as the sections do.
 */
@Composable
fun PageFrame(title: String, subtitle: String? = null, back: (() -> Unit)? = null, actions: @Composable RowScope.() -> Unit = {}, isWide: Boolean = false, content: @Composable (PaddingValues) -> Unit) {
  val scroll = TopAppBarDefaults.pinnedScrollBehavior(rememberTopAppBarState())
  val isMaterial = isMaterial
  // The iPhone has the title of a page that was opened in the middle, between its round buttons.
  val isInMiddle = !isMaterial && back != null
  val titleStyle = if (back == null) MaterialTheme.typography.headlineLargeEmphasized else MaterialTheme.typography.titleLargeEmphasized
  val subtitleStyle = MaterialTheme.typography.bodyMedium
  var lines by remember(subtitle) { mutableIntStateOf(1) }
  // As tall as the words are at the person's text size.
  val height = with(LocalDensity.current) { titleStyle.lineHeight.toDp() + (if (subtitle != null) subtitleStyle.lineHeight.toDp() * lines else 0.dp) + 12.dp }.coerceAtLeast(60.dp)
  BoxWithConstraints(Modifier.background(canvas)) {
    // The title begins where the content does.
    val side = if (isWide) 0.dp else ((maxWidth - readableWidth - 32.dp) / 2).coerceAtLeast(0.dp)
    Scaffold(
      Modifier.nestedScroll(scroll.nestedScrollConnection),
      topBar = {
        if (isInMiddle) MiddleTitle(title, subtitle, back, actions, Modifier.padding(horizontal = side))
        else TopAppBar(
          {
            Column {
              Text(title, Modifier.semantics { heading() }, style = titleStyle, maxLines = 1, overflow = TextOverflow.Ellipsis, autoSize = TextAutoSize.StepBased(18.sp, titleStyle.fontSize, 1.sp))
              if (subtitle != null) Text(subtitle, color = MaterialTheme.colorScheme.onSurfaceVariant, style = subtitleStyle, maxLines = if (hasLargeText) 4 else 2, overflow = TextOverflow.Ellipsis, onTextLayout = { lines = it.lineCount })
            }
          },
          navigationIcon = { if (back != null) IconButton(back) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) } },
          actions = { HeaderButtons { actions() } }, expandedHeight = height, scrollBehavior = scroll, windowInsets = WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal),
          modifier = Modifier.padding(horizontal = side), colors = TopAppBarDefaults.topAppBarColors(containerColor = canvas, scrolledContainerColor = canvas))
      },
      containerColor = canvas, contentWindowInsets = WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)) { padding -> CompositionLocalProvider(LocalPageSide provides side) { content(padding) } }
  }
}

@Composable
private fun MiddleTitle(title: String, subtitle: String?, back: (() -> Unit)?, actions: @Composable RowScope.() -> Unit, modifier: Modifier) {
  // The title keeps clear of the buttons on both sides, however many there are, so that it stays in the middle.
  var side by remember { mutableIntStateOf(0) }
  Box(modifier.background(canvas).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal)).fillMaxWidth().heightIn(min = 60.dp).padding(horizontal = 14.dp)) {
    Column(Modifier.align(Alignment.Center).padding(horizontal = with(LocalDensity.current) { side.toDp() }.coerceAtLeast(56.dp) + 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
      Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLargeEmphasized, maxLines = if (hasLargeText) 2 else 1, overflow = TextOverflow.Ellipsis, textAlign = TextAlign.Center)
      if (subtitle != null) Text(subtitle, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
    HeaderButtons {
      if (back != null) Box(Modifier.align(Alignment.CenterStart)) { ActionIcon(R.drawable.ic_chevron_left, stringResource(R.string.back), act = back) }
      Row(Modifier.align(Alignment.CenterEnd).onSizeChanged { side = it.width }, Arrangement.spacedBy(4.dp), Alignment.CenterVertically, content = actions)
    }
  }
}

/** A page that's a list of groups. */
@Composable
fun ListPage(title: String, back: (() -> Unit)?, subtitle: String? = null, actions: @Composable RowScope.() -> Unit = {}, state: LazyListState = rememberLazyListState(), content: LazyListScope.() -> Unit) {
  PageFrame(title, subtitle, back, actions) { padding ->
    LazyColumn(
      Modifier.fillMaxSize(), state, contentPadding = padding.plus(PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 16.dp + LocalFloatingSpace.current)),
      verticalArrangement = Arrangement.spacedBy(16.dp), horizontalAlignment = Alignment.CenterHorizontally, content = content)
  }
}

fun Modifier.readable() = widthIn(max = readableWidth).fillMaxWidth()

@Composable
fun PaddingValues.plus(other: PaddingValues): PaddingValues {
  val direction = androidx.compose.ui.platform.LocalLayoutDirection.current
  return PaddingValues(
    calculateLeftPadding(direction) + other.calculateLeftPadding(direction), calculateTopPadding() + other.calculateTopPadding(),
    calculateRightPadding(direction) + other.calculateRightPadding(direction), calculateBottomPadding() + other.calculateBottomPadding())
}

/** Says that there's nothing here, and what to do about it. */
@Composable
fun Empty(title: String, detail: String, modifier: Modifier = Modifier, @DrawableRes icon: Int? = null, picture: (@Composable () -> Unit)? = null, actions: @Composable ColumnScope.() -> Unit = {}) {
  Column(modifier.padding(horizontal = 32.dp, vertical = 24.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
    if (picture != null) picture()
    else if (icon != null) {
      Box(
        if (isMaterial) Modifier.padding(bottom = 8.dp).size(88.dp).clip(MaterialShapes.Cookie9Sided.toShape()).background(MaterialTheme.colorScheme.secondaryContainer) else Modifier.padding(bottom = 4.dp).size(64.dp),
        Alignment.Center) { Icon(painterResource(icon), null, Modifier.size(if (isMaterial) 38.dp else 52.dp), if (isMaterial) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant) }
    }
    Text(title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized, textAlign = TextAlign.Center)
    if (detail.isNotEmpty()) Text(detail, Modifier.widthIn(max = 380.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = if (isMaterial) MaterialTheme.typography.bodyLarge else MaterialTheme.typography.bodyMedium)
    Column(Modifier.padding(top = 12.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally, actions)
  }
}

/**
 * Where a sheet is on a foldable that's half open: on the second page of a book, and on the lower half of a laptop, instead of over the
 * fold. The keyboard takes most of that half, so what's typed is above it, over the fold.
 */
@Composable
internal fun Modifier.sheetPlace(): Modifier {
  val fold = LocalFolds.current.firstOrNull { it.isHalfOpen } ?: return this
  if (fold.isUpright) return padding(start = fold.end)
  return composed {
    // Read in the window of the sheet, which is the one that has the keyboard.
    if (WindowInsets.ime.getBottom(LocalDensity.current) > 0) Modifier else Modifier.padding(top = fold.end + 8.dp)
  }
}

/** A sheet that comes up from the bottom, with a title and scrolling content. */
@Composable
fun Sheet(title: String?, dismiss: () -> Unit, modifier: Modifier = Modifier, spacing: Dp = 16.dp, bottom: (@Composable ColumnScope.() -> Unit)? = null, content: @Composable ColumnScope.() -> Unit) {
  val state = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded))
  val haptics = LocalHaptics.current
  // It has weight, so it's felt when it comes to rest at the top.
  LaunchedEffect(state) { snapshotFlow { state.currentValue }.drop(1).collect { if (it == SheetValue.Expanded) haptics.land(0.5f) } }
  ModalBottomSheet(
    dismiss, Modifier.sheetPlace(), sheetState = state, containerColor = canvas, dragHandle = { if (isMaterial) Handle() }, shape = if (isMaterial) BottomSheetDefaults.ExpandedShape else RoundedCornerShape(topStart = 38.dp, topEnd = 38.dp),
    // Above the keyboard, with the field that's written in and the button below it.
    contentWindowInsets = { WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Horizontal).union(WindowInsets.ime) }) {
    val end = WindowInsets.navigationBars.exclude(WindowInsets.ime).asPaddingValues().calculateBottomPadding()
    val keyboard = WindowInsets.ime
    val density = LocalDensity.current
    val isTiny = isTinyWindow
    // Outside a flip phone the keyboard leaves about two rows. They're for what's being written.
    val hasWords by remember(keyboard, density, isTiny) { derivedStateOf { !isTiny || keyboard.getBottom(density) == 0 } }
    if (!hasWords) Unit
    else if (!isMaterial) SheetTitle(title, dismiss)
    else if (title != null) {
      Text(title, Modifier.padding(horizontal = 24.dp).padding(bottom = 12.dp).semantics { heading() }, style = MaterialTheme.typography.headlineSmallEmphasized)
    }
    Column(
      modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = if (bottom == null) end + 20.dp else 12.dp),
      Arrangement.spacedBy(spacing), content = content)
    if (bottom != null && hasWords) Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(top = 8.dp, bottom = end + 12.dp), Arrangement.spacedBy(8.dp), content = bottom)
  }
}

/** What closes the sheet, with the title in the middle, as on the iPhone. */
@Composable
private fun SheetTitle(title: String?, dismiss: () -> Unit) = Box(Modifier.fillMaxWidth().heightIn(min = 76.dp).padding(horizontal = 12.dp)) {
  if (title != null) Text(
    title, Modifier.align(Alignment.Center).padding(horizontal = 60.dp).semantics { heading() }, style = MaterialTheme.typography.titleLargeEmphasized, textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis)
  Box(Modifier.align(Alignment.CenterStart)) { HeaderButtons { ActionIcon(R.drawable.ic_close, stringResource(R.string.close), act = dismiss) } }
}

/** The mark at the top of a sheet. Material's own keeps more room around it than anything on the sheet. */
@Composable
fun Handle() = Box(Modifier.padding(top = 12.dp, bottom = 16.dp).size(36.dp, 4.dp).clip(CircleShape).background(MaterialTheme.colorScheme.outlineVariant))

/** Where rows are about to be. They breathe, unless the phone is told to keep still. */
@Composable
fun Skeleton(modifier: Modifier = Modifier, rows: Int = 6) {
  val color = MaterialTheme.colorScheme.onSurface
  val glow = if (LocalReduceMotion.current) null else rememberInfiniteTransition("skeleton").animateFloat(0.05f, 0.11f, infiniteRepeatable(tween(900), RepeatMode.Reverse), "skeleton")
  Group(modifier = modifier.clearAndSetSemantics {}) {
    repeat(rows) { index ->
      row {
        Column(Modifier.padding(16.dp).graphicsLayer { alpha = (glow?.value ?: 0.08f) * 10 }, Arrangement.spacedBy(8.dp)) {
          Box(Modifier.fillMaxWidth(if (index % 2 == 0) 0.62f else 0.48f).height(14.dp).clip(CircleShape).background(color.copy(alpha = 0.1f)))
          Box(Modifier.fillMaxWidth(if (index % 3 == 0) 0.34f else 0.42f).height(10.dp).clip(CircleShape).background(color.copy(alpha = 0.07f)))
        }
      }
    }
  }
}

/** In the middle of the room that's left in a list, under what's above it. */
@Composable
fun LazyItemScope.Centered(above: Dp = 0.dp, content: @Composable () -> Unit) = Box(
  Modifier.fillParentMaxHeight().layout { measurable, constraints ->
    val height = (constraints.maxHeight - above.roundToPx()).coerceAtLeast(0)
    // Large text may need more than there is.
    val placeable = measurable.measure(constraints.copy(minHeight = height, maxHeight = Constraints.Infinity))
    layout(placeable.width, placeable.height) { placeable.place(0, 0) }
  }, Alignment.Center) { content() }
