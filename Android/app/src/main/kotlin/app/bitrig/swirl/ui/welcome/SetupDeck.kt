package app.bitrig.swirl.ui.welcome

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.times
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.between
import app.bitrig.swirl.ui.theme.table
import kotlin.math.absoluteValue
import kotlin.math.roundToInt
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/** One thing to choose before the app is used for the first time. */
class SetupCard(val icon: Int, val tint: Color, val title: String, val detail: String, val isDone: Boolean = false, val control: @Composable ColumnScope.() -> Unit)

/** The first choices, one card at a time, as on the iPhone. On an open foldable the greeting has one side of the fold, and they have the other. */
@Composable
fun SetupDeck(cards: List<SetupCard>, isShown: Boolean, arrowPlaced: (Rect) -> Unit, finish: () -> Unit) {
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val pager = rememberPagerState { cards.size }
  // The button moves them too, and that isn't felt.
  LaunchedEffect(pager) {
    var isTouched = false
    launch { pager.interactionSource.interactions.collect { isTouched = true } }
    snapshotFlow { pager.currentPage }.drop(1).collect { if (isTouched && pager.isScrollInProgress) haptics.select() }
  }
  val greeting = @Composable {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
      LayeredArrow(84.dp, Modifier.onGloballyPositioned { arrowPlaced(it.boundsInRoot()) }.graphicsLayer { alpha = if (isShown) 1f else 0f })
      Text(stringResource(R.string.welcome), Modifier.padding(top = 16.dp).semantics { heading() }, style = MaterialTheme.typography.headlineMedium, textAlign = TextAlign.Center)
      Text(
        stringResource(R.string.setup_detail), Modifier.widthIn(max = 420.dp).padding(horizontal = 36.dp).padding(top = 4.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
        style = MaterialTheme.typography.bodyMedium)
    }
  }
  val folds = LocalFolds.current
  val fold = folds.table ?: folds.between(0.dp)
  val insets = WindowInsets.safeDrawing
  Box(Modifier.fillMaxSize().background(canvas)) {
    if (fold != null) Box(
      if (fold.isUpright) Modifier.fillMaxHeight().width(fold.start).windowInsetsPadding(insets.only(WindowInsetsSides.Vertical + WindowInsetsSides.Start))
      else Modifier.fillMaxWidth().height(fold.start).windowInsetsPadding(insets.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Top)), Alignment.Center,
    ) { greeting() }
    BoxWithConstraints(
      when {
        fold == null -> Modifier.fillMaxSize().windowInsetsPadding(insets)
        fold.isUpright -> Modifier.fillMaxSize().padding(start = fold.end).windowInsetsPadding(insets.only(WindowInsetsSides.Vertical + WindowInsetsSides.End))
        else -> Modifier.fillMaxSize().padding(top = fold.end).windowInsetsPadding(insets.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom))
      }
    ) {
      // The cards need the room more than the words above them do.
      val isShort = maxHeight < 600.dp || hasLargeText
      // Half of a foldable, or the small outside of a flip phone.
      val isLow = maxHeight < 480.dp
      val isTiny = maxHeight < 360.dp
      val side = ((maxWidth - 420.dp) / 2).coerceAtLeast(28.dp)
      Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
        if (fold != null) Unit
        else if (!isShort) Box(Modifier.padding(top = 20.dp)) { greeting() }
        else LaunchedEffect(Unit) { arrowPlaced(Rect.Zero) }
        HorizontalPager(pager, Modifier.weight(1f).fillMaxWidth(), contentPadding = PaddingValues(horizontal = side), pageSpacing = 12.dp, beyondViewportPageCount = 1) { page ->
          Box(Modifier.fillMaxSize().graphicsLayer {
            val away = (pager.currentPage - page + pager.currentPageOffsetFraction)
            val far = away.absoluteValue.coerceAtMost(1f)
            transformOrigin = TransformOrigin(0.5f, 1f)
            scaleX = 1 - far * 0.08f
            scaleY = scaleX
            rotationZ = -away.coerceIn(-1f, 1f) * 4
            alpha = 1 - far * 0.35f
          }, Alignment.Center) { DeckCard(cards[page], isLow) }
        }
        Row(Modifier.padding(bottom = if (isLow) 12.dp else 16.dp).clearAndSetSemantics {}, Arrangement.spacedBy(8.dp)) {
          cards.indices.forEach { index ->
            val isHere = index == pager.currentPage
            val width by animateDpAsState(if (isHere) 24.dp else 8.dp, Springs.light(), label = "dot")
            val color by animateColorAsState(if (isHere) MaterialTheme.colorScheme.primary else LocalTones.current.off, label = "dot")
            Box(Modifier.size(width, 8.dp).background(color, CircleShape))
          }
        }
        val isLast = pager.currentPage == cards.lastIndex
        Button(
          {
            if (isLast) finish() else scope.launch { pager.animateScrollToPage(pager.currentPage + 1, animationSpec = Springs.heavy()) }
          }, Modifier.widthIn(max = 520.dp).fillMaxWidth().padding(horizontal = 16.dp).heightIn(min = 58.dp)) { Text(stringResource(if (isLast) R.string.start_using else R.string.continue_button)) }
        if (isTiny) Spacer(Modifier.height(12.dp))
        else Text(stringResource(R.string.no_analytics), Modifier.padding(top = 12.dp, bottom = 12.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelMedium)
      }
    }
  }
}

