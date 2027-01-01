package app.bitrig.swirl.service

import androidx.annotation.StringRes
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.WorkState
import app.bitrig.swirl.store.EngineSettings

/** Whether the processor and Wi-Fi are kept awake while the screen is off, as `KeepAwake` decides it on the other devices. */
object Awake {
  /** The setting's values, as the engine saves them: while data moves, also while seeding, or never. */
  const val TRANSFERRING = "transferring"
  const val SEEDING = "seeding"
  const val NEVER = "never"
  val choices = listOf(TRANSFERRING, SEEDING, NEVER)

  /** On battery, kept awake only while more than this is left, in percent: 0 is down to the end, 100 never. */
  val batteryLevels = listOf(0, 10, 20, 50, 100)
  const val STANDARD_BATTERY_LEVEL = 20

  fun holds(work: WorkState, settings: EngineSettings, power: PowerState): Boolean = holds(work, settings.keepAwake, power, settings.keepAwakeBatteryLevel)

  /** A choice that a newer engine knows and this app doesn't counts as the standard one. */
  fun holds(work: WorkState, choice: String, power: PowerState, minimum: Int): Boolean {
    val isWanted = when (choice) {
      NEVER -> false
      SEEDING -> work.isMoving || work.isSeeding
      else -> work.isMoving
    }
    if (!isWanted || !power.isOnBattery) return isWanted
    // Without a level, only someone who doesn't mind how far it runs down gets it.
    val level = power.batteryLevel ?: return minimum <= 0
    return level > minimum
  }

  /** The offered level nearest to one that was saved, so that a choice is always shown. */
  fun batteryLevel(near: Int) = batteryLevels.minBy { kotlin.math.abs(it - near) }

  @StringRes
  fun name(choice: String) = when (choice) {
    SEEDING -> R.string.keep_awake_seeding
    NEVER -> R.string.never
    else -> R.string.keep_awake_transferring
  }
}
