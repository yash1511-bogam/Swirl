package app.bitrig.swirl.feel

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VectorConverter
import androidx.compose.foundation.gestures.detectDragGestures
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
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.semantics.dismiss
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.sign
import kotlinx.coroutines.launch

/** Where something was pushed to: aside, back to the edge it came from, or not far enough. */
enum class Push { Aside, Back, Stay }

/**
 * What a finger that lets go meant.
 * @param along How far it went, and [speed] how fast, both in dp and dp per second. For the way back, both are positive.
 */
fun push(isAside: Boolean, along: Float, speed: Float, width: Float): Push = when {
  isAside -> if (abs(speed) > 400 && sign(speed) == sign(along) || abs(along) > width * 0.3f) Push.Aside else Push.Stay
  speed > 300 || along > 24 -> Push.Back
  else -> Push.Stay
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
      val tracker = VelocityTracker()
      val back = if (isFromTop) -1 else 1
      var isAside: Boolean? = null
      var far = Offset.Zero
      fun release() {
        held(false)
        val speed = tracker.calculateVelocity()
        val aside = isAside == true
        val density = density
        val along = if (aside) far.x else far.y * back
        val pace = if (aside) speed.x else speed.y * back
        val goal = when (push(aside, along / density, pace / density, size.width / density)) {
          Push.Aside -> Offset(sign(along) * (size.width + 80.dp.toPx()), 0f)
          Push.Back -> Offset(0f, back * (size.height + 120.dp.toPx()))
          Push.Stay -> Offset.Zero
        }
        val start = if (aside) Offset(speed.x, 0f) else Offset(0f, speed.y)
        scope.launch {
          if (goal != Offset.Zero) haptics.select()
          at.animateTo(goal, if (goal == Offset.Zero) Springs.medium() else Springs.heavy(), start) {
            // It's out of sight long before the spring has come to rest.
            if (goal != Offset.Zero && (value - goal).getDistance() < goal.getDistance() * 0.3f) leave()
          }
        }
      }
      detectDragGestures(
        onDragStart = {
          tracker.resetTracking()
          isAside = null
          far = Offset.Zero
          held(true)
        }, onDragEnd = ::release, onDragCancel = ::release,
      ) { change, amount ->
        change.consume()
        tracker.addPointerInputChange(change)
        val aside = isAside ?: (abs(amount.x) >= abs(amount.y)).also { isAside = it }
        far += amount
        val limit = 12.dp.toPx()
        // The other way there's nothing, which can be felt.
        val new = if (aside) Offset(far.x, 0f) else Offset(0f, if (far.y * back >= 0) far.y else rubber(far.y, 0.001f).coerceIn(-limit, limit))
        scope.launch { at.snapTo(new) }
      }
    }.semantics { dismiss { leave(); true } }) { content() }
}
