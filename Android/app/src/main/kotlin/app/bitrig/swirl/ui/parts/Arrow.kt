package app.bitrig.swirl.ui.parts

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Canvas
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.colorspace.ColorSpaces
import androidx.compose.ui.graphics.drawscope.CanvasDrawScope
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection

/** Swirl's mark: the six layered arrows of its icon. The same as Shared/LayeredArrow.swift. */
object ArrowArtwork {
  /** @property middle How far down the 1024-point artwork its middle is. */
  class Layer(val scale: Float, val middle: Float, val top: Color, val bottom: Color, val strength: Float)

  private fun p3(r: Double, g: Double, b: Double) = Color(r.toFloat(), g.toFloat(), b.toFloat(), 1f, ColorSpaces.DisplayP3)

  /** From the outermost, blue one to the gold one in front. */
  val layers = listOf(
    Layer(1f, 500f, p3(0.12, 0.52, 0.86), p3(0.18, 0.33, 0.80), 0.30f),
    Layer(0.802f, 552.5f, p3(0.31, 0.21, 0.82), p3(0.46, 0.18, 0.72), 0.24f),
    Layer(0.625f, 599f, p3(0.60, 0.17, 0.79), p3(0.68, 0.17, 0.56), 0.28f),
    Layer(0.471f, 639.5f, p3(0.81, 0.19, 0.48), p3(0.76, 0.18, 0.29), 0.34f),
    Layer(0.334f, 675f, p3(0.88, 0.25, 0.21), p3(0.80, 0.36, 0.10), 0.45f),
    Layer(0.216f, 707f, p3(1.00, 0.88, 0.47), p3(0.98, 0.70, 0.22), 1f),
  )

  const val TOP = 192f
  const val HEIGHT = 616f
  const val WIDTH = 616f

  /** The outermost arrow in the artwork's own coordinates, from Android/tools/artwork.py. */
  val outline: Path = PathParser().parsePathString(
    "M374,254A62,62,0,0,1,436,192L588,192A62,62,0,0,1,650,254L650,450A34,34,0,0,0,684,484L694.16,484A66,66,0,0,1,742.42,595.02" +
      "L563.18,787.14A70,70,0,0,1,460.82,787.14L281.58,595.02A66,66,0,0,1,329.84,484L340,484A34,34,0,0,0,374,450Z").toPath()

  /**
   * Draws the arrows so that the outermost one fits `rect`.
   * @param level How much of it shows, from its tip up, for progress.
   * @param plain One colour instead of the icon's.
   */
  fun DrawScope.arrows(rect: Rect, level: Float = 1f, plain: Color? = null, edge: Float = 0.28f) {
    val fit = minOf(rect.width / WIDTH, rect.height / HEIGHT)
    val whole = HEIGHT * fit
    if (level <= 0) return
    clipRect(top = rect.center.y + whole / 2 - whole * level) {
      for (layer in layers) {
        withTransform({
          translate(rect.center.x, rect.center.y + (layer.middle - 500) * fit)
          scale(fit * layer.scale, fit * layer.scale, Offset.Zero)
          translate(-512f, -500f)
        }) {
          if (plain != null) drawPath(outline, plain, alpha = layer.strength)
          else {
            drawPath(outline, Brush.verticalGradient(listOf(layer.top, layer.bottom), TOP, TOP + HEIGHT))
            if (edge > 0) drawPath(outline, Color.White.copy(alpha = edge), style = Stroke(5.6f / layer.scale))
          }
        }
      }
    }
  }
}

/** The arrow filling up from its tip, with what's still to come behind it. One that isn't finished never looks full. */
@Composable
fun FillingArrow(size: Dp, progress: Double?, modifier: Modifier = Modifier) {
  val rest = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f)
  val level = when {
    progress == null || progress >= 1 -> 1f
    else -> progress.toFloat().coerceIn(0.1f, 0.94f)
  }
  Canvas(modifier.size(size).clearAndSetSemantics {}) {
    with(ArrowArtwork) {
      val whole = Rect(Offset.Zero, this@Canvas.size)
      if (level < 1) arrows(whole, plain = rest)
      arrows(whole, level)
    }
  }
}

@Composable
fun LayeredArrow(size: Dp, modifier: Modifier = Modifier, level: Float = 1f, plain: Color? = null) {
  Canvas(modifier.size(size).clearAndSetSemantics {}) {
    with(ArrowArtwork) { arrows(Rect(Offset.Zero, this@Canvas.size), level, plain) }
  }
}

/** The app's icon with the arrow filling up, as a picture for places outside the app. The same as Shared/FillingAppIcon.swift. */
fun fillingIcon(level: Float, size: Int): ImageBitmap {
  val image = ImageBitmap(size, size)
  val whole = Size(size.toFloat(), size.toFloat())
  CanvasDrawScope().draw(Density(1f), LayoutDirection.Ltr, Canvas(image), whole) {
    drawRoundRect(Brush.verticalGradient(listOf(Color(0xFF2B2B30), Color(0xFF0D0D0F))), cornerRadius = CornerRadius(size * 0.235f))
    val place = Rect(center, size * 0.38f)
    with(ArrowArtwork) {
      if (level < 1) arrows(place, plain = Color.White.copy(alpha = 0.45f))
      arrows(place, level)
    }
  }
  return image
}
