package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** A check of a transfer's local data that's under way or paused, as the engine says it (D2). */
@Serializable
data class CheckStatus(
  /** "full", "recovery" after an interruption, or "regular" for a finished download that goes on seeding. */
  val kind: String = "full",
  /** From 0 to 1. */
  val progress: Double = 0.0,
  /** Seconds left at the speed of the last moments, while it runs and that's known. */
  val remaining: Double? = null,
  /** Bytes read each second lately. */
  val rate: Double? = null,
  /** The person paused it. It goes on from where it got to, also after the app was closed. */
  val isPaused: Boolean = false,
  /** It waits for another check on the same drive, or for the device to cool down or be charged. */
  val isWaiting: Boolean = false,
) {
  /** Whether nothing is downloaded or uploaded until it's done. */
  val holdsTransfer get() = kind != "regular"
}
