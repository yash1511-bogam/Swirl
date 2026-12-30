package app.bitrig.swirl.ui.welcome

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathMeasure
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.nativeCanvas
import app.bitrig.swirl.feel.mix
import app.bitrig.swirl.feel.part
import app.bitrig.swirl.ui.parts.ArrowArtwork
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sign
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * The animation a new install opens with, drawn for any moment of it. A port of App/Views/Intro/FirstLaunchFilm.swift
 * for a tall screen: a small gold arrow drops in and waits to be flicked down, the icon's colours flood in behind
 * it, and the flood opens into a tunnel of arrows. The last arrow has the background's own colour: it carries
 * everything else off the screen, so the icon ends up alone. Then a pen writes the welcome.
 */
class WelcomeFilm(isDark: Boolean) {
  val ground = if (isDark) Color(0.02f, 0.02f, 0.027f) else Color.White
  val ink = if (isDark) Color.White else Color(0.043f, 0.043f, 0.051f)

  /** Gliding into the page that comes next: 0 to 1, and where its arrow is. */
  class Handoff(val progress: Float, val arrow: Rect)

  /**
   * @param gold The arrow that's thrown to start it.
   * @param logo Where it starts and ends instead, if it does so on a page.
   */
  fun draw(scope: DrawScope, time: Float, gold: ArrowThrow? = null, handoff: Handoff? = null, logo: Rect? = null) = with(scope) {
    if (handoff != null) return@with leave(handoff)
    if (logo != null) {
      // The page is behind it all, so nothing is painted where that can be seen.
      if (time < FLOODED) open(time, logo)
      dive(time, logo)
      return@with shine(time, logo)
    }
    drawRect(ground)
    // The last colour stays until the tunnel fills the screen.
    if (time < FLOODED) flood(time) else if (time < 6.6f) drawRect(flat(ArrowArtwork.layers[5]))
    if (time < FLOODED && gold != null) herald(gold)
    dive(time)
    shine(time)
    write(time, 1f)
  }

  private fun ease(k: Float) = if (k < 0.5f) 4 * k * k * k else 1 - (2 - 2 * k).pow(3) / 2

  /** The finished icon: how tall it is, and where its layers meet. */
  private fun DrawScope.icon(): Pair<Float, Offset> {
    val tall = min(size.height * 0.40f, size.width * 0.6f)
    return tall to Offset(size.width / 2, size.height * 0.36f + tall * ((meeting.y - TOP) / TALL - 0.5f))
  }

  /** Where the icon ends up: in the middle, or in the logo's place. */
  private fun DrawScope.home(logo: Rect?) = if (logo == null) icon() else logo.height to Offset(logo.center.x, logo.center.y + logo.height * ((meeting.y - TOP) / TALL - 0.5f))

  private fun flat(layer: ArrowArtwork.Layer) = lerp(layer.top, layer.bottom, 0.92f)
  private fun dim(color: Color, by: Float) = lerp(Color.Black, color, by)

  private inline fun DrawScope.placed(point: Offset, wide: Float, tall: Float, turn: Float, draw: DrawScope.() -> Unit) = withTransform({
    translate(point.x, point.y)
    if (turn != 0f) rotate(turn * 180 / PI.toFloat(), Offset.Zero)
    scale(wide, tall, Offset.Zero)
    translate(-meeting.x, -meeting.y)
  }, draw)

