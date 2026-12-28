package app.bitrig.swirl.ui.welcome

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.spring
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.ui.theme.LocalIsDark
import kotlin.math.roundToInt
import kotlinx.coroutines.launch

/** Which card lies on top, and how far it has been moved aside: 1.3 is a third of the way from the second card to the third. */
@Stable
class StackState(first: Int, val count: Int) {
  internal val at = Animatable(first.toFloat())
  val position get() = at.value
  val top by derivedStateOf { at.value.roundToInt().coerceIn(0, count - 1) }

  /** Throws the top card aside, or takes the last one back. It arrives with a little of its own weight. */
  suspend fun show(index: Int, isReduced: Boolean, velocity: Float = 0f) {
    val goal = index.coerceIn(0, count - 1).toFloat()
    if (isReduced) at.snapTo(goal) else at.animateTo(goal, spring(0.84f, 210f), velocity)
  }
}

@Composable
fun rememberStack(count: Int): StackState {
  var saved by rememberSaveable { mutableFloatStateOf(0f) }
  return remember(count) { StackState(saved.roundToInt().coerceIn(0, count - 1), count) }.also { saved = it.top.toFloat() }
}

/** How much of the cards below looks out above the one on top. */
private val step = 13.dp
private const val SHOWN = 3
val stackRoom = step * (SHOWN - 1)

/**
 * Real cards on top of each other. The one on top follows the finger, leans the way it's pulled and is thrown aside, while the ones below come up.
 * @param card Its content. What it's given is how far the card is from lying on top: up to 1 while it goes, and below 0 while it waits.
 */
@Composable
fun CardStack(state: StackState, width: Dp, height: Dp, radius: Dp, modifier: Modifier = Modifier, next: String, previous: String, card: @Composable (Int, () -> Float) -> Unit) {
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val isReduced = LocalReduceMotion.current
  val isMirrored = LocalLayoutDirection.current == LayoutDirection.Rtl
  val isDark = LocalIsDark.current
  // A card that's held near its lower edge leans the other way.
  var grip by remember { mutableFloatStateOf(1f) }
  BoxWithConstraints(modifier, Alignment.BottomCenter) {
    // Far enough that nothing of it can be seen any more, also while it leans.
    val away = (maxWidth + width) / 2 + 48.dp
    val distance = with(LocalDensity.current) { away.toPx() }
    var raw by remember { mutableFloatStateOf(0f) }
    var start by remember { mutableFloatStateOf(0f) }
    val shape = RoundedCornerShape(radius)
    Box(
      Modifier.fillMaxSize().pointerInput(Unit) {
        awaitEachGesture { grip = if (awaitFirstDown(false, PointerEventPass.Initial).position.y > size.height * 0.6f) -1f else 1f }
      }.draggable(
        rememberDraggableState { pixels ->
          raw += (if (isMirrored) pixels else -pixels) / distance
          // At either end there's nothing more to see, which can be felt.
          val new = if (raw < 0) rubber(raw, 0.001f, 0.35f) else if (raw > state.count - 1) state.count - 1 + rubber(raw - state.count + 1, 0.001f, 0.35f) else raw
          val old = state.top
          scope.launch { state.at.snapTo(new) }
          if (new.roundToInt().coerceIn(0, state.count - 1) != old) haptics.select()
        },
        Orientation.Horizontal,
        onDragStarted = {
          raw = state.position
          start = raw.roundToInt().toFloat()
        },
        onDragStopped = { velocity ->
          val speed = (if (isMirrored) velocity else -velocity) / distance
          val moved = state.position - start
          // A short push is enough, and one push is never more than one card.
          val goal = start + when {
            speed > 0.55f -> 1
            speed < -0.55f -> -1
            moved > 0.22f -> 1
            moved < -0.22f -> -1
            else -> 0
          }
          val index = goal.toInt().coerceIn(0, state.count - 1)
          scope.launch {
            launch { state.show(index, isReduced, speed) }
            if (index != start.toInt()) haptics.land(0.55f)
          }
        }).semantics {
        customActions = listOf(
          CustomAccessibilityAction(next) { scope.launch { state.show(state.top + 1, isReduced) }; true }, CustomAccessibilityAction(previous) { scope.launch { state.show(state.top - 1, isReduced) }; true })
      },
      Alignment.BottomCenter,
    ) {
      // From the lowest one up. Only those that can be seen are there at all.
      val first by remember(state) { derivedStateOf { (state.position - 0.999f).toInt().coerceAtLeast(0) } }
      for (index in (first + SHOWN + 1).coerceAtMost(state.count - 1) downTo first) key(index) {
        fun gone() = state.position - index
        Box(
          Modifier.size(width, height).graphicsLayer {
            val gone = gone()
            if (gone > 0) {
              // On its way out: along with the finger, leaning, and a little up from the pile.
              translationX = (if (isMirrored) 1 else -1) * gone * distance
              rotationZ = (if (isMirrored) 1 else -1) * grip * gone * 11f
              translationY = -gone * (1 - gone).coerceAtLeast(0f) * 26.dp.toPx()
              transformOrigin = TransformOrigin.Center
            } else {
              val depth = -gone
              transformOrigin = TransformOrigin(0.5f, 0f)
              scaleX = 1 - depth * 0.055f
              scaleY = scaleX
              translationY = -depth.coerceAtMost(SHOWN - 1f) * step.toPx()
              // The last one appears from behind the others.
              alpha = (SHOWN - depth).coerceIn(0f, 1f)
            }
          }.then(if (index == state.top) Modifier else Modifier.clearAndSetSemantics {}),
        ) {
          // The one on top throws the shadow. Those below lie close to each other, and all of theirs together would be a haze.
          Box(Modifier.fillMaxSize().graphicsLayer {
            alpha = (1 + gone() * 0.7f).coerceIn(0.2f, 1f)
            // Drawn directly: a picture of it in between would end at the card's edge, and the shadow with it.
            compositingStrategy = CompositingStrategy.ModulateAlpha
          }.dropShadow(shape, Shadow(radius = 22.dp, color = Color.Black, alpha = if (isDark) 0.4f else 0.12f, offset = DpOffset(0.dp, 7.dp))))
          card(index, ::gone)
          // Less light reaches those below. It's a layer of its own, so that the card isn't drawn again while it moves.
          Box(Modifier.fillMaxSize().graphicsLayer { alpha = (-gone()).coerceIn(0f, SHOWN.toFloat()) * (if (isDark) 0.17f else 0.05f) }.background(Color.Black, shape))
        }
      }
    }
  }
}
