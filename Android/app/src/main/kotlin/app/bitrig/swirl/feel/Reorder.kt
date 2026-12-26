package app.bitrig.swirl.feel

import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.zIndex
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** Dragging rows of a lazy list into another order. The row stays in the hand while the others make room. */
class ReorderState(
  private val list: LazyListState,
  private val scope: CoroutineScope,
  private val haptics: Haptics,
  private val canMove: (key: Any) -> Boolean,
  private val move: (from: Any, over: Any) -> Unit,
  private val drop: (key: Any) -> Unit,
) {
  var held by mutableStateOf<Any?>(null)
    private set
  private var top by mutableFloatStateOf(0f)
  private val settling = Animatable(0f)
  private var falling by mutableStateOf<Any?>(null)
  private var scrolling: Job? = null

  private fun item(key: Any): LazyListItemInfo? = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }

  /** How far the row is from where the list would put it. */
  fun offset(key: Any): Float = when (key) {
    held -> top - (item(key)?.offset ?: 0)
    falling -> settling.value
    else -> 0f
  }

  fun isLifted(key: Any) = key == held

  internal fun start(key: Any) {
    top = (item(key) ?: return).offset.toFloat()
    held = key
    falling = null
    haptics.lift()
  }

  internal fun drag(by: Float) {
    val key = held ?: return
    top += by
    settle(key)
    val info = item(key) ?: return
    val view = list.layoutInfo
    val over = when {
      top < view.viewportStartOffset + info.size * 0.3f -> -(view.viewportStartOffset + info.size * 0.3f - top)
      top + info.size > view.viewportEndOffset - info.size * 1.2f -> top + info.size - (view.viewportEndOffset - info.size * 1.2f)
      else -> 0f
    }
    if (over == 0f) {
      scrolling?.cancel()
      scrolling = null
    } else if (scrolling?.isActive != true) {
      scrolling = scope.launch {
        while (isActive && held != null) {
          if (list.scrollBy(over.coerceIn(-22f, 22f)) == 0f) break
          settle(key)
          delay(8)
        }
      }
    }
  }

  /** Swaps with whatever its middle is over now. */
  private fun settle(key: Any) {
    val own = item(key) ?: return
    val middle = top + own.size / 2f
    val over = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key != key && canMove(it.key) && middle > it.offset && middle < it.offset + it.size } ?: return
    // Only once the middle has passed the other's, or two of different heights would keep swapping.
    val passed = if (over.offset > own.offset) middle > over.offset + over.size / 2f else middle < over.offset + over.size / 2f
    if (passed) {
      haptics.swap()
      move(key, over.key)
    }
  }

  internal fun end() {
    val key = held ?: return
    scrolling?.cancel()
    val from = offset(key)
    falling = key
    held = null
    scope.launch {
      settling.snapTo(from)
      settling.animateTo(0f, Springs.medium())
      if (falling == key) falling = null
    }
    haptics.land(0.7f)
    drop(key)
  }
}

@Composable
fun rememberReorderState(list: LazyListState, canMove: (Any) -> Boolean, move: (from: Any, over: Any) -> Unit, drop: (Any) -> Unit): ReorderState {
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val currentCanMove by rememberUpdatedState(canMove)
  val currentMove by rememberUpdatedState(move)
  val currentDrop by rememberUpdatedState(drop)
  return remember(list, haptics) { ReorderState(list, scope, haptics, { currentCanMove(it) }, { a, b -> currentMove(a, b) }, { currentDrop(it) }) }
}

/** The row itself. */
fun Modifier.reorderable(state: ReorderState, key: Any): Modifier =
  zIndex(if (state.offset(key) != 0f || state.isLifted(key)) 1f else 0f).graphicsLayer {
    translationY = state.offset(key)
    if (state.isLifted(key)) {
      scaleX = 1.025f
      scaleY = 1.025f
    }
  }

/** The part of the row that picks it up, as soon as it's touched. Otherwise resting on it would count as holding the row. */
fun Modifier.dragHandle(state: ReorderState, key: Any): Modifier = pointerInput(state, key) {
  awaitEachGesture {
    val down = awaitFirstDown()
    down.consume()
    state.start(key)
    try {
      drag(down.id) { change ->
        state.drag(change.positionChange().y)
        change.consume()
      }
    } finally {
      state.end()
    }
  }
}
