package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * Seeding from the cloud: `CloudSeedingSettings` in the engine, which keeps it as the setting "cloudSeeding". Transfers to
 * the cloud go on sharing their files from there once they arrived, until their seeding goals are reached. Docs/MOBILE.md
 * describes it.
 */
@Serializable
data class CloudSeedingSettings(
  val version: Int = 1,
  /** Off unless the person turns it on: services may charge for reading, and it goes through the connection twice. */
  val isOn: Boolean = false,
  /** The most that's read from one cloud connection in a calendar month, in bytes, or 0 for no limit. */
  val monthlyLimit: Long = STANDARD_LIMIT,
) {
  companion object {
    const val STANDARD_LIMIT = 20_000_000_000L
    val monthlyLimits = listOf(1L, 5L, 10L, 20L, 50L, 100L, 200L, 500L, 1000L).map { it * 1_000_000_000L }
  }
}

/** What a transfer to the cloud shares with others: a transfer's `cloudSeeding`. */
@Serializable
data class CloudSeedingStatus(
  /** It seeds from the cloud once its files arrived: the setting is on, and its place can be read. */
  val isOn: Boolean = false,
  val canRead: Boolean = true,
  /** Pieces peers are offered now, of how many the torrent has, and how many of those wait on this device. */
  val offered: Int = 0,
  val pieces: Int = 0,
  val fromDevice: Int = 0,
  /** What was read from its cloud connection this month, and the limit, if there is one. */
  val readThisMonth: Long = 0,
  val monthlyLimit: Long? = null,
  /** Files that changed or were removed there. Their pieces aren't offered. */
  val changedFiles: Int = 0,
  /** Why it shares less than it could, in the person's language. */
  val notice: String? = null,
)

/** What seeding from the cloud would read from the services now, from `cloudSeeding.estimate`, said before it's turned on. */
@Serializable
data class CloudSeedingEstimate(
  val transfers: Int = 0,
  val size: Long = 0,
  /** About what reaching their seeding goals reads, what they gave back already not counted. */
  val reading: Long = 0,
  /** The most the upload limit lets through in thirty days, if there is one. */
  val monthAtUploadLimit: Long? = null,
)
