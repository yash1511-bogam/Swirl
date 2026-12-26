package app.bitrig.swirl.glass

import android.graphics.RenderEffect
import android.graphics.RuntimeShader
import android.graphics.Shader
import androidx.annotation.RequiresApi
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb

/** What bends the light, in pixels. */
data class LensShape(
  val size: Size,
  val radius: Float,
  /** How wide the curved rim is, and how far it moves what's seen through it. */
  val rim: Float,
  val depth: Float,
  val blur: Float,
  /** Makes what's behind it larger, as a magnifying glass does. */
  val zoom: Float = 1f,
)

/**
 * A slab of glass with a rounded rim. For every pixel, the distance to the edge says how steep the glass is
 * there, which moves the point that's seen through it; red and blue move a little further apart than green.
 */
@RequiresApi(33)
class Lens {
  private val shader = RuntimeShader(SOURCE)

  fun effect(shape: LensShape, margin: Float, tint: Color, light: Offset, shine: Float, touch: Offset, glow: Float, density: Float): RenderEffect {
    shader.setFloatUniform("size", shape.size.width, shape.size.height)
    shader.setFloatUniform("margin", margin)
    shader.setFloatUniform("radius", shape.radius)
    shader.setFloatUniform("rim", shape.rim)
    shader.setFloatUniform("depth", shape.depth)
    shader.setFloatUniform("zoom", shape.zoom)
    shader.setFloatUniform("light", light.x, light.y)
    shader.setFloatUniform("shine", shine)
    shader.setFloatUniform("line", density)
    shader.setFloatUniform("touch", touch.x, touch.y)
    shader.setFloatUniform("glow", glow)
    shader.setColorUniform("tint", tint.toArgb())
    val glass = RenderEffect.createRuntimeShaderEffect(shader, "content")
    if (shape.blur <= 0) return glass
    return RenderEffect.createChainEffect(glass, RenderEffect.createBlurEffect(shape.blur, shape.blur, Shader.TileMode.CLAMP))
  }

  private companion object {
    const val SOURCE = """
      uniform shader content;
      uniform float2 size;
      uniform float margin;
      uniform float radius;
      uniform float rim;
      uniform float depth;
      uniform float zoom;
      uniform float2 light;
      uniform float shine;
      uniform float line;
      uniform float2 touch;
      uniform float glow;
      layout(color) uniform half4 tint;

      float edge(float2 p, float2 h, float r) {
        float2 q = abs(p) - h + r;
        return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
      }

      float2 outwards(float2 p, float2 h, float r) {
        float2 q = abs(p) - h + r;
        float2 side = float2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
        if (q.x > 0.0 && q.y > 0.0) return side * normalize(q + 0.0001);
        return q.x > q.y ? float2(side.x, 0.0) : float2(0.0, side.y);
      }

      half4 main(float2 at) {
        float2 h = size * 0.5;
        float2 p = at - margin - h;
        float d = edge(p, h, radius);
        float cover = clamp(0.5 - d, 0.0, 1.0);
        if (cover <= 0.0) return half4(0.0);

        float inside = max(-d, 0.0);
        float steep = clamp(1.0 - inside / rim, 0.0, 1.0);
        float curve = 1.0 - sqrt(max(0.0, 1.0 - steep * steep));
        float2 n = outwards(p, h, radius);
        float2 middle = margin + h + p / zoom;
        float2 bend = -n * curve * depth;

        half4 seen = content.eval(middle + bend);
        seen.r = content.eval(middle + bend * 1.12).r;
        seen.b = content.eval(middle + bend * 0.88).b;

        // A little more colour, as light picks some up on its way through.
        half grey = dot(seen.rgb, half3(0.2126, 0.7152, 0.0722));
        half3 color = mix(half3(grey), seen.rgb, 1.35);
        color = mix(color, tint.rgb, tint.a);

        // The rim catches light on the side that faces it, and a little on the far side.
        float facing = dot(n, light);
        float catches = pow(max(facing, 0.0), 2.0) + 0.55 * pow(max(-facing, 0.0), 2.0);
        float hair = exp(-pow((inside - line * 0.7) / (line * 0.9), 2.0));
        float soft = steep * steep * 0.16;
        // Where it doesn't, the edge is a little darker, so that glass over white still has one.
        color *= 1.0 - (hair * 0.16 + steep * steep * 0.10) * (1.0 - min(catches, 1.0));
        color += half3((hair * (0.12 + 0.85 * catches) + soft * catches) * shine);

        // Light under the finger spreads through the glass.
        float2 away = at - margin - touch;
        color += half3(glow * 0.30 * exp(-dot(away, away) / (2.0 * size.y * size.y)));

        return half4(clamp(color, half3(0.0), half3(1.0)), 1.0) * cover;
      }
    """
  }
}
