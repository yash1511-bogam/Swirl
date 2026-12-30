package app.bitrig.swirl.ui.welcome

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.isOutOfBounds
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.unit.Dp
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.ui.parts.LayeredArrow
import app.bitrig.swirl.ui.theme.LocalIsDark
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

class LogoFilm {
  var isPlaying by mutableStateOf(false)
    private set
  internal var logo: Rect? = null
  private var isCovered by mutableStateOf(false)

  /** For the page behind: it's kept as one picture meanwhile, and not drawn at all while it's covered. Drawing it again each time takes longer than the film. */
  val behind = Modifier.graphicsLayer {
    compositingStrategy = if (isPlaying) CompositingStrategy.Offscreen else CompositingStrategy.Auto
    alpha = if (isCovered) 0f else 1f
  }

  internal fun reached(time: Float) {
    isCovered = isPlaying && time > WelcomeFilm.FLOODED && time < WelcomeFilm.OPENS
  }

  internal fun play() {
    isPlaying = true
  }

  internal fun end() {
    isPlaying = false
    isCovered = false
  }

  companion object {
    const val PATIENCE = 15_000L
  }
}

@Composable
fun Logo(film: LogoFilm, size: Dp) {
  val haptics = LocalHaptics.current
  LayeredArrow(
    size,
    Modifier.onGloballyPositioned { film.logo = it.boundsInRoot() }.graphicsLayer { alpha = if (film.isPlaying) 0f else 1f }.pointerInput(film) {
      awaitEachGesture {
        val down = awaitFirstDown()
        val hasLeft = withTimeoutOrNull(LogoFilm.PATIENCE) {
          while (true) {
            // Last of all, to know whether the page was scrolled with it.
            val change = awaitPointerEvent(PointerEventPass.Final).changes.firstOrNull { it.id == down.id } ?: break
            if (!change.pressed || change.isConsumed || change.isOutOfBounds(this.size, Size.Zero)) break
          }
          true
        }
        if (hasLeft != null || film.isPlaying) return@awaitEachGesture
        haptics.lift()
        film.play()
        // The finger that's still there doesn't scroll the page.
        do {
          val event = awaitPointerEvent()
          event.changes.forEach { it.consume() }
        } while (event.changes.any { it.pressed })
      }
    })
}

@Composable
fun LogoFilmPage(film: LogoFilm) {
  if (!film.isPlaying) return
  val haptics = LocalHaptics.current
  val reduceMotion = LocalReduceMotion.current
  val isDark = LocalIsDark.current
  val drawing = remember(isDark) { WelcomeFilm(isDark) }
  var time by remember { mutableFloatStateOf(if (reduceMotion) WelcomeFilm.LANDS + 0.4f else WelcomeFilm.POURS) }

  LaunchedEffect(Unit) {
    // What the first pictures need is worked out before anything moves.
    withContext(Dispatchers.Default) { WelcomeFilm.prepare() }
    var last = withFrameNanos { it }
    while (time < WelcomeFilm.SETTLES) {
      val now = withFrameNanos { it }
      val before = time
      time = before + ((now - last) / 1e9f).coerceIn(0f, 0.034f)
      last = now
      film.reached(time)
      if (before < WelcomeFilm.LANDS && time >= WelcomeFilm.LANDS) haptics.land(1f)
    }
    film.end()
  }
  BackHandler { film.end() }

  Canvas(
    Modifier.fillMaxSize().pointerInput(Unit) {
      // The page below keeps still.
      awaitPointerEventScope { while (true) awaitPointerEvent(PointerEventPass.Initial).changes.forEach { it.consume() } }
    }) { drawing.draw(this, time, logo = film.logo ?: Rect.Zero) }
}
