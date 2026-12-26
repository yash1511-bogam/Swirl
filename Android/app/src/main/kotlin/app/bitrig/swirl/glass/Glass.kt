package app.bitrig.swirl.glass

import android.graphics.RenderEffect
import android.graphics.Shader
import android.os.Build
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.dropShadow
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.geometry.isSpecified
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asComposeRenderEffect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.graphics.shadow.Shadow
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.changedToUp
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import kotlin.math.min
import kotlin.math.roundToInt

/** Light in the glass where a finger touches it. */
class TouchGlow {
  internal val strength = Animatable(0f)
  internal var at by mutableStateOf(Offset.Zero)
}

@Composable
fun rememberTouchGlow() = remember { TouchGlow() }

/** Watches the finger without taking anything from what's inside. */
@Composable
fun Modifier.lightsUpWhenTouched(glow: TouchGlow): Modifier {
  val scope = rememberCoroutineScope()
  return pointerInput(glow) {
    awaitEachGesture {
      val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
      glow.at = down.position
      scope.launch { glow.strength.animateTo(1f, spring(stiffness = 900f)) }
      while (true) {
        val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id } ?: break
        glow.at = change.position
        if (change.changedToUp()) break
      }
      scope.launch { glow.strength.animateTo(0f, spring(stiffness = 120f)) }
    }
  }
}

/**
 * Liquid glass: for what floats over the content, and never on more glass.
 * @param backdrop What's behind it, or null where that can't be captured, such as over video.
 * @param radius Half its height makes a capsule.
 * @param tint How strongly it's coloured, which keeps text on it readable.
 */
@Composable
fun Modifier.glass(
  backdrop: Backdrop?,
  tint: Color,
  radius: Dp = Dp.Infinity,
  glow: TouchGlow? = null,
  blur: Dp = 7.dp,
  rim: Dp = 18.dp,
  hasShadow: Boolean = true,
): Modifier {
  val quality = if (backdrop == null) GlassQuality.Solid else LocalGlassQuality.current
  val light = LocalLight.current
  val shape = RoundedCornerShape(if (radius == Dp.Infinity) 999.dp else radius)
  val layer = rememberGraphicsLayer()
  var position by remember { mutableStateOf(Offset.Zero) }
  val lens = remember(quality) { if (Build.VERSION.SDK_INT >= 33 && quality == GlassQuality.Refracting) Lens() else null }
  val isDark = tint.luminance() < 0.4f

  val raised = if (!hasShadow) this else dropShadow(
    shape, Shadow(radius = 18.dp, color = Color.Black, alpha = if (isDark) 0.38f else 0.13f, offset = DpOffset(0.dp, 5.dp)))

  return raised
    .onGloballyPositioned { position = it.positionInRoot() }
    .drawBehind {
      val corner = min(radius.toPx(), size.minDimension / 2)
      if (quality == GlassQuality.Solid || backdrop == null) {
        solid(tint, corner, light.value, isDark, if (backdrop == null) tint.alpha else 1f)
      } else {
        val margin = if (lens != null) (blur * 2).toPx().roundToInt() else 0
        capture(layer, backdrop, position, margin)
        if (lens != null && Build.VERSION.SDK_INT >= 33) {
          val bend = rim.toPx().coerceAtMost(size.minDimension / 2)
          layer.renderEffect = lens.effect(
            LensShape(size, corner, bend, bend * 1.15f, blur.toPx()), margin.toFloat(), tint, light.value, if (isDark) 0.62f else 0.95f,
            glow?.at ?: Offset.Zero, glow?.strength?.value ?: 0f, density).asComposeRenderEffect()
          translate(-margin.toFloat(), -margin.toFloat()) { drawLayer(layer) }
        } else if (Build.VERSION.SDK_INT >= 31) {
          layer.renderEffect = RenderEffect.createBlurEffect((blur * 2.4f).toPx(), (blur * 2.4f).toPx(), Shader.TileMode.CLAMP).asComposeRenderEffect()
          layer.setRoundRectOutline(cornerRadius = corner)
          layer.clip = true
          drawLayer(layer)
          drawRoundRect(tint, cornerRadius = CornerRadius(corner))
          rimLight(corner, light.value, isDark)
        }
      }
      if (lens == null && glow != null && glow.strength.value > 0 && glow.at.isSpecified) {
        drawRoundRect(
          Brush.radialGradient(listOf(Color.White.copy(alpha = 0.26f * glow.strength.value), Color.Transparent), glow.at, size.height * 1.6f),
          cornerRadius = CornerRadius(corner))
      }
    }
    .clip(shape)
}

