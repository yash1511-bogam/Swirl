package app.bitrig.swirl.feel

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import kotlin.math.abs

/** What's under a row on one side, and what letting go there does. */
class SwipeOption(val icon: Int, val color: Color, val onColor: Color, val perform: () -> Unit)

/**
 * A row that can be pulled sideways. It follows the finger one to one, clicks when letting go would do
 * something, clicks back when it wouldn't any more, and resists past that.
 */
@Composable
fun SwipeRow(right: SwipeOption?, left: SwipeOption?, shape: Shape, modifier: Modifier = Modifier, isEnabled: Boolean = true, content: @Composable () -> Unit) {
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val threshold = with(LocalDensity.current) { 88.dp.toPx() }
  val offset = remember { Animatable(0f) }
  var pulled by remember { mutableFloatStateOf(0f) }
  var isArmed by remember { mutableStateOf(false) }

  fun option() = if (offset.value > 0) right else left

  val drag = rememberDraggableState { delta ->
    pulled += delta
    // Without anything on that side, it only gives a little.
    val shown = if ((if (pulled > 0) right else left) == null) rubber(pulled, 1f, 0.12f).coerceIn(-threshold / 4, threshold / 4) else rubber(pulled, threshold)
    scope.launch { offset.snapTo(shown) }
    val arms = abs(pulled) >= threshold && (if (pulled > 0) right else left) != null
    if (arms != isArmed) {
      isArmed = arms
      if (arms) haptics.armed() else haptics.disarmed()
    }
  }

  Box(modifier.fillMaxWidth()) {
    val shown = option()
    if (shown != null && offset.value != 0f) {
      val pop by animateFloatAsState(if (isArmed) 1f else 0.72f, Springs.light(), label = "armed")
      Box(
        Modifier
          .matchParentSize()
          .clip(shape)
          .background(shown.color.copy(alpha = mix(0.45f, 1f, part(pop, 0.72f, 1f)))),
      ) {
        Icon(
          painterResource(shown.icon), null, tint = shown.onColor,
          modifier = Modifier
            .align(if (offset.value > 0) Alignment.CenterStart else Alignment.CenterEnd)
            .fillMaxHeight()
            .padding(horizontal = 30.dp)
            .size(26.dp)
            .graphicsLayer {
              val near = part(abs(offset.value), 0f, threshold)
              alpha = near
              scaleX = pop * mix(0.6f, 1.25f, near)
              scaleY = scaleX
              translationX = (1 - near) * -30f * if (offset.value > 0) 1 else -1
            })
      }
    }
    Box(
      Modifier
        .graphicsLayer { translationX = offset.value }
        .draggable(
          drag, Orientation.Horizontal, enabled = isEnabled && (right != null || left != null),
          onDragStarted = { pulled = offset.value },
          onDragStopped = { velocity ->
            val chosen = if (isArmed) option() else null
            isArmed = false
            if (chosen != null) chosen.perform()
            scope.launch { offset.animateTo(0f, Springs.medium(), velocity) }
            pulled = 0f
          }),
    ) { content() }
  }
}