  /**
   * One arrow whose layers would meet at `point`. `scale` is in pixels for each unit of the artwork.
   * @param isMoving Made of triangles, which is fast enough for as many as there are while everything moves.
   * @param hidden How large the next arrow is, compared to this one. It hides what's behind it. 0 if there's none.
   * @param hiddenTurn How that one is turned, compared to this one.
   */
  private fun DrawScope.arrow(
    top: Color, bottom: Color, point: Offset, scale: Float, stretch: Float = 1f, turn: Float = 0f, opacity: Float = 1f, edge: Float = 0.34f, edgeWidth: Float = 1.6f,
    shade: Float = 0f, isMoving: Boolean = false, hidden: Float = 0f, hiddenTurn: Float = 0f,
  ) {
    if (scale <= 0 || opacity <= 0) return
    // A soft shade on whatever is behind it, like cut paper.
    // Around a small one it can't be seen, and a line even less.
    val seen = scale * TALL
    if (shade > 0 && seen > 26 * density) for ((grow, dark) in shades) {
      placed(Offset(point.x, point.y + scale * 6), scale * grow, scale * grow, turn) {
        // The arrow lies on most of it.
        if (isMoving && opacity >= 1) mesh.rim(drawContext.canvas.nativeCanvas, 1 / scale, Color.Black, Color.Black, dark * shade, meeting, 0.975f / grow, lift = 6 / grow)
        else if (isMoving) mesh.fill(drawContext.canvas.nativeCanvas, 1 / scale, Color.Black, Color.Black, dark * shade) else drawPath(ArrowArtwork.outline, Color.Black.copy(alpha = dark * shade))
      }
    }
    if (isMoving) return placed(point, scale / sqrt(stretch), scale * stretch, turn) {
      val canvas = drawContext.canvas.nativeCanvas
      if (hidden > 0) mesh.rim(canvas, 1 / scale, top, bottom, opacity, meeting, hidden * 0.985f, hiddenTurn) else mesh.fill(canvas, 1 / scale, top, bottom, opacity)
      if (edge > 0 && seen > 14 * density) mesh.line(canvas, 1 / scale, Color.White.copy(alpha = edge * opacity), min(5f, edgeWidth * density / scale))
    }
    placed(point, scale / sqrt(stretch), scale * stretch, turn) {
      if (scale * TALL > this@arrow.size.height * 4) drawPath(ArrowArtwork.outline, lerp(top, bottom, 0.92f), opacity)
      else drawPath(ArrowArtwork.outline, Brush.verticalGradient(listOf(top, bottom), TOP, TOP + TALL), opacity)
      if (edge > 0 && seen > 14 * density) drawPath(ArrowArtwork.outline, Color.White, edge * opacity, Stroke(min(5f, edgeWidth * density / scale)))
    }
  }

  /** The gold arrow, where a finger has it or where it was thrown. */
  private fun DrawScope.herald(thrown: ArrowThrow) {
    val gold = ArrowArtwork.layers[5]
    val tall = goldHeight(size, density)
    val scale = tall / TALL
    val y = size.height * 0.5f + thrown.y
    if (y > size.height + tall * 3 || y < -tall * 3) return
    // Its artwork is held at a point near its lower end, and it hangs by its middle.
    val middle = Offset(size.width / 2, y + tall * ((meeting.y - TOP) / TALL - 0.5f))
    // It leaves a trail when it's fast.
    val fast = ((abs(thrown.speed) / size.height - 0.7f) / 2.6f).coerceIn(0f, 1f)
    if (fast > 0) for (ghost in 7 downTo 1) {
      arrow(
        gold.top, gold.bottom, middle.copy(y = middle.y - ghost * tall * 0.4f * fast * sign(thrown.speed)), scale * (1 - ghost * 0.03f), 1 + thrown.stretch,
        opacity = 0.16f * (1 - ghost / 8f) * fast, edge = 0f, isMoving = true)
    }
    arrow(gold.top, gold.bottom, middle, scale, 1 + thrown.stretch)
  }

  private fun DrawScope.flood(time: Float) {
    val scale = max(size.width / 300, size.height / 390) * 2.7f // fills the screen once it has landed
    val covering = pours.indexOfLast { time > it + 1 }.coerceAtLeast(0)
    // The point of an arrow is just above the screen when it starts, so that none of it is there all at once.
    val above = -(TOP + TALL - meeting.y + 14) * scale
    for (index in covering until pours.size) {
      if (time <= pours[index]) continue
      val layer = ArrowArtwork.layers[index]
      val fallen = 1 - (1 - part(time, pours[index], pours[index] + 1)).pow(2.6f)
      arrow(
        layer.top, layer.bottom, Offset(size.width / 2, mix(above, size.height + max(size.height, size.width * 0.62f) * 1.02f, fallen)), scale,
        turn = sin(index * 2.1f) * 0.05f * (1 - fallen), edge = 0.30f, shade = 1f, isMoving = true)
    }
  }

