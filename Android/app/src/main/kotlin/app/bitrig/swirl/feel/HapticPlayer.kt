package app.bitrig.swirl.feel

import android.content.Context
import android.media.AudioAttributes
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.VibrationEffect.Composition
import android.os.Vibrator
import android.os.VibratorManager
import androidx.annotation.RequiresApi

/** One click of a composed effect, and how long it waits after the one before. */
private class Beat(val primitive: Int, val scale: Float, val delay: Int = 0)

/**
 * Plays haptics with the motor's own clicks and thuds, at the strength that was chosen. Motors that don't have those play the closest
 * effect of their own, and the rest a plain push, so that no phone with a motor stays still.
 *
 * It doesn't count as the phone's touch feedback, which many phones have off and which would silence all of it without a word. Swirl has
 * a setting of its own for this, right at the start.
 */
class HapticPlayer(private val vibrator: Vibrator) {
  fun play(haptic: Haptic, strength: Float) {
    val composed = if (Build.VERSION.SDK_INT >= 30) composed(haptic, strength) else null
    val effect = composed ?: predefined(haptic, strength) ?: plain(haptic, strength)
    if (Build.VERSION.SDK_INT >= 33) vibrator.vibrate(effect, VibrationAttributes.createForUsage(VibrationAttributes.USAGE_MEDIA))
    else {
      @Suppress("DEPRECATION") // Its successor starts with version 33.
      vibrator.vibrate(effect, AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_GAME).build())
    }
  }

  @RequiresApi(30)
  private fun composed(haptic: Haptic, strength: Float): VibrationEffect? {
    val click = Composition.PRIMITIVE_CLICK
    // The strongest ones are clicks, since a tick can't get any heavier.
    val tick = if (strength > 0.9f) click else Composition.PRIMITIVE_TICK
    // A heavier one came with version 31.
    val thud = if (Build.VERSION.SDK_INT >= 31) Composition.PRIMITIVE_THUD else click
    val beats = when (haptic) {
      Haptic.Select -> listOf(Beat(tick, 0.9f))
      Haptic.Step -> listOf(Beat(tick, 0.8f))
      Haptic.SwitchOn -> listOf(Beat(tick, 1f))
      Haptic.SwitchOff -> listOf(Beat(tick, 0.7f))
      Haptic.Arm -> listOf(Beat(click, 0.9f))
      Haptic.Disarm -> listOf(Beat(tick, 0.7f))
      Haptic.Lift -> listOf(Beat(Composition.PRIMITIVE_QUICK_RISE, 0.5f), Beat(tick, 0.8f))
      Haptic.Swap -> listOf(Beat(tick, 0.8f))
      Haptic.Land -> listOf(Beat(thud, 0.8f))
      Haptic.Success -> listOf(Beat(tick, 0.7f), Beat(click, 1f, 90))
      Haptic.Warning -> listOf(Beat(click, 0.9f), Beat(click, 0.6f, 140))
      Haptic.Failure -> listOf(Beat(click, 1f), Beat(click, 1f, 70), Beat(thud, 0.9f, 70))
    }
    if (!vibrator.areAllPrimitivesSupported(*beats.map { it.primitive }.distinct().toIntArray())) return null
    val composition = VibrationEffect.startComposition()
    beats.forEach { composition.addPrimitive(it.primitive, (it.scale * strength).coerceIn(0.2f, 1f), it.delay) }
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

  /** Only what the motor says it has. Some say nothing, and then Android's own stand-in may be too soft to notice. */
  private fun known(effect: Int): VibrationEffect? =
    if (Build.VERSION.SDK_INT >= 30 && vibrator.areEffectsSupported(effect).first() != Vibrator.VIBRATION_EFFECT_SUPPORT_YES) null else VibrationEffect.createPredefined(effect)

  private fun plain(haptic: Haptic, strength: Float): VibrationEffect {
    val pulses = haptic.pulses(strength, vibrator.hasAmplitudeControl())
    return VibrationEffect.createWaveform(
      pulses.flatMap { listOf(it.wait, it.length) }.toLongArray(), pulses.flatMap { listOf(0, (it.power * 255).toInt().coerceIn(1, 255)) }.toIntArray(), -1)
  }

  companion object {
    /** The phone's motor, or null where there is none, as on many tablets. */
    fun of(context: Context): HapticPlayer? {
      val vibrator = if (Build.VERSION.SDK_INT >= 31) context.getSystemService(VibratorManager::class.java)?.defaultVibrator
      else context.getSystemService(Vibrator::class.java)
      return vibrator?.takeIf { it.hasVibrator() }?.let(::HapticPlayer)
    }
  }
}
