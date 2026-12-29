package app.bitrig.swirl.ui.welcome

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.awaitHorizontalTouchSlopOrCancellation
import androidx.compose.foundation.gestures.horizontalDrag
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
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
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.input.pointer.changedToUp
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
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.feel.unless
import app.bitrig.swirl.glass.LocalLight
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.parts.Sign
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.settings.Acceptance
import app.bitrig.swirl.ui.theme.Hue
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.LocalIsDark
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import app.bitrig.swirl.ui.theme.between
import app.bitrig.swirl.ui.theme.table
import kotlin.math.absoluteValue
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.coroutines.launch

/** One thing to choose before the app is used for the first time. */
class SetupCard(val icon: Int, val hue: Hue, val title: String, val detail: String, val isDone: Boolean = false, val control: @Composable ColumnScope.() -> Unit)

/** The first choices on a pile of cards, as on the iPhone. On an open foldable the greeting has one side of the fold, and they have the other. */
@Composable
fun SetupDeck(cards: List<SetupCard>, isShown: Boolean, arrowPlaced: (Rect) -> Unit, finish: () -> Unit) {
  val scope = rememberCoroutineScope()
  val isReduced = LocalReduceMotion.current
  val stack = rememberStack(cards.size)
  // The pile comes up from below, once the arrow has arrived.
  val arrival = remember { Animatable(0f) }
  LaunchedEffect(isShown) { if (isShown) arrival.animateTo(1f, spring<Float>(0.8f, 160f).unless(isReduced)) }
  val greeting = @Composable {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
      LayeredArrow(76.dp, Modifier.onGloballyPositioned { arrowPlaced(it.boundsInRoot()) }.graphicsLayer { alpha = if (isShown) 1f else 0f })
      Text(stringResource(R.string.welcome), Modifier.padding(top = 14.dp).semantics { heading() }, style = MaterialTheme.typography.headlineMedium, textAlign = TextAlign.Center)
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
        // A card that's thrown ends at the fold, not on the other side of it.
        fold.isUpright -> Modifier.fillMaxSize().padding(start = fold.end).clipToBounds().windowInsetsPadding(insets.only(WindowInsetsSides.Vertical + WindowInsetsSides.End))
        else -> Modifier.fillMaxSize().padding(top = fold.end).windowInsetsPadding(insets.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom))
      }
    ) {
      // The cards need the room more than the words above them do.
      val isShort = maxHeight < 620.dp || hasLargeText
      // Half of a foldable, or the small outside of a flip phone.
      val isLow = maxHeight < 480.dp
      val isTiny = maxHeight < 360.dp
      val width = (maxWidth - 48.dp).coerceAtMost(400.dp)
      Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
        if (fold != null) Unit
        else if (!isShort) Box(Modifier.padding(top = 16.dp)) { greeting() }
        else LaunchedEffect(Unit) { arrowPlaced(Rect.Zero) }
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth(), Alignment.Center) {
          val margin = if (isLow) 10.dp else 22.dp
          val height = (maxHeight - stackRoom - margin * 2).coerceAtMost(520.dp)
          CardStack(
            stack, width, height, 32.dp, Modifier.fillMaxWidth().height(height + stackRoom).graphicsLayer {
              translationY = (1 - arrival.value) * 90.dp.toPx()
              alpha = arrival.value.coerceIn(0f, 1f)
            }, stringResource(R.string.next_card), stringResource(R.string.previous_card)) { index, gone -> DeckCard(cards[index], isLow, height, index == stack.top, gone) }
        }
        // The dots go along with the finger, too.
        val here = MaterialTheme.colorScheme.primary
        val elsewhere = LocalTones.current.off
        Canvas(Modifier.padding(bottom = if (isLow) 10.dp else 16.dp).size(16.dp * cards.size + 8.dp, 8.dp).clearAndSetSemantics {}) {
          val dot = 8.dp.toPx()
          var x = 0f
          cards.indices.forEach { index ->
            val near = 1 - (stack.position - index).absoluteValue.coerceAtMost(1f)
            val wide = dot * (1 + near)
            drawRoundRect(lerp(elsewhere, here, near), Offset(if (layoutDirection == LayoutDirection.Rtl) size.width - x - wide else x, 0f), Size(wide, dot), CornerRadius(dot / 2))
            x += wide + dot
          }
        }
        val isLast = stack.top == cards.lastIndex
        Button(
          { if (isLast) finish() else scope.launch { stack.show(stack.top + 1, isReduced) } },
          Modifier.widthIn(max = 520.dp).fillMaxWidth().padding(horizontal = 16.dp).heightIn(min = if (isTiny) 48.dp else 58.dp)) { Text(stringResource(if (isLast) R.string.start_using else R.string.continue_button)) }
        Acceptance(Modifier.widthIn(max = 520.dp).padding(horizontal = 24.dp, vertical = if (isTiny) 6.dp else 12.dp))
      }
    }
  }
}

