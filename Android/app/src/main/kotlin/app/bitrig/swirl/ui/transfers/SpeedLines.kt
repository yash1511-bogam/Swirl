package app.bitrig.swirl.ui.transfers

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.engine.SpeedSample
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.LocalTones
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.pow

/**
 * Both speeds over time, with the scale at its side.
 * @param steps About how many lines the scale has.
 * @param read Gets the sample under a finger, and null when it's gone.
 */
@Composable
fun SpeedLines(samples: List<SpeedSample>, steps: Int, label: String, modifier: Modifier = Modifier, chosen: SpeedSample? = null, read: ((SpeedSample?) -> Unit)? = null) {
  val status = LocalStatusColors.current
  val grid = LocalTones.current.separator
  val words = captionStyle.copy(color = MaterialTheme.colorScheme.onSurfaceVariant)
  val measurer = rememberTextMeasurer()
  val most = max(samples.maxOfOrNull { max(it.download, it.upload) } ?: 0.0, 10_000.0)
  val step = roundStep(most / steps)
  val lines = ceil(most / step).toInt()
  val names = (0..lines).map { measurer.measure(Format.compactRate(it * step), words) }
  val room = names.maxOf { it.size.width }
  val shown by rememberUpdatedState(samples)
  val tell by rememberUpdatedState(read)
  Canvas(
    modifier.fillMaxWidth().semantics { contentDescription = label }.then(if (read == null) Modifier else Modifier.pointerInput(room) {
      followFinger { at ->
        val width = size.width - room - 6.dp.toPx()
        val first = shown.firstOrNull()?.date ?: 0.0
        val last = shown.lastOrNull()?.date ?: 0.0
        tell?.invoke(at?.let { finger ->
          val date = first + (last - first) * (finger.x / width).coerceIn(0f, 1f)
          shown.minByOrNull { abs(it.date - date) }
        })
      }
    }),
  ) {
    // The names of the lines at the top and bottom reach past them.
    val edge = names[0].size.height / 2f
    val width = size.width - room - 6.dp.toPx()
    val height = size.height - edge * 2
    val top = lines * step
    fun y(rate: Double) = edge + height * (1 - (rate / top).toFloat())
    names.forEachIndexed { index, name ->
      val line = y(index * step)
      drawLine(grid, Offset(0f, line), Offset(width, line), 0.75.dp.toPx())
      drawText(name, topLeft = Offset(width + 6.dp.toPx(), line - name.size.height / 2f))
    }
    if (samples.size < 2) return@Canvas
    val first = samples.first().date
    val span = max(samples.last().date - first, 0.001)
    fun x(sample: SpeedSample) = (width * (sample.date - first) / span).toFloat()
    val stroke = Stroke(2.dp.toPx(), cap = StrokeCap.Round, join = StrokeJoin.Round)
    val download = curve(samples.map { Offset(x(it), y(it.download)) })
    val area = Path().apply {
      addPath(download)
      lineTo(width, y(0.0))
      lineTo(0f, y(0.0))
      close()
    }
    drawPath(area, Brush.verticalGradient(listOf(status.download.copy(alpha = 0.35f), status.download.copy(alpha = 0.02f)), edge, edge + height))
    drawPath(download, status.download, style = stroke)
    drawPath(curve(samples.map { Offset(x(it), y(it.upload)) }), status.upload, style = stroke)
    if (chosen != null) {
      val at = x(chosen).coerceIn(0f, width)
      drawLine(words.color.copy(alpha = 0.3f), Offset(at, edge), Offset(at, edge + height), 1.dp.toPx())
      drawCircle(status.download, 4.5.dp.toPx(), Offset(at, y(chosen.download)))
      drawCircle(status.upload, 4.5.dp.toPx(), Offset(at, y(chosen.upload)))
    }
  }
}

/** 1, 2 or 5 with as many zeros as it takes. */
private fun roundStep(least: Double): Double {
  val power = 10.0.pow(floor(log10(least)))
  return power * when {
    least <= power -> 1
    least <= power * 2 -> 2
    least <= power * 5 -> 5
    else -> 10
  }
}

/** A smooth line through all of these that never goes past any of them: the monotone cubic of Fritsch and Carlson. */
private fun curve(points: List<Offset>) = Path().apply {
  moveTo(points[0].x, points[0].y)
  val slopes = List(points.size - 1) { i -> (points[i + 1].y - points[i].y) / (points[i + 1].x - points[i].x).coerceAtLeast(0.001f) }
  val leans = FloatArray(points.size) { i ->
    if (i == 0) slopes.first() else if (i == points.lastIndex) slopes.last() else if (slopes[i - 1] * slopes[i] <= 0) 0f else (slopes[i - 1] + slopes[i]) / 2
  }
  slopes.forEachIndexed { i, slope ->
    if (slope == 0f) {
      leans[i] = 0f
      leans[i + 1] = 0f
    } else {
      val steep = hypot(leans[i] / slope, leans[i + 1] / slope)
      if (steep > 3) {
        leans[i] *= 3 / steep
        leans[i + 1] *= 3 / steep
      }
    }
  }
  for (i in slopes.indices) {
    val third = (points[i + 1].x - points[i].x) / 3
    cubicTo(points[i].x + third, points[i].y + leans[i] * third, points[i + 1].x - third, points[i + 1].y - leans[i + 1] * third, points[i + 1].x, points[i + 1].y)
  }
}

/** Follows a finger that rests or moves sideways. One that goes up or down still scrolls the page. */
internal suspend fun PointerInputScope.followFinger(read: (Offset?) -> Unit) = awaitEachGesture {
  val down = awaitFirstDown()
  var isLeaving = false
  var at = down.position
  withTimeoutOrNull(120) {
    while (!isLeaving) {
      val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id }
      if (change == null || !change.pressed || change.isConsumed) {
        isLeaving = true
        break
      }
      at = change.position
      val way = at - down.position
      if (abs(way.y) > viewConfiguration.touchSlop && abs(way.y) > abs(way.x)) isLeaving = true
      else if (abs(way.x) > viewConfiguration.touchSlop) {
        change.consume()
        break
      }
    }
  }
  if (isLeaving) return@awaitEachGesture
  try {
    read(at)
    while (true) {
      val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id }?.takeIf { it.pressed } ?: break
      read(change.position)
      change.consume()
    }
  } finally {
    read(null)
  }
}
