package app.bitrig.swirl.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import androidx.core.content.ContextCompat
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** Where the device's power comes from now: plugged in, or its battery, and how full that is. As `PowerState` in the engine. */
data class PowerState(
  /** It has a battery at all. */
  val hasBattery: Boolean = true,
  /** Not plugged in, so it runs on that battery. */
  val isOnBattery: Boolean = false,
  /** How full it is, from 0 to 100, if that's known. */
  val batteryLevel: Int? = null,
) {
  companion object {
    /**
     * From Android's battery broadcast: how it's plugged in (0 is not at all), its level out of its scale, and whether there's
     * a battery. Whatever doesn't make sense counts as unknown.
     */
    fun of(plugged: Int, level: Int, scale: Int, isPresent: Boolean = true): PowerState {
      if (!isPresent) return PowerState(hasBattery = false, isOnBattery = false)
      val percent = if (level >= 0 && scale > 0) (level * 100 / scale).coerceIn(0, 100) else null
      return PowerState(hasBattery = true, isOnBattery = plugged == 0, batteryLevel = percent)
    }
  }
}

/** The battery, read once for the whole app from Android's broadcast, which comes whenever anything about it changes. */
object Power {
  @Volatile private var current: MutableStateFlow<PowerState>? = null

  fun state(context: Context): StateFlow<PowerState> {
    current?.let { return it }
    return synchronized(this) {
      current ?: MutableStateFlow(PowerState()).also { flow ->
        val receiver = object : BroadcastReceiver() {
          override fun onReceive(context: Context, intent: Intent) { flow.value = read(intent) }
        }
        // The broadcast stays, so registering answers at once with how the battery is now.
        ContextCompat.registerReceiver(context.applicationContext, receiver, IntentFilter(Intent.ACTION_BATTERY_CHANGED), ContextCompat.RECEIVER_NOT_EXPORTED)
          ?.let { flow.value = read(it) }
        current = flow
      }
    }
  }

  private fun read(intent: Intent) = PowerState.of(
    intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0), intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1),
    intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1), intent.getBooleanExtra(BatteryManager.EXTRA_PRESENT, true),
  )
}
