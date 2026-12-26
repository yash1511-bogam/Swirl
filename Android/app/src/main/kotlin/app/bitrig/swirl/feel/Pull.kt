package app.bitrig.swirl.feel

import androidx.compose.animation.core.Animatable
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** Pulling a list down past its top. It clicks when letting go would do something. */
class PullState(private val scope: CoroutineScope, private val threshold: Float, private val haptics: Haptics, private val release: () -> Unit) : NestedScrollConnection {
  private var pulled = 0f
  private val shown = Animatable(0f)
  var isArmed by mutableStateOf(false)
    private set

  /** How far the list is down, in pixels. */
  val offset get() = shown.value
  /** 1 is where it clicks. */
  val progress get() = (shown.value / threshold).coerceAtLeast(0f)

  private fun follow(by: Float) {
    pulled = (pulled + by).coerceAtLeast(0f)
    scope.launch { shown.snapTo(rubber(pulled * 0.6f, threshold)) }
    val arms = pulled * 0.6f >= threshold
    if (arms != isArmed) {
      isArmed = arms
      if (arms) haptics.armed() else haptics.disarmed()
    }
  }

  override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
    if (pulled <= 0 || available.y >= 0 || source != NestedScrollSource.UserInput) return Offset.Zero
    val used = available.y.coerceAtLeast(-pulled)
    follow(used)
    return Offset(0f, used)
  }

  override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
    if (available.y <= 0 || source != NestedScrollSource.UserInput) return Offset.Zero
    follow(available.y)
    return Offset(0f, available.y)
  }

  override suspend fun onPreFling(available: Velocity): Velocity {
    if (pulled <= 0) return Velocity.Zero
    pulled = 0f
    if (isArmed) release()
    isArmed = false
    scope.launch { shown.animateTo(0f, Springs.medium(), available.y * 0.3f) }
    return available
  }
}

@Composable
fun rememberPullState(release: () -> Unit): PullState {
  val scope = rememberCoroutineScope()
  val threshold = with(LocalDensity.current) { 72.dp.toPx() }
  val haptics = LocalHaptics.current
  val current by rememberUpdatedState(release)
  return remember(threshold, haptics) { PullState(scope, threshold, haptics) { current() } }
}
