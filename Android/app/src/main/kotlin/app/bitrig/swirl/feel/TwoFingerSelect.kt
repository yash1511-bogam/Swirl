package app.bitrig.swirl.feel

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput

/**
 * Two fingers moved over a list select everything from where they started to where they are, as in Files.
 * @param change Gets the keys that are selected now, on top of those selected before.
 */
fun Modifier.selectsWithTwoFingers(list: LazyListState, haptics: Haptics, start: () -> Unit, change: (List<Any>) -> Unit): Modifier =
  pointerInput(list) {
    fun index(y: Float): Int? {
      val at = y + list.layoutInfo.viewportStartOffset
      return list.layoutInfo.visibleItemsInfo.firstOrNull { at >= it.offset && at < it.offset + it.size }?.index
    }
    awaitEachGesture {
      awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
      var first: Int? = null
      var last: Int? = null
      while (true) {
        val event = awaitPointerEvent(PointerEventPass.Initial)
        val fingers = event.changes.filter { it.pressed }
        if (fingers.isEmpty()) break
        if (first == null && fingers.size < 2) continue
        val at = index(fingers.map { it.position.y }.average().toFloat())
        if (at != null) {
          if (first == null) {
            first = at
            haptics.lift()
            start()
          }
          if (at != last) {
            if (last != null) haptics.swap()
            last = at
            val range = minOf(first, at)..maxOf(first, at)
            // Keys of rows that scrolled away are unknown, but two fingers don't scroll.
            change(list.layoutInfo.visibleItemsInfo.filter { it.index in range }.map { it.key })
          }
        }
        event.changes.forEach { it.consume() }
      }
    }
  }
