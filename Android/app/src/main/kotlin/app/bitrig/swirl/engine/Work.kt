package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * What really moves, from the engine's `work` event: torrents that get or give data or are being checked, with patience for
 * short breaks, video, audio and uploads to the cloud, folders kept in step, archives being unpacked, files being moved and
 * changes to many transfers. Seeding that nobody takes anything from, and downloads that only wait, aren't in `moving`.
 */
@Serializable
data class WorkState(
  /** "download", "upload", "check", "media", "cloud", "web", "sync", "unpack", "move" or "batch". Kinds that a newer engine knows count, too. */
  val moving: List<String> = emptyList(),
  /** Torrents are offered to others, whether or not anyone takes them. */
  val isSeeding: Boolean = false,
) {
  val isMoving get() = moving.isNotEmpty()

  /**
   * Something moves that the transfer service's state doesn't show: folders kept in step, unpacking, moves, batches, or a kind
   * that a newer engine knows. Uploads and web downloads may go on in jobs of their own instead.
   */
  val isWorkingBeyondTransfers get() = moving.any { it !in transferKinds }
}

/** The kinds that the service's state shows by itself: torrents, video and audio, uploads and web downloads. */
private val transferKinds = setOf("download", "upload", "check", "media", "cloud", "web")
