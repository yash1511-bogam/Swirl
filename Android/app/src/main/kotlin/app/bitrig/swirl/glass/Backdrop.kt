package app.bitrig.swirl.glass

import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot

/** What glass can see: the content behind it, captured while it's drawn. */
class Backdrop(internal val layer: GraphicsLayer) {
  internal var position by mutableStateOf(Offset.Zero)
}

/** How glass looks at the moment, which depends on the phone and on what the person chose. */
enum class GlassQuality {
  /** Blurs and bends what's behind it. Android 13 and later. */
  Refracting,
  /** Only blurs. Android 12. */
  Blurring,
  /** A solid colour: before Android 12, or with less transparency. */
  Solid,
}

val LocalGlassQuality = compositionLocalOf { GlassQuality.Solid }

@Composable
fun rememberBackdrop(): Backdrop {
  val layer = rememberGraphicsLayer()
  return remember(layer) { Backdrop(layer) }
}

/**
 * Captures this for the glass above it. Glass can't be inside, or it would have to see itself.
 * @param background Drawn behind it, because glass over nothing would be black.
 */
@Composable
fun Modifier.backdropSource(backdrop: Backdrop, background: Color): Modifier =
  if (LocalGlassQuality.current == GlassQuality.Solid) this else onGloballyPositioned { backdrop.position = it.positionInRoot() }
    .drawWithContent {
      backdrop.layer.record {
        drawRect(background)
        this@drawWithContent.drawContent()
      }
      drawLayer(backdrop.layer)
    }
