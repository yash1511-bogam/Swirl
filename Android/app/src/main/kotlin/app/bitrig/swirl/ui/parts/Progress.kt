package app.bitrig.swirl.ui.parts

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularWavyProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs

/** Progress along a line. It ripples while something is moving and lies still otherwise. */
@Composable
fun Bar(value: Double, color: Color, modifier: Modifier = Modifier, isMoving: Boolean = false) {
  val shown by animateFloatAsState(value.toFloat().coerceIn(0f, 1f), Springs.calm(), label = "progress")
  val track = MaterialTheme.colorScheme.surfaceVariant
  val quiet = modifier.fillMaxWidth().clearAndSetSemantics {}
  if (isMoving && !LocalReduceMotion.current) LinearWavyProgressIndicator({ shown }, quiet, color, track, amplitude = { if (it <= 0.03f || it >= 0.97f) 0f else 0.8f }, wavelength = 28.dp, waveSpeed = 18.dp)
  else LinearProgressIndicator({ shown }, quiet, color, track, drawStopIndicator = {})
}

/** Progress around something. */
@Composable
fun Ring(value: Double, color: Color, size: Dp, modifier: Modifier = Modifier, isMoving: Boolean = false, content: @Composable () -> Unit = {}) {
  val shown by animateFloatAsState(value.toFloat().coerceIn(0f, 1f), Springs.calm(), label = "progress")
  val isStill = !isMoving || LocalReduceMotion.current
  Box(modifier.size(size), Alignment.Center) {
    CircularWavyProgressIndicator(
      { shown }, Modifier.size(size).clearAndSetSemantics {}, color, MaterialTheme.colorScheme.surfaceVariant,
      amplitude = { if (isStill || it <= 0.03f || it >= 0.97f) 0f else 1f })
    content()
  }
}
