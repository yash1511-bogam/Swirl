package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable

/** An upload that was begun at a service and never finished. The service keeps its parts until it's removed. What's needed to remove it stays in the engine. */
@Serializable
data class UnfinishedUpload(
  val id: String,
  /** "s3", "azure" or "webdav". */
  val kind: String = "",
  val path: String = "",
  val name: String = "",
  /** Seconds since 1970, where it's known. */
  val started: Double? = null,
  /** How many bytes the service keeps of it, where it says. Of very large ones, at least that many. */
  val stored: Long? = null,
  val isAtLeast: Boolean = false,
  /** When the service drops it by itself, in seconds since 1970. */
  val expires: Double? = null,
  /** Swirl began it. One that's only found at the service may be another app's, which may still be on its way. */
  val isSwirls: Boolean = false,
  val isRemoving: Boolean = false,
)

/** What's known of one connection's unfinished uploads. */
@Serializable
data class UnfinishedLook(
  val uploads: List<UnfinishedUpload> = emptyList(),
  val isLooking: Boolean = false,
  /** Whether the service was asked, and listed all it has. */
  val isAsked: Boolean = false,
  val isComplete: Boolean = false,
  val problem: String? = null,
)

/** The `unfinished` event: the connections whose services keep unfinished uploads, by their id, and the one whose list is open. */
@Serializable
data class UnfinishedState(val accounts: Map<String, UnfinishedLook> = emptyMap(), val reviewing: String? = null) {
  /** Whether the service of a connection keeps unfinished uploads that Swirl can find. */
  fun canTidy(account: String) = accounts.containsKey(account)

  /** Whether there's something to show for a connection. */
  fun shows(account: String): Boolean {
    val look = accounts[account] ?: return false
    return look.uploads.isNotEmpty() || look.isLooking || look.problem != null || reviewing == account
  }
}
