package app.bitrig.swirl.feel

import android.content.Context
import android.media.AudioAttributes
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.VibrationEffect.Composition
import android.os.Vibrator
import android.os.VibratorManager
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.annotation.RequiresApi

/** One click of a composed effect, and how long it waits after the one before. */
private class Beat(val primitive: Int, val scale: Float, val delay: Int = 0)

/**
 * Plays haptics with the motor's own clicks and thuds, at the strength that was chosen. Motors that don't have
 * those play the closest effect of their own, and otherwise the view asks Android for one. All of them count as
 * touch feedback, so the phone's own setting for that always wins.
 */
class HapticPlayer(private val vibrator: Vibrator) {
  fun play(haptic: Haptic, strength: Float, view: View?) {
    val composed = if (Build.VERSION.SDK_INT >= 30) composed(haptic, strength) else null
    val effect = composed ?: predefined(haptic, strength)
    if (effect == null) {
      view?.performHapticFeedback(constant(haptic))
      return
    }
    if (Build.VERSION.SDK_INT >= 33) vibrator.vibrate(effect, VibrationAttributes.createForUsage(VibrationAttributes.USAGE_TOUCH))
    else {
      @Suppress("DEPRECATION") // Its successor starts with version 33. This usage follows the setting for touch feedback.
      vibrator.vibrate(effect, AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ASSISTANCE_SONIFICATION).build())
    }
  }

  @RequiresApi(30)
  private fun composed(haptic: Haptic, strength: Float): VibrationEffect? {
    val click = Composition.PRIMITIVE_CLICK
    val tick = Composition.PRIMITIVE_TICK
    // Heavier and softer ones came with version 31.
    val thud = if (Build.VERSION.SDK_INT >= 31) Composition.PRIMITIVE_THUD else click
    val low = if (Build.VERSION.SDK_INT >= 31) Composition.PRIMITIVE_LOW_TICK else tick
    val beats = when (haptic) {
      Haptic.Select -> listOf(Beat(tick, 0.8f))
      Haptic.Step -> listOf(Beat(low, 0.7f))
      Haptic.SwitchOn -> listOf(Beat(tick, 1f))
      Haptic.SwitchOff -> listOf(Beat(tick, 0.6f))
      Haptic.Arm -> listOf(Beat(click, 0.9f))
      Haptic.Disarm -> listOf(Beat(tick, 0.6f))
      Haptic.Lift -> listOf(Beat(Composition.PRIMITIVE_QUICK_RISE, 0.5f), Beat(tick, 0.8f))
      Haptic.Swap -> listOf(Beat(tick, 0.7f))
      Haptic.Land -> listOf(Beat(thud, 0.8f))
      Haptic.Success -> listOf(Beat(tick, 0.7f), Beat(click, 1f, 90))
      Haptic.Warning -> listOf(Beat(click, 0.9f), Beat(click, 0.6f, 140))
      Haptic.Failure -> listOf(Beat(click, 1f), Beat(click, 1f, 70), Beat(thud, 0.9f, 70))
    }
    if (!vibrator.areAllPrimitivesSupported(*beats.map { it.primitive }.distinct().toIntArray())) return null
    val composition = VibrationEffect.startComposition()
    beats.forEach { composition.addPrimitive(it.primitive, (it.scale * strength).coerceIn(0.05f, 1f), it.delay) }
    return composition.compose()
  }

  /** These have no strength of their own, so a stronger or softer one stands in. */
  private fun predefined(haptic: Haptic, strength: Float): VibrationEffect? {
    val level = when (haptic) {
      Haptic.Step, Haptic.Select, Haptic.SwitchOff, Haptic.Disarm, Haptic.Swap -> 0
      Haptic.SwitchOn, Haptic.Arm, Haptic.Lift -> 1
      Haptic.Land -> 2
      Haptic.Success, Haptic.Warning, Haptic.Failure -> return known(VibrationEffect.EFFECT_DOUBLE_CLICK)
    } + if (strength < 0.5f) -1 else if (strength > 0.9f) 1 else 0
    return known(when {
      level <= 0 -> VibrationEffect.EFFECT_TICK
      level == 1 -> VibrationEffect.EFFECT_CLICK
      else -> VibrationEffect.EFFECT_HEAVY_CLICK
    })
  }

  private fun known(effect: Int): VibrationEffect? =
    if (Build.VERSION.SDK_INT >= 30 && vibrator.areEffectsSupported(effect).first() == Vibrator.VIBRATION_EFFECT_SUPPORT_NO) null else VibrationEffect.createPredefined(effect)

  private fun constant(haptic: Haptic): Int = when (haptic) {
    Haptic.Select, Haptic.Swap -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.SEGMENT_TICK else HapticFeedbackConstants.CLOCK_TICK
    Haptic.Step -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.SEGMENT_FREQUENT_TICK else HapticFeedbackConstants.CLOCK_TICK
    Haptic.SwitchOn -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.TOGGLE_ON else HapticFeedbackConstants.CONTEXT_CLICK
    Haptic.SwitchOff -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.TOGGLE_OFF else HapticFeedbackConstants.CLOCK_TICK
    Haptic.Arm -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.GESTURE_THRESHOLD_ACTIVATE else HapticFeedbackConstants.CONTEXT_CLICK
    Haptic.Disarm -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.GESTURE_THRESHOLD_DEACTIVATE else HapticFeedbackConstants.CLOCK_TICK
    Haptic.Lift -> if (Build.VERSION.SDK_INT >= 34) HapticFeedbackConstants.DRAG_START else HapticFeedbackConstants.LONG_PRESS
    Haptic.Land -> if (Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.GESTURE_END else HapticFeedbackConstants.VIRTUAL_KEY
    Haptic.Success -> if (Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.CONFIRM else HapticFeedbackConstants.VIRTUAL_KEY
    Haptic.Warning -> HapticFeedbackConstants.LONG_PRESS
    Haptic.Failure -> if (Build.VERSION.SDK_INT >= 30) HapticFeedbackConstants.REJECT else HapticFeedbackConstants.LONG_PRESS
  }

  companion object {
    /** The phone's motor, or null where there is none, as on many tablets. */
    fun of(context: Context): HapticPlayer? {
      val vibrator = if (Build.VERSION.SDK_INT >= 31) context.getSystemService(VibratorManager::class.java)?.defaultVibrator
      else @Suppress("DEPRECATION") context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
      return vibrator?.takeIf { it.hasVibrator() }?.let(::HapticPlayer)
    }
  }
}
