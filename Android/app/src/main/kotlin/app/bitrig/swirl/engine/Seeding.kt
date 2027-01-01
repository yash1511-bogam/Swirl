package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** What the automatic upload speed does now, as the engine says it. Speeds are bytes a second. */
@Serializable
data class UploadSpeed(
  /** What uploads are held to now, or null while they may go as fast as the line and the limits allow. */
  val limit: Long? = null,
  /** The upload speed that slowed downloads down the last time, while that's remembered. */
  val hurtsAt: Long? = null,
  /** Uploads are held back for a few seconds to see whether downloads get faster. */
  val isTesting: Boolean = false,
)
