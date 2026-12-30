package app.bitrig.swirl.ui.welcome

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathMeasure
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * "Welcome to Swirl" as pen strokes: the same as App/Views/Intro/Handwriting.swift.
 *
 * The small letters and the S follow the centre lines of Borel by Rosalie Wagner (SIL Open Font License),
 * leaned forward and written with a round pen; the W and the finishing strokes are drawn to match.
 */
object Handwriting {
  /**
   * The middle of the pen's line, y down, in the font's units. It's kept in short pieces: while it's written, only the last one changes, and a line that
   * changes is much more work to draw than one that stays.
   */
  class Stroke(points: List<Offset>, val start: Float, val duration: Float) {
    private class Piece(val path: Path, val length: Float) {
      val measure = PathMeasure().apply { setPath(path, false) }
    }
    private val pieces = (0 until points.lastIndex step 24).map { first ->
      val part = points.subList(first, min(first + 24, points.lastIndex) + 1)
      Piece(line(part), part.zipWithNext().sumOf { (a, b) -> (b - a).getDistance().toDouble() }.toFloat())
    }
    private val length = pieces.sumOf { it.length.toDouble() }.toFloat()
    val bounds = line(points).getBounds()

    /** What of it has been written, 0 to 1: the pieces that are done, and the one the pen is on. */
    fun written(part: Float, draw: (Path) -> Unit) {
      var left = length * part
      for (piece in pieces) {
        if (left <= 0) return
        if (part >= 1 || left >= piece.length) draw(piece.path) else draw(Path().also { piece.measure.getSegment(0f, piece.measure.length * left / piece.length, it, true) })
        left -= piece.length
      }
    }
  }

  private fun line(points: List<Offset>) = Path().apply { points.forEachIndexed { i, point -> if (i == 0) moveTo(point.x, point.y) else lineTo(point.x, point.y) } }

  /** When the pen first touches down, and how wide its line is. */
  const val BEGINS = 8.5f
  const val PEN = 71f

  // Points are "x,y" with y up. A "!" marks a turn where the pen comes back the way it came; it passes through
  // every other point smoothly.
  private const val E = "90,52 180,102 262,172 334,250 368,330 352,400 300,440 240,440 185,408 148,350 132,280 134,200 160,120 212,64 285,38"
  private const val L =
    "20,55 110,112 195,190 268,272 328,365 372,475 398,580 410,700 404,810 375,892 318,936 250,930 196,885 172,805 165,680 165,420 166,200 182,115 222,62 285,38"
  private const val C = "10,55 88,112 134,190 146,290 184,378 244,425 318,438 392,404! 318,438 244,425 184,378 146,290 142,190 172,104 238,50 320,34"
  private const val O =
    "10,55 92,112 138,190 150,292 188,378 252,426 326,438! 252,426 188,378 150,292 144,192 172,106 236,50 322,34 410,52 472,108 500,200 492,300 448,384 386,428 326,438"

  /** Letters and joins with how far along the line each one is. */
  private val written: List<List<Pair<String, Float>>> = listOf(
    // W
    listOf(
      ("20,520 62,612 130,676 206,672 246,600 256,480 262,300 288,130 360,48 448,52 530,130 592,270 632,450 640,490! " +
        "636,330 652,150 716,52 808,48 896,130 958,280 996,460 1026,600 1078,676 1148,690 1206,640") to 0f),
    // elcome
    listOf(
      "30,40" to 1070f, E to 1070f, L to 1512f, C to 1955f, O to 2416f,
      ("372,392 440,362 520,372 610,412 690,440 752,422 782,360 786,240 786,45! 790,240 814,338 866,408 940,440 1012,430 1062,380 1078,300 1080,45! " +
        "1084,240 1108,338 1162,408 1236,440 1306,430 1350,378 1362,290 1362,150 1384,80 1440,40") to 2416f,
      E to 3885f, "372,44 462,92 530,160" to 3885f),
    // to
    listOf(
      "70,62 140,140 182,280 202,470 208,690! 202,470 198,280 206,150 244,74 310,40" to 4660f, O to 5033f, "384,398 462,366 552,372 640,416" to 5033f),
    // the bar of the t
    listOf("70,528 210,534 372,532" to 4660f),
    // S
    listOf("486,590 440,652 360,690 262,688 180,650 136,580 140,496 196,418 300,366 404,322 468,250 474,160 424,82 336,38 236,44 156,88 110,160" to 5960f),
    // wirl
    listOf(
      ("56,322 110,400 178,440 246,424 286,350 296,230 306,130 344,62 416,38 492,66 540,140 562,240 568,330! 560,220 576,116 628,52 704,38 " +
        "776,82 820,180 834,300 816,392 776,430 752,396 784,356 864,356 960,392 1056,430") to 6470f,
      "100,428! 104,300 110,170 136,88 196,42" to 7450f,
      "60,56 126,130 166,250 190,390 186,486! 222,436 290,428 366,436 414,392 426,300 428,180 448,96 506,44" to 7683f, L to 8256f,
      "372,44 474,86 560,168" to 8256f),
    // the dot
    listOf("118,640 122,641" to 7450f),
  )

