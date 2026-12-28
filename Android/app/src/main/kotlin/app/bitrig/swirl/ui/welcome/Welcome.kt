package app.bitrig.swirl.ui.welcome

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.spring
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.theme.LocalIsDark
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private enum class Phase { Playing, Written, Leaving }

/** What a new install opens with: the film, which plays once, and then the setup, which can be seen again. */
@Composable
fun Welcome(app: AppModel) {
  val prefs by app.swirl.prefs.state.collectAsStateWithLifecycle()
  var isPlaying by rememberSaveable { mutableStateOf(!prefs.hasSeenFilm) }
  var arrow by remember { mutableStateOf<Rect?>(null) }
  LaunchedEffect(Unit) { app.swirl.prefs.update { copy(hasSeenFilm = true) } }
  // The page under the film is made when the film stands still at its end.
  var isWritten by rememberSaveable { mutableStateOf(prefs.hasSeenFilm) }
  if (!prefs.hasFinishedSetup && isWritten) SetupPage(app, !isPlaying) { arrow = it }
  if (isPlaying) Film({ arrow }, { isWritten = true }) { isPlaying = false }
}

/** Plays the film. It counts frames instead of asking the clock, so when the phone is busy it waits rather than skips. */
@Composable
private fun Film(arrow: () -> Rect?, written: () -> Unit, done: () -> Unit) {
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  val reduceMotion = LocalReduceMotion.current
  val isDark = LocalIsDark.current
  val film = remember(isDark) { WelcomeFilm(isDark) }
  val activity = LocalActivity.current
  val density = LocalDensity.current.density
  var phase by remember { mutableStateOf(if (reduceMotion) Phase.Written else Phase.Playing) }
  var time by remember { mutableFloatStateOf(if (reduceMotion) WelcomeFilm.rest else 0f) }
  var isFlicked by remember { mutableStateOf(false) }
  /** The colours follow the arrow. */
  var isPouring by remember { mutableStateOf(false) }
  // Only what changes with them is made again, and not the whole page for every picture of the film.
  val hasLanded by remember { derivedStateOf { time > 1f } }
  val canSkip by remember { derivedStateOf { time < WelcomeFilm.ARRIVES - 0.2f } }
  val currentWritten by rememberUpdatedState(written)
  LaunchedEffect(phase) { if (phase == Phase.Written) currentWritten() }
  LaunchedEffect(Unit) { withContext(Dispatchers.Default) { WelcomeFilm.prepare() } }
  /** Where the arrow is drawn, and where the finger is, compared to where it hangs. */
  val pull = remember { Animatable(0f) }
  var pulled by remember { mutableFloatStateOf(0f) }
  var isHeld by remember { mutableStateOf(false) }
  val leaving = remember { Animatable(0f) }
  var size by remember { mutableStateOf(IntSize.Zero) }

  LaunchedEffect(phase) {
    var last = withFrameNanos { it }
    while (phase == Phase.Playing) {
      val now = withFrameNanos { it }
      val before = time
      val step = ((now - last) / 1e9f).coerceIn(0f, 0.034f)
      last = now
      time = if (isPouring) before + step else minOf(before + step, WelcomeFilm.WAITS)
      fun passes(moment: Float) = before < moment && time >= moment
      WelcomeFilm.pours.forEachIndexed { index, pour -> if (passes(pour + 0.42f)) haptics.land(0.35f + index * 0.1f) }
      if (passes(8.3f)) haptics.land(1f)
      if (time >= WelcomeFilm.ends) {
        time = WelcomeFilm.rest
        phase = Phase.Written
      }
    }
  }

  /** It keeps the speed it was let go with and falls out of the screen, and the colours pour in behind it. */
  fun flick(velocity: Float = 0f, byHand: Boolean = true) {
    if (isFlicked) return
    isFlicked = true
    if (byHand) haptics.land(0.5f)
    scope.launch {
      // Without a finger it gathers strength first.
      if (velocity <= 0f && pull.value < 1f) pull.animateTo(-size.height * 0.03f, spring(1f, 500f))
      launch {
        snapshotFlow { pull.value }.first { it > size.height * 0.16f }
        time = maxOf(time, WelcomeFilm.POURS)
        isPouring = true
      }
      pull.animateTo(size.height * 0.95f, spring(1f, 70f), velocity.coerceAtLeast(size.height * 0.9f))
    }
  }
  fun leave() {
    if (phase != Phase.Written) return
    phase = Phase.Leaving
    scope.launch {
      leaving.animateTo(1f, spring(0.92f, if (reduceMotion) 400f else 60f, 0.002f))
      done()
    }
  }
  // Nobody has to play along.
  LaunchedEffect(Unit) {
    delay(7_500)
    while (isHeld) delay(200)
    if (phase == Phase.Playing) flick(byHand = false)
  }
  BackHandler { activity?.moveTaskToBack(true) }

  /** Letting go from here on makes it fall. */
  fun reach() = size.height * 0.13f
  var isArmed by remember { mutableStateOf(false) }
  val drag = rememberDraggableState { delta ->
    pulled += delta
    // Down it comes along, exactly under the finger; up it resists.
    val shown = if (pulled > 0) pulled else rubber(pulled, 1f, 0.35f).coerceAtLeast(-80f * density)
    scope.launch(start = CoroutineStart.UNDISPATCHED) { pull.snapTo(shown) }
    if ((pulled > reach()) != isArmed) {
      isArmed = !isArmed
      if (isArmed) haptics.armed() else haptics.disarmed()
    }
  }
  val welcome = stringResource(R.string.welcome)
  val hint = stringResource(R.string.flick_to_start)
  val isWaiting = phase == Phase.Playing && !isFlicked
  Box(
    Modifier.fillMaxSize().onSizeChanged { size = it }.semantics { contentDescription = if (isWaiting) hint else welcome }
      .draggable(drag, Orientation.Vertical, isWaiting, onDragStarted = {
        isHeld = true
        // It can be caught on its way back.
        pulled = pull.value
        haptics.lift()
      }, onDragStopped = { velocity ->
        isHeld = false
        // Where it would come to rest decides, so a short, quick flick is as good as a long pull.
        if (velocity > -200 * density && pulled + velocity * 0.12f > reach()) flick(velocity.coerceAtLeast(1f)) else scope.launch { pull.animateTo(0f, spring(0.55f, 260f), velocity) }
        isArmed = false
      })
      // A tap is enough for anyone who can't flick.
      .clickable(remember { MutableInteractionSource() }, null, isWaiting, onClick = { flick() }),
  ) {
    Canvas(Modifier.fillMaxSize()) {
      if (phase == Phase.Leaving && !reduceMotion) {
        val target = arrow() ?: Rect(Offset(this.size.width / 2, this.size.height * 0.16f), 48.dp.toPx())
        film.draw(this, 0f, handoff = WelcomeFilm.Handoff(leaving.value, target))
      } else film.draw(this, time, pull.value, pull.velocity)
    }
    FlickHint(
      isWaiting && hasLanded && !isHeld, film.ink,
      Modifier.align(Alignment.Center).offset { IntOffset(0, (size.height * 0.16f + pull.value.coerceAtLeast(0f)).toInt()) })
    Box(Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing).padding(16.dp)) {
      AnimatedVisibility(phase == Phase.Playing && isPouring && canSkip, Modifier.align(Alignment.TopEnd), fadeIn(), fadeOut()) {
        // Readable over any of the film's colours.
        Button({ time = maxOf(time, WelcomeFilm.ARRIVES) }, colors = ButtonDefaults.buttonColors(Color.Black.copy(alpha = 0.38f), Color.White)) { Text(stringResource(R.string.skip)) }
      }
      AnimatedVisibility(
        phase == Phase.Written, Modifier.align(Alignment.BottomCenter).padding(bottom = 56.dp), fadeIn(spring(stiffness = 120f)) + slideInVertically(spring(0.7f, 160f)) { it },
        fadeOut(Springs.light()),
      ) {
        val interaction = remember { MutableInteractionSource() }
        Button(::leave, Modifier.height(60.dp).sinks(interaction, 0.95f), interactionSource = interaction, colors = ButtonDefaults.buttonColors(film.ink, film.ground)) {
          Text(stringResource(R.string.get_started), Modifier.padding(horizontal = 18.dp), style = MaterialTheme.typography.titleMedium)
        }
      }
    }
  }
}

/** Shows what to do with the arrow, and nudges now and then. */
@Composable
private fun FlickHint(isShown: Boolean, ink: Color, modifier: Modifier) {
  val nudge = remember { Animatable(0f) }
  LaunchedEffect(isShown) {
    while (isShown) {
      delay(1_600)
      nudge.animateTo(1f, spring(0.5f, 260f))
      nudge.animateTo(0f, spring(0.6f, 120f))
    }
  }
  AnimatedVisibility(isShown, modifier, fadeIn(spring(stiffness = 60f)), fadeOut(Springs.light())) {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
      Text(stringResource(R.string.flick_to_start), color = ink.copy(alpha = 0.62f), style = MaterialTheme.typography.titleMedium)
      Icon(
        painterResource(R.drawable.ic_expand_more), null, Modifier.padding(top = 6.dp).size(30.dp).graphicsLayer { translationY = nudge.value * 14.dp.toPx() },
        ink.copy(alpha = 0.45f))
    }
  }
}
