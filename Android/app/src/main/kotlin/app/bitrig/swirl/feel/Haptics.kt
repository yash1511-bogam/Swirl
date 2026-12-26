package app.bitrig.swirl.feel

import android.os.SystemClock
import android.view.View
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner

/** Everything that can be felt goes through here, and `HapticRules` has the last word. */
class Haptics(private val view: View?, private val player: HapticPlayer?, private val settings: () -> HapticSettings, private val isInFront: () -> Boolean) : HapticFeedback {
  /** Whether there's a motor at all. */
  val isAvailable get() = player != null

  fun play(haptic: Haptic, weight: Float = 1f) {
    val strength = rules.decide(haptic, settings(), isInFront(), SystemClock.uptimeMillis(), weight) ?: return
    player?.play(haptic, strength, view)
  }

  /** Plays it even if its kind is turned off, for trying it in Settings. */
  fun tryOut(haptic: Haptic, strength: HapticStrength = settings().strength) {
    if (settings().isOn && isInFront()) player?.play(haptic, strength.scale, view)
  }

  fun select() = play(Haptic.Select)
  fun step() = play(Haptic.Step)
  fun switched(on: Boolean) = play(if (on) Haptic.SwitchOn else Haptic.SwitchOff)
  fun armed() = play(Haptic.Arm)
  fun disarmed() = play(Haptic.Disarm)
  fun lift() = play(Haptic.Lift)
  fun swap() = play(Haptic.Swap)
  fun land(weight: Float = 1f) = play(Haptic.Land, weight)
  fun success() = play(Haptic.Success)
  fun warning() = play(Haptic.Warning)
  fun failure() = play(Haptic.Failure)

  /** What Compose and Material play by themselves, such as when something is held. It follows the same settings. */
  override fun performHapticFeedback(hapticFeedbackType: HapticFeedbackType) = when (hapticFeedbackType) {
    HapticFeedbackType.LongPress -> lift()
    HapticFeedbackType.TextHandleMove, HapticFeedbackType.SegmentTick, HapticFeedbackType.SegmentFrequentTick -> step()
    HapticFeedbackType.ToggleOn -> switched(true)
    HapticFeedbackType.ToggleOff -> switched(false)
    HapticFeedbackType.GestureThresholdActivate -> armed()
    HapticFeedbackType.Confirm -> success()
    HapticFeedbackType.Reject -> failure()
    else -> select()
  }

  private companion object {
    val rules = HapticRules()
  }
}

val LocalHaptics = staticCompositionLocalOf { Haptics(null, null, { HapticSettings(isOn = false) }, { false }) }

/** @param settings Asked every time, so that turning them on can be felt right away. */
@Composable
fun rememberHaptics(settings: () -> HapticSettings): Haptics {
  val view = LocalView.current
  val lifecycle = LocalLifecycleOwner.current.lifecycle
  val current by rememberUpdatedState(settings)
  return remember(view, lifecycle) { Haptics(view, HapticPlayer.of(view.context), { current() }, { lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) }) }
}
