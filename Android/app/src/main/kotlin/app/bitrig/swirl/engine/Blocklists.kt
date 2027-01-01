package app.bitrig.swirl.engine

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/** One blocklist the person chose: from an address on the web, which loads again when it's due, or an imported file when `url` is null. */
@Serializable
data class BlocklistSource(val id: String, val name: String = "", val url: String? = null, val isEnabled: Boolean = true) {
  val isImported get() = url == null
}

/**
 * The `blocklists` setting: the lists, how often those from the web load again (0 is only by hand), whether trackers and web
 * seeds are checked too, and whether clients that only take are banned for what they do. The names are those of the engine's
 * BlocklistSettings. Lists are added, imported and removed with `blocklist.*` calls; the rest goes with `settings.set`.
 */
@Serializable
data class BlocklistSettings(
  val lists: List<BlocklistSource> = emptyList(),
  val updateHours: Int = 24,
  val appliesToServers: Boolean = false,
  val bansTakers: Boolean = false,
) {
  companion object {
    val intervals = listOf(0, 6, 12, 24, 72, 168)
    /** More lists than anyone needs. */
    const val LARGEST = 16
  }
}

/** What one list holds now. Dates are in seconds since 1970; `problem` is in the person's language. */
@Serializable
data class BlocklistListState(
  val id: String = "",
  val entries: Int? = null,
  val updated: Double? = null,
  val skipped: Int = 0,
  val isUpdating: Boolean = false,
  val problem: String? = null,
  val nextUpdate: Double? = null,
)

/** What the blocklists and bans do now, as `statistics.blocklist` of every update. */
@Serializable
data class BlocklistState(
  val lists: List<BlocklistListState> = emptyList(),
  val ipv4Ranges: Int = 0,
  val ipv6Ranges: Int = 0,
  /** While the lists are made ready, peers wait. It only takes a moment. */
  val isPreparing: Boolean = false,
  val bans: Int = 0,
  /** Changes whenever a ban comes, goes or ends: then `ban.list` is asked again. */
  val bansRevision: Int = 0,
  val waitsForWiFi: Boolean = false,
) {
  fun list(id: String) = lists.firstOrNull { it.id.equals(id, ignoreCase = true) }
}

/** A ban that holds now, from `ban.list`. `reasonText` is in the person's language; `ends` is null until it's lifted. */
@Serializable
data class AddressBan(
  val address: String = "",
  val reason: String = "byHand",
  val reasonText: String = "",
  val started: Double = 0.0,
  val ends: Double? = null,
  val strikes: Int = 0,
  val context: String? = null,
  val isShared: Boolean = false,
)

@Serializable
data class BanList(val bans: List<AddressBan> = emptyList())

/** The peer's address without its port, as a ban takes it. */
val Peer.host: String?
  get() = when (val place = address) {
    is JsonObject -> (place["host"] as? JsonPrimitive)?.contentOrNull
    is JsonPrimitive -> place.content.substringBeforeLast(':').trim('[', ']').ifEmpty { null }
    else -> null
  }