/** Records the part of the backdrop that this covers, and a margin so that blurring has something to work with at the edges. */
private fun DrawScope.capture(layer: GraphicsLayer, backdrop: Backdrop, position: Offset, margin: Int) {
  val offset = backdrop.position - position + Offset(margin.toFloat(), margin.toFloat())
  layer.record(size = IntSize(size.width.roundToInt() + margin * 2, size.height.roundToInt() + margin * 2)) {
    translate(offset.x, offset.y) { drawLayer(backdrop.layer) }
  }
}

private fun DrawScope.solid(tint: Color, corner: Float, light: Offset, isDark: Boolean, alpha: Float) {
  drawRoundRect(tint.copy(alpha = alpha), cornerRadius = CornerRadius(corner))
  rimLight(corner, light, isDark)
}

/** The bright hairline along the edge, strongest towards the light. */
private fun DrawScope.rimLight(corner: Float, light: Offset, isDark: Boolean) {
  val width = 1.dp.toPx()
  val center = Offset(size.width / 2, size.height / 2)
  val reach = size.maxDimension / 2
  val bright = Color.White.copy(alpha = if (isDark) 0.42f else 0.9f)
  val faint = if (isDark) Color.White.copy(alpha = 0.10f) else Color.Black.copy(alpha = 0.08f)
  drawRoundRect(
    Brush.linearGradient(0f to bright, 0.42f to faint, 0.7f to faint, 1f to bright.copy(alpha = bright.alpha * 0.5f), start = center + light * reach, end = center - light * reach),
    Offset(width / 2, width / 2), Size(size.width - width, size.height - width), CornerRadius(corner - width / 2), style = Stroke(width))
}

/**
 * A magnifying glass over something that's been drawn into `content`, for the tab bar's lens. It follows
 * `bounds`, given in the coordinates of this.
 * @param background What the content is on, because light can't bend through nothing.
 */
@Composable
fun Modifier.magnifies(content: GraphicsLayer, bounds: Density.() -> LensBounds, background: Color): Modifier {
  val quality = LocalGlassQuality.current
  val light = LocalLight.current
  val layer = rememberGraphicsLayer()
  val lens = remember(quality) { if (Build.VERSION.SDK_INT >= 33 && quality == GlassQuality.Refracting) Lens() else null }
  return drawBehind {
    val at = bounds()
    if (at.lift <= 0.01f || lens == null || Build.VERSION.SDK_INT < 33) return@drawBehind
    val rim = at.size.minDimension * 0.30f
    layer.record(size = IntSize(at.size.width.roundToInt(), at.size.height.roundToInt())) {
      drawRect(background)
      translate(-at.topLeft.x, -at.topLeft.y) { drawLayer(content) }
    }
    layer.alpha = at.lift
    layer.renderEffect = lens.effect(
      LensShape(at.size, at.size.minDimension / 2, rim, rim * 0.30f * at.lift, 0f, 1f + 0.16f * at.lift), 0f, Color.Transparent, light.value,
      at.lift, Offset.Zero, 0f, density).asComposeRenderEffect()
    translate(at.topLeft.x, at.topLeft.y) { drawLayer(layer) }
  }
}

/** Where the magnifying glass is, and how far it's lifted off, 0 to 1. */
data class LensBounds(val topLeft: Offset, val size: Size, val lift: Float)
