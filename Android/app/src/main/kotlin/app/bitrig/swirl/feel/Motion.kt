package app.bitrig.swirl.feel

import androidx.compose.animation.core.AnimationSpec
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.interaction.InteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import kotlin.math.abs
import kotlin.math.sign

/** Whether the person asked Android for fewer animations. Things fade then instead of moving. */
val LocalReduceMotion = staticCompositionLocalOf { false }

/** Springs for things of different weight. There's no fixed time in any of them, so all can be caught halfway. */
object Springs {
  /** Small and quick: icons, chips, what's right under the finger. */
  fun <T> light(): FiniteAnimationSpec<T> = spring(dampingRatio = 0.68f, stiffness = 700f)

  /** Cards, capsules and rows. */
  fun <T> medium(): FiniteAnimationSpec<T> = spring(dampingRatio = 0.78f, stiffness = 380f)

  /** Whole pages: slow to start, and they never swing. */
  fun <T> heavy(): FiniteAnimationSpec<T> = spring(dampingRatio = 0.9f, stiffness = 260f)

  /** For values that show progress, which shouldn't overshoot what's true. */
  fun <T> calm(): FiniteAnimationSpec<T> = spring(dampingRatio = 1f, stiffness = 60f)
}

fun <T> AnimationSpec<T>.unless(reduced: Boolean): AnimationSpec<T> = if (reduced) snap() else this

/** Follows the finger until `limit`, and with more and more resistance after that. */
fun rubber(distance: Float, limit: Float, give: Float = 0.55f): Float {
  val over = abs(distance) - limit
  if (over <= 0) return distance
  return sign(distance) * (limit + over * give / (1 + over * give / limit.coerceAtLeast(1f)))
}

/** Sinks a little while it's pressed, and comes back up with a small swing. */
@Composable
fun Modifier.sinks(interaction: InteractionSource, to: Float = 0.97f): Modifier {
  val isPressed by interaction.collectIsPressedAsState()
  val scale by animateFloatAsState(if (isPressed && !LocalReduceMotion.current) to else 1f, Springs.light(), label = "press")
  return graphicsLayer {
    scaleX = scale
    scaleY = scale
  }
}

fun mix(a: Float, b: Float, k: Float) = a + (b - a) * k

/** How far `at` is from `from` to `to`, 0 to 1. */
fun part(at: Float, from: Float, to: Float) = ((at - from) / (to - from)).coerceIn(0f, 1f)
