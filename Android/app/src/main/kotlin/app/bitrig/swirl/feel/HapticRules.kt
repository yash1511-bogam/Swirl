package app.bitrig.swirl.feel

import kotlinx.serialization.Serializable

/** The kinds that can be turned off one by one in Settings. */
@Serializable
enum class HapticKind { Controls, Gestures, Results }

@Serializable
enum class HapticStrength(val scale: Float) { Subtle(0.55f), Standard(0.85f), Strong(1f) }

/** What touching things can feel like. The table in Docs/MOBILE.md says when each one happens. */
enum class Haptic(val kind: HapticKind) {
  /** Another tab, segment, chip or filter. */
  Select(HapticKind.Controls),
  /** A slider or a time passes one of its steps. */
  Step(HapticKind.Controls),
  SwitchOn(HapticKind.Controls),
  SwitchOff(HapticKind.Controls),

  /** Letting go now would do something, and then it wouldn't any more. */
  Arm(HapticKind.Gestures),
  Disarm(HapticKind.Gestures),
  /** Something comes loose and is in the hand. */
  Lift(HapticKind.Gestures),
  /** Rows change places. */
  Swap(HapticKind.Gestures),
  /** Something with weight comes to rest. */
  Land(HapticKind.Gestures),

  Success(HapticKind.Results),
  /** Something that can't be undone is about to happen. */
  Warning(HapticKind.Results),
  Failure(HapticKind.Results),
}

@Serializable
data class HapticSettings(
  val isOn: Boolean = true,
  val strength: HapticStrength = HapticStrength.Standard,
  val controls: Boolean = true,
  val gestures: Boolean = true,
  val results: Boolean = true,
) {
  fun has(kind: HapticKind) = when (kind) {
    HapticKind.Controls -> controls
    HapticKind.Gestures -> gestures
    HapticKind.Results -> results
  }

  fun with(kind: HapticKind, isOn: Boolean) = when (kind) {
    HapticKind.Controls -> copy(controls = isOn)
    HapticKind.Gestures -> copy(gestures = isOn)
    HapticKind.Results -> copy(results = isOn)
  }
}

/** One push of the motor. @property wait How long after the one before, in milliseconds. */
data class Pulse(val wait: Long, val length: Long, val power: Float)

/**
 * The same as plain pushes, for motors that know no clicks of their own.
 * @param canVary Whether the motor can be softer. One that can't is on for longer instead, and never too short to be felt.
 */
fun Haptic.pulses(strength: Float, canVary: Boolean): List<Pulse> = when (this) {
  Haptic.Step -> listOf(Pulse(0, 10, 0.6f))
  Haptic.Select, Haptic.Swap -> listOf(Pulse(0, 12, 0.7f))
  Haptic.SwitchOn -> listOf(Pulse(0, 14, 0.8f))
  Haptic.SwitchOff, Haptic.Disarm -> listOf(Pulse(0, 10, 0.6f))
  Haptic.Arm, Haptic.Lift -> listOf(Pulse(0, 18, 0.85f))
  Haptic.Land -> listOf(Pulse(0, 26, 1f))
  Haptic.Success -> listOf(Pulse(0, 14, 0.7f), Pulse(90, 22, 1f))
  Haptic.Warning -> listOf(Pulse(0, 24, 1f), Pulse(120, 20, 0.7f))
  Haptic.Failure -> listOf(Pulse(0, 20, 1f), Pulse(70, 20, 1f), Pulse(70, 32, 1f))
}.map {
  if (canVary) it.copy(power = (it.power * strength).coerceIn(0.3f, 1f))
  else it.copy(length = (it.length * (0.8f + strength)).toLong().coerceAtLeast(20), power = 1f)
}

/** Decides what's really played, without knowing how. One for the whole app, so every screen counts as the same hand. */
class HapticRules {
  private var lastTime = Long.MIN_VALUE / 2
  private var lastResult: Haptic? = null
  private var lastResultTime = Long.MIN_VALUE / 2

  /**
   * @param now In milliseconds.
   * @param weight How heavy it is compared to others of its kind, 0 to 1.
   * @return How strong it is, or null for nothing.
   */
  fun decide(haptic: Haptic, settings: HapticSettings, isInFront: Boolean, now: Long, weight: Float = 1f): Float? {
    if (!settings.isOn || !settings.has(haptic.kind) || !isInFront) return null
    val isResult = haptic.kind == HapticKind.Results
    if (isResult) {
      // Several things that finish together are felt once, unless something worse comes after.
      val before = lastResult
      if (before != null && now - lastResultTime < TOGETHER && haptic.ordinal <= before.ordinal) return null
    } else if (now - lastTime < ONE_TOUCH) {
      // One touch gives one answer: what came first was closest to the finger.
      return null
    }
    lastTime = now
    if (isResult) {
      lastResult = haptic
      lastResultTime = now
    }
    return (settings.strength.scale * weight).coerceIn(0.05f, 1f)
  }

  companion object {
    const val TOGETHER = 1_200L
    const val ONE_TOUCH = 35L
  }
}
