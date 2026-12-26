package app.bitrig.swirl.feel

import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.view.HapticFeedbackConstants as Feedback
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalView

/** What touching things feels like. Each one matches something that happens, and none is only decoration. */
class Haptics(private val view: View?, private val isOn: Boolean) {
  private val vibrator: Vibrator? by lazy {
    val context = view?.context ?: return@lazy null
    if (Build.VERSION.SDK_INT >= 31) context.getSystemService(VibratorManager::class.java).defaultVibrator
    else context.getSystemService(Vibrator::class.java)
  }

  private fun give(constant: Int) {
    if (isOn) view?.performHapticFeedback(constant)
  }

  /** Passing one of many small steps: a slider's stop, a row while selecting. */
  fun tick() = give(if (Build.VERSION.SDK_INT >= 34) Feedback.SEGMENT_FREQUENT_TICK else Feedback.CLOCK_TICK)

  /** Landing on another choice, such as a tab. */
  fun click() = give(if (Build.VERSION.SDK_INT >= 34) Feedback.SEGMENT_TICK else Feedback.CONTEXT_CLICK)

  /** Letting go now would do something. */
  fun armed() = give(if (Build.VERSION.SDK_INT >= 34) Feedback.GESTURE_THRESHOLD_ACTIVATE else Feedback.CONTEXT_CLICK)

  /** Letting go now wouldn't do it any more. */
  fun disarmed() = give(if (Build.VERSION.SDK_INT >= 34) Feedback.GESTURE_THRESHOLD_DEACTIVATE else Feedback.CLOCK_TICK)

  /** Something comes loose and is in the hand now. */
  fun lift() = give(if (Build.VERSION.SDK_INT >= 34) Feedback.DRAG_START else Feedback.LONG_PRESS)

  fun switched(on: Boolean) = give(
    if (Build.VERSION.SDK_INT >= 34) (if (on) Feedback.TOGGLE_ON else Feedback.TOGGLE_OFF) else Feedback.CONTEXT_CLICK)

  fun success() = give(if (Build.VERSION.SDK_INT >= 30) Feedback.CONFIRM else Feedback.VIRTUAL_KEY)
  fun failure() = give(if (Build.VERSION.SDK_INT >= 30) Feedback.REJECT else Feedback.LONG_PRESS)

  /** Something with weight comes to rest. */
  fun land(strength: Float = 0.6f) {
    if (!isOn) return
    val motor = vibrator
    if (Build.VERSION.SDK_INT >= 31 && motor?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_THUD) == true) {
      motor.vibrate(VibrationEffect.startComposition().addPrimitive(VibrationEffect.Composition.PRIMITIVE_THUD, strength.coerceIn(0.05f, 1f)).compose())
    } else {
      give(Feedback.VIRTUAL_KEY)
    }
  }
}

val LocalHaptics = staticCompositionLocalOf { Haptics(null, false) }

@Composable
fun rememberHaptics(isOn: Boolean): Haptics {
  val view = LocalView.current
  return remember(view, isOn) { Haptics(view, isOn) }
}
