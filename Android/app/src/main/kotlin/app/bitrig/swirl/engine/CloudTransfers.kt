package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/**
 * The buffer between downloading and uploading to the cloud, and the limit for uploads there: `CloudTransferSettings`
 * in the engine, which keeps it as the setting "cloudTransfers". Docs/MOBILE.md describes it.
 */
@Serializable
data class CloudTransferSettings(
  /** "off", "automatic" or "size". */
  val buffer: String = "automatic",
  /** How large the buffer may be with "size", in bytes. */
  val size: Long = 2L shl 30,
  /** Bytes per second for everything that goes to the cloud together, or null for no limit. */
  val uploadLimit: Int? = null,
) {
  companion object {
    val buffers = listOf("off", "automatic", "size")
    val sizes = listOf(256L shl 20, 512L shl 20, 1L shl 30, 2L shl 30, 5L shl 30, 10L shl 30, 20L shl 30, 50L shl 30)
    val uploadLimits = listOf(128 shl 10, 256 shl 10, 512 shl 10, 1 shl 20, 2 shl 20, 5 shl 20, 10 shl 20, 25 shl 20, 50 shl 20)
  }
}

/** How far a transfer's files got on their way to the cloud, next to its download: a transfer's `sending`. */
@Serializable
data class SendingProgress(
  /** What arrived at every place it goes to, of the wanted files. */
  val sentSize: Long = 0,
  val totalSize: Long = 0,
  /** Bytes per second that reach the cloud now. */
  val rate: Double = 0.0,
  /** Seconds the upload still takes at this speed, if it moves. */
  val eta: Double? = null,
  /** How many places the files go to, the copy on this device not counted. */
  val places: Int = 1,
  /** A copy stays on this device, and the cloud gets its copy from there. */
  val keepsCopy: Boolean = false,
  /** Checked pieces waiting for the upload, and how much may wait. */
  val waiting: Long = 0,
  val capacity: Long = 0,
  /** The buffer on this device, if there is one. */
  val bufferSize: Long? = null,
  /** Bytes per second the download is held to so that it follows the upload. */
  val pace: Int? = null,
  /** "temporary", "full", "rights", "lost" or "permanent", while something keeps it from going on. */
  val problem: String? = null,
  /** When it's tried again, in seconds since 1970. */
  val retryAt: Double? = null,
) {
  val progress get() = if (totalSize > 0) (sentSize.toDouble() / totalSize).coerceIn(0.0, 1.0) else 1.0
}