  private class Point(val x: Float, val y: Float, val isTurn: Boolean)

  val strokes: List<Stroke> = run {
    // Each stroke gathers speed and slows down by itself, and the next begins just before it ends.
    var start = BEGINS
    written.map { letters ->
      val points = smooth(letters.flatMap { (text, x) ->
        text.split(' ').map { part ->
          val numbers = part.trimEnd('!').split(',')
          Point(numbers[0].toFloat() + x, numbers[1].toFloat(), part.endsWith('!'))
        }
      }).map { Offset(it.x * 1.07f + it.y * 0.27f, -it.y) }
      val length = points.zipWithNext().sumOf { (a, b) -> (b - a).getDistance().toDouble() }
      val duration = (0.16 + (length / 4.4).pow(0.8) / 240).toFloat()
      Stroke(simplified(points), start, duration).also { start += duration - min(0.1f, duration * 0.3f) }
    }
  }

  /**
   * Leaves out points that are so close to a straight line that no screen can show the difference. Every one of them costs time in every picture of the
   * film. (Ramer, Douglas and Peucker's way.)
   */
  internal fun simplified(points: List<Offset>, exact: Float = 0.5f): List<Offset> {
    if (points.size < 3) return points
    val keeps = BooleanArray(points.size).also {
      it[0] = true
      it[points.lastIndex] = true
    }
    val open = ArrayDeque(listOf(0 to points.lastIndex))
    while (open.isNotEmpty()) {
      val (first, last) = open.removeLast()
      val a = points[first]
      val along = points[last] - a
      val length = along.getDistance()
      var farthest = 0
      var most = exact
      for (index in first + 1 until last) {
        val to = points[index] - a
        val distance = if (length < 0.001f) to.getDistance() else abs(along.y * to.x - along.x * to.y) / length
        if (distance > most) {
          farthest = index
          most = distance
        }
      }
      if (farthest == 0) continue
      keeps[farthest] = true
      open += first to farthest
      open += farthest to last
    }
    return points.filterIndexed { index, _ -> keeps[index] }
  }

  /** When the last stroke is done. */
  val ends = strokes.maxOf { it.start + it.duration }

  /** Everything the pen covers, including its width. */
  val bounds: Rect = strokes.map { it.bounds }
    .reduce { a, b -> Rect(min(a.left, b.left), min(a.top, b.top), max(a.right, b.right), max(a.bottom, b.bottom)) }.inflate(PEN / 2)

  /** A curve through the points: a centripetal Catmull-Rom spline, evened out between the turns. */
  private fun smooth(points: List<Point>): List<Point> {
    var curve = mutableListOf<Point>()
    fun gap(a: Point, b: Point) = max(0.001f, sqrt(hypot(a.x - b.x, a.y - b.y)))
    for (index in 0 until points.size - 1) {
      val a = points[index]
      val b = points[index + 1]
      val before = if (index == 0 || a.isTurn) null else points[index - 1]
      val after = if (index == points.size - 2 || b.isTurn) null else points[index + 2]
      val length = gap(a, b)
      fun tangents(value: (Point) -> Float): Pair<Float, Float> {
        val step = value(b) - value(a)
        var first = step
        var last = step
        if (before != null) {
          val earlier = gap(before, a)
          first = length * ((value(a) - value(before)) / earlier - (value(b) - value(before)) / (earlier + length) + step / length)
        }
        if (after != null) {
          val later = gap(b, after)
          last = length * (step / length - (value(after) - value(a)) / (length + later) + (value(after) - value(b)) / later)
        }
        return first to last
      }
      val (x1, x2) = tangents { it.x }
      val (y1, y2) = tangents { it.y }
      val steps = max(4, ceil(hypot(b.x - a.x, b.y - a.y) / 14).toInt())
      for (step in (if (index == 0) 0 else 1)..steps) {
        val k = step.toFloat() / steps
        val k2 = k * k
        val k3 = k2 * k
        val h1 = 2 * k3 - 3 * k2 + 1
        val h2 = k3 - 2 * k2 + k
        val h3 = 3 * k2 - 2 * k3
        val h4 = k3 - k2
        curve += Point(h1 * a.x + h2 * x1 + h3 * b.x + h4 * x2, h1 * a.y + h2 * y1 + h3 * b.y + h4 * y2, step == steps && b.isTurn)
      }
    }
    repeat(26) {
      val last = curve
      curve = last.mapIndexed { i, point ->
        if (i == 0 || i == last.size - 1 || point.isTurn) point
        else Point((last[i - 1].x + point.x * 2 + last[i + 1].x) / 4, (last[i - 1].y + point.y * 2 + last[i + 1].y) / 4, false)
      }.toMutableList()
    }
    return curve
  }
}