/**
 * All of them are the same size, with their signs, words and buttons on the same lines, whatever they say.
 * @param isLow Puts the sign beside the words, where there isn't much height.
 * @param isTop Whether it's the one that lies on top.
 * @param gone How far it's from there: up to 1 while it goes, and below 0 while it waits.
 */
@Composable
private fun DeckCard(card: SetupCard, isLow: Boolean, height: Dp, isTop: Boolean, gone: () -> Float) {
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  // Of the cards below, only their paper can be seen. What's on them comes with them.
  Column(Modifier.fillMaxSize().paper(RoundedCornerShape(32.dp)).graphicsLayer { alpha = (1 + gone()).coerceIn(0f, 1f) }.padding(12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
    if (isLow) Row(Modifier.weight(1f).fillMaxWidth().padding(8.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      Sheets(card, 60.dp, isTop, gone, Modifier.padding(12.dp))
      Column(Modifier.weight(1f).verticalScroll(rememberScrollState()), Arrangement.spacedBy(4.dp)) {
        Text(card.title, Modifier.semantics { heading() }, style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold))
        Text(card.detail, color = quiet, style = MaterialTheme.typography.bodyMedium)
      }
    } else {
      Box(Modifier.fillMaxWidth().height(height * 0.34f).clip(RoundedCornerShape(22.dp)).background(card.hue.color.copy(alpha = 0.10f)), Alignment.Center) {
        Sheets(card, (height * 0.18f).coerceIn(56.dp, 92.dp), isTop, gone)
      }
      Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 12.dp).padding(top = 16.dp, bottom = 12.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(card.title, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall.copy(fontWeight = FontWeight.Bold), textAlign = TextAlign.Center)
        Text(card.detail, Modifier.padding(top = 6.dp), quiet, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
      }
    }
    Column(Modifier.fillMaxWidth().padding(horizontal = 8.dp).padding(bottom = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
      if (card.isDone) Row(Modifier.heightIn(min = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
        val color = LocalStatusColors.current.upload
        Icon(painterResource(R.drawable.ic_check_circle), null, Modifier.size(22.dp), color)
        Text(stringResource(R.string.allowed), color = color, style = MaterialTheme.typography.titleMedium)
      } else card.control(this)
    }
  }
}

/**
 * What a card is about, on sheets of paper that are twisted against each other, like the arrows of the icon. They fan out when the card comes to lie on
 * top, turn on as it goes, and shift against each other as the phone is tilted.
 */
@Composable
private fun Sheets(card: SetupCard, size: Dp, isTop: Boolean, gone: () -> Float, modifier: Modifier = Modifier) {
  val color = card.hue.color
  val isReduced = LocalReduceMotion.current
  val light = LocalLight.current
  val still = remember { light.value }
  val fan by animateFloatAsState(if (isTop) 1f else 0.25f, spring<Float>(0.58f, 130f).unless(isReduced), label = "fan")
  val shape = RoundedCornerShape(size * 0.3f)
  Box(modifier, Alignment.Center) {
    for (depth in 3 downTo 1) Box(
      Modifier.size(size).graphicsLayer {
        rotationZ = depth * (13f * fan + gone().coerceIn(-1f, 1f) * 18f)
        scaleX = 1 + depth * 0.06f * fan
        scaleY = scaleX
        translationX = (light.value.x - still.x) * depth * 5.dp.toPx()
        translationY = (light.value.y - still.y) * depth * 5.dp.toPx()
      }.background(color.copy(alpha = 0.34f - depth * 0.07f), shape))
    Box(
      Modifier.size(size).graphicsLayer { rotationZ = gone().coerceIn(-1f, 1f) * 6f }
        .dropShadow(shape, Shadow(radius = 14.dp, color = Color.Black, alpha = if (LocalIsDark.current) 0.35f else 0.14f, offset = DpOffset(0.dp, 5.dp)))
        .background(if (LocalIsDark.current) MaterialTheme.colorScheme.surfaceContainerHighest else Color.White, shape), Alignment.Center,
    ) { Sign(card.icon, card.hue, size = size * 0.54f) }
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
    // All of the track is for the knob, not just the knob itself: a finger beside it would push the card away that it's on.
    Box(Modifier.fillMaxSize().pointerInput(roomPixels) {
      val knob = 24.dp.toPx()
      var from = 0f
      fun move(to: Float, isAnimated: Boolean = false) {
        from = to
        val half = roomPixels / 2
        val place = (half + rubber(from - half, half)) / roomPixels
        scope.launch { if (isAnimated) at.animateTo(place, Springs.light()) else at.snapTo(place) }
        val new = (place * (notches - 1)).roundToInt().coerceIn(0, notches - 1)
        if (new != notch) {
          notch = new
          haptics.step()
        }
      }
      awaitEachGesture {
        val down = awaitFirstDown()
        val first = awaitHorizontalTouchSlopOrCancellation(down.id) { change, _ -> change.consume() }
        if (first == null) {
          // Only touched: it comes there. A finger that went up or down scrolls the page.
          val up = currentEvent.changes.firstOrNull { it.id == down.id }
          if (up != null && up.changedToUp()) {
            up.consume()
            move((up.position.x - knob).coerceIn(0f, roomPixels), isAnimated = true)
            haptics.land(0.6f)
          }
          return@awaitEachGesture
        }
        isHeld = true
        haptics.lift()
        val middle = at.value * roomPixels + knob
        // Held by the knob it keeps its place under the finger. From beside it, it comes to the finger.
        val grip = (down.position.x - middle).takeIf { abs(it) <= knob } ?: 0f
        move(first.position.x - knob - grip, isAnimated = grip == 0f)
        horizontalDrag(first.id) { change ->
          change.consume()
          move(change.position.x - knob - grip)
        }
        isHeld = false
        haptics.land(0.6f)
        scope.launch { at.animateTo(notch / (notches - 1f), Springs.light()) }
      }
    }) {
      Spacer(Modifier.fillMaxSize().clip(CircleShape).background(LocalTones.current.well).drawBehind {
        repeat(notches) { if (it != notch) drawCircle(dot.copy(alpha = 0.18f), 2.5.dp.toPx(), Offset(24.dp.toPx() + roomPixels * it / (notches - 1), size.height / 2)) }
      })
      Box(
        Modifier.offset { IntOffset((at.value * roomPixels).roundToInt(), 0) }.size(48.dp).graphicsLayer {
          scaleX = 1 + lift.toPx() / 10.dp.toPx() * 0.08f
          scaleY = scaleX
        }.floats(CircleShape, Color.White, isHeld), Alignment.Center) { LayeredArrow(28.dp) }
    }
  }
}
