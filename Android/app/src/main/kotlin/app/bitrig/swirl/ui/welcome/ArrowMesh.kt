package app.bitrig.swirl.ui.welcome

import android.graphics.Canvas
import android.graphics.Paint
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.toArgb
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin

/**
 * The arrow's outline as triangles. The film has dozens of arrows in every picture, most as large as the screen, and curves of that size are
 * slow to fill for a phone. Triangles cost next to nothing. A thin border that fades out makes their edges soft.
 *
 * @param from Where the gradient begins, and how far it goes.
 */
internal class ArrowMesh(outline: Path, private val from: Float, private val tall: Float) {
  private val points = simplified(PathMeasure().run {
    setPath(outline, true)
    List(SAMPLES) { getPosition(length * it / SAMPLES) }
  })
  private val count = points.size
  private val outwards = outwards(points)
  // Used again for every arrow. The canvas copies them.
  private val places = FloatArray(count * 6)
  private val colors = IntArray(count * 6)
  private val whole = triangles(points).toMutableList().apply { addAll(ring(0)) }.toShorts()
  private val border = (ring(0) + ring(1)).toShorts()
  private val paint = Paint()
  val isReady get() = whole.isNotEmpty()

  /** Two triangles for each piece between one line around the arrow and the next. */
  private fun ring(number: Int) = (0 until count).flatMap { index ->
    val a = number * count + index
    val b = number * count + (index + 1) % count
    listOf(a, b, a + count, b, b + count, a + count)
  }

  private fun List<Int>.toShorts() = ShortArray(size) { this[it].toShort() }

  /** @param away How far out the line is, in the artwork's units. */
  private fun place(number: Int, away: Float, color: (Float) -> Int) {
    for (index in 0 until count) {
      val at = number * count + index
      val y = points[index].y
      places[at * 2] = points[index].x + outwards[index].x * away
      places[at * 2 + 1] = y + outwards[index].y * away
      colors[at] = color(y)
    }
  }

  private fun draw(canvas: Canvas, lines: Int, indices: ShortArray) =
    canvas.drawVertices(Canvas.VertexMode.TRIANGLES, count * lines * 2, places, 0, null, 0, colors, 0, indices, 0, indices.size, paint)

  /** @param pixel How large a pixel is in the artwork's units. */
  fun fill(canvas: Canvas, pixel: Float, top: Color, bottom: Color, opacity: Float) {
    val a = top.toArgb()
    val b = bottom.toArgb()
    val alpha = ((a ushr 24) * opacity).toInt().coerceIn(0, 255)
    fun color(y: Float) = mixed(a, b, ((y - from) / tall).coerceIn(0f, 1f))
    place(0, 0f) { color(it) or (alpha shl 24) }
    place(1, pixel * 1.2f) { color(it) }
    draw(canvas, 2, whole)
  }

  /**
   * The same without what a smaller arrow inside it hides. There are dozens of them as large as the screen in the tunnel, and painting all of each is more
   * than some phones can do for every picture.
   * @param middle The point that the smaller one shrinks towards.
   * @param inside How large it is, compared to this one, how it's turned, in radians, and how far it's moved up.
   */
  fun rim(canvas: Canvas, pixel: Float, top: Color, bottom: Color, opacity: Float, middle: Offset, inside: Float, turn: Float = 0f, lift: Float = 0f) {
    val a = top.toArgb()
    val b = bottom.toArgb()
    val alpha = ((a ushr 24) * opacity).toInt().coerceIn(0, 255) shl 24
    fun color(y: Float) = mixed(a, b, ((y - from) / tall).coerceIn(0f, 1f))
    val c = cos(turn) * inside
    val s = sin(turn) * inside
    for (index in 0 until count) {
      val x = points[index].x - middle.x
      val y = points[index].y - middle.y
      val down = middle.y - lift + x * s + y * c
      places[index * 2] = middle.x + x * c - y * s
      places[index * 2 + 1] = down
      colors[index] = color(down) or alpha
    }
    place(1, 0f) { color(it) or alpha }
    place(2, pixel * 1.2f) { color(it) }
    draw(canvas, 3, border)
  }

  /** A line along the inside of the edge. */
  fun line(canvas: Canvas, pixel: Float, color: Color, wide: Float) {
    val full = color.toArgb()
    val none = full and 0xFFFFFF
    place(0, -wide - pixel) { none }
    place(1, -wide) { full }
    place(2, 0f) { full }
    draw(canvas, 3, border)
  }

  companion object {
    private const val SAMPLES = 720
    /** How far a line may be from the curve it stands for, in the artwork's units. */
    private const val EXACT = 0.12f

    private fun mixed(a: Int, b: Int, part: Float): Int {
      fun channel(shift: Int): Int {
        val from = a ushr shift and 0xFF
        return (from + ((b ushr shift and 0xFF) - from) * part).toInt() shl shift
      }
      return channel(16) or channel(8) or channel(0)
    }

    private fun cross(a: Offset, b: Offset, c: Offset) = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)

    /** Twice the area, and positive if they go round clockwise with y down. */
    internal fun area(points: List<Offset>) = points.indices.sumOf { index ->
      val a = points[index]
      val b = points[(index + 1) % points.size]
      (a.x * b.y - b.x * a.y).toDouble()
    }.toFloat()

    /** Only the points that are needed: many in a curve, and none along a straight line. */
    internal fun simplified(all: List<Offset>, exact: Float = EXACT): List<Offset> {
      val kept = mutableListOf(all.first())
      var start = 0
      var end = 2
      while (end <= all.size) {
        val a = all[start]
        val b = all[end % all.size]
        val length = hypot(b.x - a.x, b.y - a.y).coerceAtLeast(0.001f)
        if ((start + 1 until end).any { abs(cross(a, b, all[it])) / length > exact }) {
          start = end - 1
          kept += all[start]
          end = start + 2
        } else end++
      }
      return kept
    }

    private fun outwards(points: List<Offset>): List<Offset> {
      val side = if (area(points) > 0) 1 else -1
      return points.indices.map { index ->
        val a = points[(index + points.size - 1) % points.size]
        val b = points[(index + 1) % points.size]
        val length = hypot(b.x - a.x, b.y - a.y).coerceAtLeast(0.001f)
        Offset((b.y - a.y) / length * side, -(b.x - a.x) / length * side)
      }
    }

    /** Cuts off one corner after the other, as long as nothing else is in it. */
    internal fun triangles(points: List<Offset>): List<Int> {
      val left = points.indices.toMutableList().apply { if (area(points) < 0) reverse() }
      val found = mutableListOf<Int>()
      var tries = 0
      var at = 0
      while (left.size > 3 && tries < left.size) {
        val i = left[(at + left.size - 1) % left.size]
        val j = left[at % left.size]
        val k = left[(at + 1) % left.size]
        val (a, b, c) = Triple(points[i], points[j], points[k])
        val isCorner = cross(a, b, c) > 0 && left.none { it != i && it != j && it != k && cross(a, b, points[it]) >= 0 && cross(b, c, points[it]) >= 0 && cross(c, a, points[it]) >= 0 }
        if (isCorner) {
          found += listOf(i, j, k)
          left.removeAt(at % left.size)
          tries = 0
        } else {
          at++
          tries++
        }
        at %= left.size
      }
      if (left.size == 3) found += left
      return found
    }
  }
}
