package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * Trackers on the Advanced page, the engine's `TrackerSettings` as `trackers` in the settings: extra trackers for new public
 * transfers, the address their list is fetched from every day, and whether trackers are asked about paused transfers.
 */
@Serializable
data class TrackerSettings(
  val addsExtraTrackers: Boolean = false,
  val extraTrackers: List<String> = emptyList(),
  val listAddress: String = "",
  // Off until the person turns it on: trackers learn that this phone still has its paused transfers.
  val asksAboutStopped: Boolean = false,
)

/** The list fetched from `TrackerSettings.listAddress`, and how that went. `problem` is in the person's language. */
@Serializable
data class ExtraTrackerList(
  val address: String = "",
  val trackers: List<String> = emptyList(),
  val updated: Double? = null,
  val tried: Double? = null,
  val problem: String? = null,
)

/** What a tracker's address looks like, roughly: the engine checks it properly. */
private val looksLikeTracker = Regex("^(https?|udp)://[^\\s/]+.*", RegexOption.IGNORE_CASE)

/** The addresses in what someone typed or pasted: one on each line, or apart by spaces or commas, each once. */
fun trackerAddresses(text: String): List<String> =
  text.split(Regex("[\\s,]+")).filter { looksLikeTracker.matches(it) }.distinctBy { it.lowercase() }.take(200)