/** @param isLow Puts the picture beside the words, where there isn't much height. */
@Composable
private fun DeckCard(card: SetupCard, isLow: Boolean) {
  val picture = @Composable { size: Dp ->
    val shape = RoundedCornerShape(size * 0.3f)
    Box(
      Modifier.size(size).dropShadow(shape, Shadow(radius = 16.dp, color = card.tint, alpha = 0.35f, offset = DpOffset(0.dp, 8.dp)))
        .background(Brush.verticalGradient(listOf(lerp(card.tint, Color.White, 0.18f), card.tint)), shape),
      Alignment.Center) { Icon(painterResource(card.icon), null, Modifier.size(size * 0.55f), Color.White) }
  }
  Column(
    Modifier.padding(vertical = if (isLow) 12.dp else 24.dp).fillMaxWidth().paper(RoundedCornerShape(34.dp)).verticalScroll(rememberScrollState()).padding(if (isLow) 20.dp else 24.dp),
    Arrangement.spacedBy(if (isLow) 8.dp else 16.dp), Alignment.CenterHorizontally,
  ) {
    val quiet = MaterialTheme.colorScheme.onSurfaceVariant
    if (isLow) Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      picture(56.dp)
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(card.title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold))
        Text(card.detail, color = quiet, style = MaterialTheme.typography.bodyMedium)
      }
    } else {
      picture(80.dp)
      Text(card.title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall, textAlign = TextAlign.Center)
      Text(card.detail, color = quiet, style = MaterialTheme.typography.bodyLarge, textAlign = TextAlign.Center)
    }
    if (card.isDone) {
      Row(Modifier.padding(top = 8.dp).heightIn(min = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        val color = LocalStatusColors.current.upload
        Icon(painterResource(R.drawable.ic_check_circle), null, Modifier.size(22.dp), color)
        Text(stringResource(R.string.allowed), color = color, style = MaterialTheme.typography.titleMedium)
      }
    } else Column(Modifier.padding(top = 8.dp).fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally, card.control)
  }
}

/** A knob on a track with notches, only there to be felt. */
@Composable
fun HapticTrack(isOn: Boolean) {
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val notches = 9
  val at = remember { Animatable(0.5f) }
  var notch by remember { mutableIntStateOf(4) }
  var isHeld by remember { mutableStateOf(false) }
  val lift by animateDpAsState(if (isHeld) 10.dp else 4.dp, Springs.light(), label = "lift")
  val dot = MaterialTheme.colorScheme.onSurface
  BoxWithConstraints(Modifier.fillMaxWidth().height(48.dp).graphicsLayer { alpha = if (isOn) 1f else 0.5f }.clearAndSetSemantics {}) {
    val room = maxWidth - 48.dp
    val roomPixels = with(LocalDensity.current) { room.toPx() }
    Spacer(Modifier.fillMaxSize().clip(CircleShape).background(LocalTones.current.well).drawBehind {
      repeat(notches) { if (it != notch) drawCircle(dot.copy(alpha = 0.18f), 2.5.dp.toPx(), Offset(24.dp.toPx() + roomPixels * it / (notches - 1), size.height / 2)) }
    })
    Box(
      Modifier.offset { IntOffset((at.value * roomPixels).roundToInt(), 0) }.width(48.dp).height(48.dp).graphicsLayer {
        scaleX = 1 + lift.toPx() / 10.dp.toPx() * 0.08f
        scaleY = scaleX
      }.floats(CircleShape, Color.White, isHeld).pointerInput(roomPixels) {
        var from = 0f
        fun rest() {
          isHeld = false
          haptics.land(0.6f)
          scope.launch { at.animateTo(notch / (notches - 1f), Springs.light()) }
        }
        detectHorizontalDragGestures(
          { from = at.value * roomPixels; isHeld = true; haptics.lift() }, ::rest, ::rest,
        ) { change, distance ->
          change.consume()
          from += distance
          val half = roomPixels / 2
          val place = (half + rubber(from - half, half)) / roomPixels
          scope.launch { at.snapTo(place) }
          val new = (place * (notches - 1)).roundToInt().coerceIn(0, notches - 1)
          if (new != notch) {
            notch = new
            haptics.step()
          }
        }
      }, Alignment.Center) { LayeredArrow(28.dp) }
  }
}
