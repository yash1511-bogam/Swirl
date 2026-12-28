package app.bitrig.swirl.feel

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VectorConverter
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChangeIgnoreConsumed
import androidx.compose.ui.semantics.dismiss
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.sign
import kotlinx.coroutines.launch

/** Where something was pushed to: aside, back to the edge it came from, or not far enough. */
enum class Push { Aside, Back, Stay }

/**
 * What a finger that lets go meant. Something that's gone in a moment anyway is easy to push away: a flick, or a centimetre at any speed.
 * @param along How far it went, and [speed] how fast, both in dp and dp per second. For the way back, both are positive.
 */
fun push(isAside: Boolean, along: Float, speed: Float): Push {
  // Someone who turns back wants to keep it.
  val turnsBack = abs(speed) > 100 && sign(speed) != sign(along)
  return when {
    turnsBack -> Push.Stay
    isAside -> if (abs(speed) > 250 || abs(along) > 48) Push.Aside else Push.Stay
    along > 0 && (speed > 250 || along > 24) -> Push.Back
    else -> Push.Stay
  }
}

/** Where a finger was at a time in milliseconds, counted from where it touched. */
data class Trace(val time: Long, val at: Offset)

/**
 * How fast a finger was when it let go, in pixels per second: its way during the last tenth of a second. Unlike the system's own tracker, this also has an answer
 * for a flick that's over after two points, and for one whose points come late because the device is busy. One that lay still before it let go wasn't fast.
 */
fun pace(traces: List<Trace>, end: Long): Offset {
  val from = traces.lastOrNull { it.time <= end - 100 } ?: traces.firstOrNull() ?: return Offset.Zero
  return (traces.last().at - from.at) * (1000f / (end - from.time).coerceAtLeast(1))
}

/**
 * Something that's only there for a moment. It follows the finger, and a push takes it away at once: to the left, to the right, or back to where it came from.
 * @param isFromTop Which edge that is.
 * @param hold Whether a finger is on it. It shouldn't leave by itself then.
 */
@Composable
fun Pushable(isFromTop: Boolean, gone: () -> Unit, modifier: Modifier = Modifier, hold: (Boolean) -> Unit = {}, content: @Composable () -> Unit) {
  val at = remember { Animatable(Offset.Zero, Offset.VectorConverter) }
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val leave by rememberUpdatedState(gone)
  val held by rememberUpdatedState(hold)
  Box(
    modifier.graphicsLayer {
      translationX = at.value.x
      translationY = at.value.y
      alpha = 1 - (abs(at.value.x) / (size.width * 1.4f)).coerceIn(0f, 1f)
    }.pointerInput(isFromTop) {
      val back = if (isFromTop) -1 else 1
      val limit = 12.dp.toPx()
      awaitEachGesture {
        val down = awaitFirstDown(requireUnconsumed = false)
        // It moves along with the finger, so where the finger is on it says nothing. What counts is the way since the touch.
        val traces = mutableListOf(Trace(down.uptimeMillis, Offset.Zero))
        var far = Offset.Zero
        var end = down.uptimeMillis
        var isAside: Boolean? = null
        while (true) {
          val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
          // A display that's drawn late gets several points at once.
          change.historical.forEach { traces += Trace(it.uptimeMillis, far + it.position - change.previousPosition) }
          far += change.positionChangeIgnoreConsumed()
          end = change.uptimeMillis
          traces += Trace(end, far)
          if (isAside == null && far.getDistance() > viewConfiguration.touchSlop) {
            isAside = abs(far.x) >= abs(far.y)
            held(true)
          }
          if (isAside != null) {
            change.consume()
            // The other way there's nothing, which can be felt.
            val new = if (isAside) Offset(far.x, 0f) else Offset(0f, if (far.y * back >= 0) far.y else rubber(far.y, 0.001f).coerceIn(-limit, limit))
            scope.launch { at.snapTo(new) }
          }
          if (!change.pressed) break
        }
        if (isAside == null) return@awaitEachGesture
        held(false)
        val speed = pace(traces, end)
        val along = if (isAside) far.x else far.y * back
        val fast = if (isAside) speed.x else speed.y * back
        val goal = when (push(isAside, along / density, fast / density)) {
          Push.Aside -> Offset(sign(along) * (size.width + 80.dp.toPx()), 0f)
          Push.Back -> Offset(0f, back * (size.height + 120.dp.toPx()))
          Push.Stay -> Offset.Zero
        }
        val start = if (isAside) Offset(speed.x, 0f) else Offset(0f, speed.y)
        scope.launch {
          if (goal != Offset.Zero) haptics.select()
          at.animateTo(goal, if (goal == Offset.Zero) Springs.medium() else Springs.heavy(), start) {
            // It's out of sight long before the spring has come to rest.
            if (goal != Offset.Zero && (value - goal).getDistance() < goal.getDistance() * 0.3f) leave()
          }
        }
      }
    }.semantics { dismiss { leave(); true } }) { content() }
}
