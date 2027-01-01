package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * How downloads are written to disk: `DiskSettings` in the engine, which keeps it as the setting "disk". Docs/MOBILE.md
 * describes it.
 */
@Serializable
data class DiskSettings(
  /** "off", "quick" or "full". */
  val reservation: String = "quick",
  /** What stays free on every drive, in bytes. */
  val reserve: Long = 1L shl 30,
  /** Where unfinished downloads wait, if not in their own folder. */
  val unfinishedFolder: String? = null,
  /** What files that aren't complete end in, such as ".part". */
  val partEnding: String? = null,
) {
  companion object {
    const val PART_ENDING = ".part"
    val reservations = listOf("off", "quick", "full")
    val reserveChoices = listOf(0L, 256L shl 20, 512L shl 20, 1L shl 30, 2L shl 30, 5L shl 30, 10L shl 30, 20L shl 30)
  }
}
