package app.bitrig.swirl.glass

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.State
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.LifecycleResumeEffect
import kotlin.math.hypot

private val above = Offset(-0.42f, -0.91f)

/** Where the light on glass comes from, as a direction. Read it while drawing, so that only the glass is drawn again. */
val LocalLight = compositionLocalOf<State<Offset>> { mutableStateOf(above) }

/** The light stays where it is while the phone turns, so highlights glide along the rims of glass. */
@Composable
fun rememberLight(isFollowing: Boolean): State<Offset> {
  val light = remember { mutableStateOf(above) }
  val context = LocalContext.current
  LifecycleResumeEffect(isFollowing) {
    val sensors = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    val listener = Follower(light)
    if (isFollowing) {
      // Ten times a second is enough: the movement in between is smoothed.
      sensors.getDefaultSensor(Sensor.TYPE_GRAVITY)?.let { sensors.registerListener(listener, it, 100_000) }
    } else {
      light.value = above
    }
    onPauseOrDispose { sensors.unregisterListener(listener) }
  }
  return light
}

private class Follower(private val light: MutableState<Offset>) : SensorEventListener {
  private var x = 0f
  private var y = 0f

  override fun onSensorChanged(event: SensorEvent) {
    x += (event.values[0] / SensorManager.GRAVITY_EARTH - x) * 0.25f
    y += (event.values[1] / SensorManager.GRAVITY_EARTH - y) * 0.25f
    val new = Offset(above.x + x * 1.4f, above.y + (0.6f - y) * 0.9f)
    val length = hypot(new.x, new.y).coerceAtLeast(0.01f)
    val next = Offset(new.x / length, new.y / length)
    if ((next - light.value).getDistance() > 0.015f) light.value = next
  }

  override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}