  /** The logo lifts off the page and comes closer, until its innermost colour fills the screen. */
  private fun DrawScope.open(time: Float, logo: Rect) {
    val starts = POURS + 0.16f
    val (homeHeight, homeMeeting) = home(logo)
    val small = homeHeight / TALL
    val layers = ArrowArtwork.layers
    val near = max(size.width / 300, size.height / 390) * 2.7f / layers[5].scale // the gold fills the screen
    // Every moment it grows by the same part of its size, which is what coming closer looks like. It ducks a little before it jumps.
    val k = part(time, starts, 4.75f).pow(0.8f)
    val closer = k * k * (3 - 2 * k)
    val scale = small * (near / small).pow(closer) * (1 - 0.13f * sin(part(time, POURS, POURS + 0.42f) * PI.toFloat()))
    // It opens around the middle of the gold, which is above the point where the layers meet.
    val middle = Offset(size.width / 2, size.height / 2)
    val below = (size.height + max(size.height, size.width * 0.62f) * 1.02f - middle.y) / near
    val moved = ease(part(time, starts, starts + 1.6f))
    val focus = Offset(mix(homeMeeting.x, middle.x, moved), mix(homeMeeting.y - below * small, middle.y, moved))
    val turn = sin(part(time, starts, starts + 1.7f) * PI.toFloat()) * if (homeMeeting.x < middle.x) -0.12f else 0.12f
    val point = Offset(focus.x - sin(turn) * below * scale, focus.y + cos(turn) * below * scale)
    val lifted = part(time, POURS, starts + 0.5f)
    val nearest = layers.indices.lastOrNull { covers(point, scale * layers[it].scale, turn) } ?: 0
    for (index in nearest until layers.size) {
      val layer = layers[index]
      arrow(
        layer.top, layer.bottom, point, scale * layer.scale, turn = turn, edge = if (scale * layer.scale * TALL > size.height * 2.6f) 0f else mix(0.28f, 0.34f, lifted), edgeWidth = mix(homeHeight / 110 / density, 1.6f, lifted),
        shade = lifted, isMoving = lifted > 0, hidden = if (lifted > 0 && index < 5) layers[index + 1].scale / layer.scale else 0f)
    }
    // From here on it's one even colour, like in the tunnel.
    val even = part(time, 4f, FLOODED)
    if (even > 0) drawRect(flat(layers[5]), alpha = even)
  }

  /** How large the arrow `depth` layers in is. The icon's own spacing carries on in both directions. */
  private fun scale(depth: Float): Float {
    val layers = ArrowArtwork.layers
    if (depth <= 0) return 1.262f.pow(-depth)
    if (depth >= 5) return layers[5].scale * 0.64f.pow(depth - 5)
    val index = depth.toInt()
    val a = layers[index].scale
    return a * (layers[index + 1].scale / a).pow(depth - index)
  }

