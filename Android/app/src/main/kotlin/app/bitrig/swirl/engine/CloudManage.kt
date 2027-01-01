package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** One of the choices the engine offers, with its name in the person's language. */
@Serializable
data class NamedChoice(val id: String = "", val title: String = "")

/** What a connection's service can do besides keeping files, from `cloud.capabilities`, and how long its links can last. */
@Serializable
data class CloudCapabilities(val capabilities: List<String> = emptyList(), val linkLifetimes: List<NamedChoice> = emptyList()) {
  val canRename get() = "rename" in capabilities
  val canMove get() = "move" in capabilities
  val canSearch get() = "search" in capabilities
  val canShare get() = "share" in capabilities
  val canShareFolders get() = "shareFolders" in capabilities
  val hasSpace get() = "space" in capabilities
}

/** How much room a storage has, where the service says. `summary` is in the engine's words. */
@Serializable
data class CloudSpace(val total: Long? = null, val used: Long? = null, val available: Long? = null, val free: Long? = null, val summary: String? = null)

@Serializable
data class CloudLink(val url: String = "")

/** How a copy went: copied at the service, or files that go through this device as uploads. */
@Serializable
data class CopyOutcome(val atService: Int = 0, val queued: Int = 0)

/** One step of a plan: its path, why in the engine's words, and the reason's name (`SyncStep.Reason`) where there is one. */
@Serializable
data class SyncStepInfo(val path: String = "", val explanation: String = "", val reason: String? = null)

/** What a sync would do. Each list has its first steps, and the counts say how many there are. */
@Serializable
data class SyncPlanInfo(
  val copies: List<SyncStepInfo> = emptyList(),
  val copyCount: Int = 0,
  val replacements: List<SyncStepInfo> = emptyList(),
  val replacementCount: Int = 0,
  val deletions: List<SyncStepInfo> = emptyList(),
  val deletionCount: Int = 0,
  val left: List<SyncStepInfo> = emptyList(),
  val leftCount: Int = 0,
  val unchanged: Int = 0,
  val bytes: Long = 0,
  val hasWork: Boolean = false,
  /** "To copy: 12 MB", in the engine's words. */
  val total: String = "",
)

@Serializable
data class SyncProgressInfo(val done: Int = 0, val total: Int = 0, val bytes: Long = 0, val totalBytes: Long = 0, val current: String? = null) {
  val fraction: Float
    get() = when {
      totalBytes > 0 -> (bytes.toFloat() / totalBytes).coerceIn(0f, 1f)
      total > 0 -> done.toFloat() / total
      else -> 0f
    }
}

/** A folder on this device kept in step with a cloud folder, in one direction. */
@Serializable
data class SyncPairInfo(
  val id: String,
  val folder: String = "",
  val name: String = "",
  val location: CloudLocation = CloudLocation(""),
  /** "upload": from this device to the cloud. "download": the other way. */
  val direction: String = "upload",
  val replacesChanged: Boolean = false,
  val mirrorsDeletions: Boolean = false,
  val includesHidden: Boolean = false,
  /** "manual", "hourly", "everySixHours" or "daily". */
  val schedule: String = "manual",
  val lastRun: Double? = null,
  val lastResult: String? = null,
  val lastFailed: Boolean = false,
  val isRunning: Boolean = false,
  val isPlanning: Boolean = false,
  val problem: String? = null,
  val deletesToTrash: Boolean = false,
  val progress: SyncProgressInfo? = null,
  val plan: SyncPlanInfo? = null,
) {
  val isUpload get() = direction == "upload"
}

/** The `sync` event. */
@Serializable
data class SyncState(
  val pairs: List<SyncPairInfo> = emptyList(),
  val hasTrash: Boolean = false,
  val directions: List<NamedChoice> = emptyList(),
  val schedules: List<NamedChoice> = emptyList(),
)