  /** The flood opens into a tunnel, and the tunnel into the icon. Arrow -1 has the background's colour. */
  private fun DrawScope.dive(time: Float, logo: Rect? = null) {
    val lands = 8.35f
    val first = -25
    val progress = part(time, 3.72f, lands)
    if (progress <= 0) return
    val height = size.height
    val (iconHeight) = icon()
    val (homeHeight, homeMeeting) = home(logo)
    val landed = ease(if (logo == null) part(time, 5.6f, lands - 0.2f) else part(time, 6.2f, lands))
    val unit = iconHeight / TALL
    val ahead = 38 * (1 - progress.pow(1.22f)).pow(3)
    val point = Offset(mix(size.width / 2, homeMeeting.x, landed), mix(height * 0.5f, homeMeeting.y, landed))
    val leaving = 22 * part(time, 6.15f, 7.75f).pow(2.2f)
    val calm = 1 - ease(part(time, 5.6f, 7.6f))
    val sway = sin(time * 1.25f) * 0.13f * calm
    val settle = (1 + sin(part(time, lands - 0.55f, lands + 0.35f) * PI.toFloat()) * 0.05f) * (homeHeight / iconHeight).pow(landed)
    fun depthOf(number: Int) = number + ahead - if (number < 0) leaving else 0f
    fun scaleOf(number: Int) = scale(depthOf(number)) * unit * if (number < 0) 1f else settle
    fun turnOf(number: Int) = sway * min(1.6f, max(0f, 1 - depthOf(number) / 10))
    // Whatever is behind an arrow that fills the screen needn't be drawn.
    val covering = (first..0).lastOrNull { covers(point, scaleOf(it), turnOf(it)) }
    val nearest = covering ?: first
    // On a page, the gold stays until the arrows cover the screen. The opening in the last one is tiny then, and from there on the page can be seen through it.
    val isOpen = logo != null && covering != null
    if (logo != null && !isOpen && time >= FLOODED) drawRect(flat(ArrowArtwork.layers[5]))
    for (number in nearest..5) {
      val scale = scaleOf(number)
      if (scale * TALL <= 1.5f) continue
      val opacity = min(1f, (scale * TALL - 1.5f) / 8)
      // Those that are very small shine through, and hide nothing.
      val next = if (number < 5) scaleOf(number + 1) else 0f
      val hidden = if (next * TALL > 12) next / scale else 0f
      val hiddenTurn = if (hidden > 0) turnOf(number + 1) - turnOf(number) else 0f
      if (number == -1 && isOpen) continue
      if (number == -1) {
        placed(point, scale, scale, turnOf(number)) {
          val canvas = drawContext.canvas.nativeCanvas
          if (hidden > 0) mesh.rim(canvas, 1 / scale, ground, ground, opacity, meeting, hidden * 0.985f, hiddenTurn) else mesh.fill(canvas, 1 / scale, ground, ground, opacity)
        }
        continue
      }
      val layer = ArrowArtwork.layers[if (number < 0) (number + 1).mod(6) else number]
      val far = mix(1f, 0.42f, ((depthOf(number) - 4) / 9).coerceIn(0f, 1f))
      val light = if (number < 0) far else mix(far, 1f, ease(part(time, 6.4f, 7.6f)))
      arrow(
        dim(layer.top, light), dim(layer.bottom, light), point, scale, turn = turnOf(number), opacity = opacity, edge = if (scale * TALL > height * 2.6f) 0f else if (logo == null || number < 0) 0.34f else mix(0.34f, 0.28f, landed),
        edgeWidth = if (logo == null || number < 0) 1.6f else mix(1.6f, homeHeight / 110 / density, landed),
        shade = if (number < 0) 1f else if (number == 0) calm else calm * 0.9f + if (logo == null) 0.1f else 0.1f * (1 - landed), isMoving = progress < 1 || time < lands + 0.35f, hidden = hidden,
        hiddenTurn = hiddenTurn)
    }
  }

  private fun DrawScope.covers(point: Offset, scale: Float, turn: Float): Boolean {
    // Most are far too small, which is quicker to find out.
    if (scale * TALL < size.height) return false
    val c = cos(turn)
    val s = sin(turn)
    return listOf(Offset.Zero, Offset(size.width, 0f), Offset(0f, size.height), Offset(size.width, size.height)).all { corner ->
      val x = (corner.x - point.x) / scale
      val y = (corner.y - point.y) / scale
      isInside(meeting.x + x * c + y * s, meeting.y - x * s + y * c)
    }
  }

  /** Light passes over the finished icon. */
  private fun DrawScope.shine(time: Float, logo: Rect? = null) {
    val progress = part(time, 8.45f, 9.75f)
    if (progress <= 0 || progress >= 1) return
    val (iconHeight, iconMeeting) = home(logo)
    val scale = iconHeight / TALL
    val y = mix(TOP - 260, TOP + TALL + 260, ease(progress))
    val clear = Color.White.copy(alpha = 0f)
    placed(iconMeeting, scale, scale, 0f) {
      drawPath(
        ArrowArtwork.outline, Brush.linearGradient(listOf(clear, Color.White.copy(alpha = 0.55f), clear), Offset(0f, y - 150), Offset(90f, y + 150)), blendMode = BlendMode.Overlay)
    }
  }

  /** The pen writes the welcome. */
  private fun DrawScope.write(time: Float, opacity: Float, lift: Float = 0f) {
    if (time <= Handwriting.BEGINS) return
    val bounds = Handwriting.bounds
    val wide = min(size.width * 0.80f, size.height * 0.95f)
    val scale = wide / bounds.width
    val down = if (size.height > size.width) 0.66f else 0.76f
    withTransform({
      translate(size.width / 2 - wide / 2, size.height * down - lift)
      scale(scale, scale, Offset.Zero)
      translate(-bounds.left, 0f)
    }) {
      for (stroke in Handwriting.strokes) {
        if (time <= stroke.start) continue
        val k = part(time, stroke.start, stroke.start + stroke.duration)
        val drawn = if (k < 0.5f) 2 * k * k else 1 - 2 * (1 - k) * (1 - k)
        stroke.written(if (k < 1) drawn else 1f) { drawPath(it, ink, opacity * min(1f, (time - stroke.start) / 0.09f), pen) }
      }
    }
  }

  /** The writing lifts away and the icon glides to its place on the next page, which shows through behind it. */
  private fun DrawScope.leave(handoff: Handoff) {
    val k = handoff.progress
    drawRect(ground, alpha = 1 - part(k, 0.35f, 0.95f))
    val writing = 1 - part(k, 0f, 0.3f)
    if (writing > 0) write(rest, writing, size.height * 0.03f * part(k, 0f, 0.35f))
    val (iconHeight, iconMeeting) = icon()
    val tall = mix(iconHeight, handoff.arrow.height, k)
    val offset = (meeting.y - TOP) / TALL - 0.5f
    val point = Offset(mix(size.width / 2, handoff.arrow.center.x, k), mix(iconMeeting.y - iconHeight * offset, handoff.arrow.center.y, k) + tall * offset)
    for (layer in ArrowArtwork.layers) {
      arrow(layer.top, layer.bottom, point, tall / TALL * layer.scale, edge = mix(0.34f, 0.28f, k), edgeWidth = mix(1.6f, 0.6f, k))
    }
  }

  companion object {
    /** How tall the gold arrow is, in pixels. */
    fun goldHeight(size: Size, density: Float) = (min(size.width, size.height) * 0.18f).coerceIn(64 * density, 150 * density)
    /** The first colour is about to pour in, right after the arrow. */
    const val POURS = 1.5f
    /** The icon has arrived and the writing is about to begin, which is where Skip goes. */
    const val ARRIVES = 8.2f
    val ends = Handwriting.ends + 0.1f
    /** Any moment after everything has come to rest. */
    val rest = ends + 1

    /** When each colour starts to pour in, faster and faster. */
    val pours = floatArrayOf(1.52f, 2.00f, 2.42f, 2.78f, 3.08f, 3.34f)
    /** The first colours cover the whole screen. */
    const val FLOODED = 4.4f
    /** Until then nothing behind it can be seen. */
    const val OPENS = 5.2f
    /** The icon touches down, and then light passes over it. */
    const val LANDS = 8.3f
    /** The light has passed, and nothing but the writing would follow. */
    const val SETTLES = 9.8f
    private val shades = listOf(1.055f to 0.10f, 1.028f to 0.16f)
    /** The icon's artwork: every layer shrinks towards one point. */
    private val meeting = Offset(512f, 764f)
    private const val TOP = ArrowArtwork.TOP
    private const val TALL = ArrowArtwork.HEIGHT
    private val pen = Stroke(Handwriting.PEN, cap = StrokeCap.Round, join = StrokeJoin.Round)
    private val mesh by lazy { ArrowMesh(ArrowArtwork.outline, TOP, TALL) }

    /** Works out what takes a moment before it's needed, so that no picture has to wait for it. */
    fun prepare() = edge.isNotEmpty() && Handwriting.strokes.isNotEmpty() && mesh.isReady

    /** Points around the arrow, to find out whether it covers the screen. */
    private val edge: List<Offset> by lazy {
      val measure = PathMeasure().apply { setPath(ArrowArtwork.outline, true) }
      List(160) { measure.getPosition(measure.length * it / 160) }
    }

    private fun isInside(x: Float, y: Float): Boolean {
      var inside = false
      var j = edge.size - 1
      for (i in edge.indices) {
        val a = edge[i]
        val b = edge[j]
        if ((a.y > y) != (b.y > y) && x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x) inside = !inside
        j = i
      }
      return inside
    }
  }
}
