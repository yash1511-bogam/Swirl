package app.bitrig.swirl.engine

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull

/** What a torrent is doing right now. The names are the engine's. */
@Serializable
enum class Activity {
  checking, fetchingMetadata, downloading, seeding, paused, stopped, queuedForDownload, queuedForSeeding, error;

  val isActive get() = this == checking || this == fetchingMetadata || this == downloading || this == seeding
  val isQueued get() = this == queuedForDownload || this == queuedForSeeding
  val isResting get() = this == paused || this == stopped || this == error
}

@Serializable
data class Torrent(
  val id: String,
  val name: String = "",
  val activity: Activity = Activity.paused,
  val hasMetadata: Boolean = true,
  val progress: Double = 0.0,
  val checkProgress: Double? = null,
  val wantedSize: Long = 0,
  val totalSize: Long = 0,
  val completedSize: Long = 0,
  val downloadRate: Double = 0.0,
  val uploadRate: Double = 0.0,
  val eta: Double? = null,
  val connectedSeeds: Int = 0,
  val connectedPeers: Int = 0,
  val swarmSeeds: Int? = null,
  val swarmLeechers: Int? = null,
  val uploadedTotal: Long = 0,
  val downloadedTotal: Long = 0,
  val ratio: Double = 0.0,
  val addedDate: Double = 0.0,
  val completedDate: Double? = null,
  val savePath: String = "",
  val errorMessage: String? = null,
  val isPrivate: Boolean = false,
  val labels: List<String> = emptyList(),
  val trackerHosts: List<String> = emptyList(),
  val isSequential: Boolean = false,
  val isForceStarted: Boolean = false,
  val queuePosition: Int = 0,
  val availability: Double = 0.0,
  val infoHashV1: String? = null,
  val infoHashV2: String? = null,
  val version: String? = null,
  val downloadLimit: Int? = null,
  val uploadLimit: Int? = null,
  val magnetURI: String = "",
  val priority: Int = 2,
  val ratioLimit: Double? = null,
  val seedTimeLimitMinutes: Int? = null,
  /** "account/path" when it goes to the cloud instead of this device. */
  val destination: String? = null,
  /** Why nothing is moving, when that passes by itself. */
  val notice: String? = null,
  val isComplete: Boolean = false,
  val isStalled: Boolean = false,
) {
  /** What its progress shows: the recheck while it's being checked. */
  val shownProgress get() = if (activity == Activity.checking) checkProgress ?: 0.0 else progress
  val cloud get() = destination?.let(CloudLocation::parse)
}

@Serializable
data class Statistics(
  val downloadRate: Double = 0.0,
  val uploadRate: Double = 0.0,
  val sessionDownloaded: Long = 0,
  val sessionUploaded: Long = 0,
  val allTimeDownloaded: Long = 0,
  val allTimeUploaded: Long = 0,
  val dhtNodes: Int = 0,
  val listenPort: Int = 0,
  val isListening: Boolean = false,
  val alternativeSpeedsActive: Boolean = false,
  val isScheduleActive: Boolean = false,
  val connectedPeers: Int = 0,
)

@Serializable
data class LabelCount(val name: String, val count: Int = 0)

@Serializable
data class TrackerCount(val host: String, val count: Int = 0)

@Serializable
data class SessionUpdate(
  val torrents: List<Torrent> = emptyList(),
  val statistics: Statistics = Statistics(),
  val labels: List<LabelCount> = emptyList(),
  val trackers: List<TrackerCount> = emptyList(),
)

@Serializable
data class TorrentFile(
  val index: Int,
  val path: List<String> = emptyList(),
  val length: Long = 0,
  val progress: Double = 0.0,
  val priority: Int = FilePriority.normal.raw,
) {
  val name get() = path.lastOrNull().orEmpty()
}

@Serializable
data class Peer(
  val address: JsonElement? = null,
  val client: String = "",
  val progress: Double = 0.0,
  val downloadRate: Double = 0.0,
  val uploadRate: Double = 0.0,
  val isEncrypted: Boolean = false,
  val isSeed: Boolean = false,
  val flags: String = "",
) {
  /** Either "host:port" or the two apart. */
  val place: String
    get() = when (address) {
      is JsonPrimitive -> address.content
      is JsonObject -> listOf("host", "port").mapNotNull { (address[it] as? JsonPrimitive)?.contentOrNull }.joinToString(":")
      else -> ""
    }
}

@Serializable
data class Tracker(
  val url: String,
  val tier: Int = 0,
  val state: State = State.notContacted,
  val seeders: Int? = null,
  val leechers: Int? = null,
  val peersReceived: Int = 0,
  val lastAnnounce: Double? = null,
  val nextAnnounce: Double? = null,
  val responseTime: Double? = null,
  val message: String? = null,
) {
  @Serializable
  enum class State { notContacted, updating, working, failed, disabled }
}

@Serializable
data class Pieces(
  val pieceCount: Int = 0,
  val pieceLength: Long = 0,
  val verified: Int = 0,
  /** A bit for each piece, the first one in the highest bit, in Base64. */
  val have: String = "",
  val availability: List<Int> = emptyList(),
  val downloading: Map<Int, Double> = emptyMap(),
)

@Serializable
data class Event(val date: Double = 0.0, val kind: Kind = Kind.info, val message: String = "") {
  @Serializable
  enum class Kind { info, warning, error }
}

@Serializable
data class SpeedSample(val date: Double = 0.0, val download: Double = 0.0, val upload: Double = 0.0)

@Serializable
data class Details(
  val snapshot: Torrent,
  val files: List<TorrentFile> = emptyList(),
  val peers: List<Peer> = emptyList(),
  val trackers: List<Tracker> = emptyList(),
  val pieces: Pieces? = null,
  val events: List<Event> = emptyList(),
  val speedHistory: List<SpeedSample> = emptyList(),
  val comment: String? = null,
  val createdBy: String? = null,
  val creationDate: Double? = null,
  val pieceLength: Long? = null,
  @SerialName("contentURL") val contentUrl: String? = null,
  val wastedBytes: Long = 0,
  val hashFailures: Int = 0,
)

/** A torrent file that was opened but not added yet. */
@Serializable
data class InspectedTorrent(
  val token: String = "",
  val name: String = "",
  val totalSize: Long = 0,
  val files: List<TorrentFile> = emptyList(),
  val comment: String? = null,
  val isPrivate: Boolean = false,
  val trackers: JsonElement? = null,
  val infoHash: String? = null,
  val version: String? = null,
)

/** How a transfer competes with the others. The numbers are the engine's. */
enum class TransferPriority(val raw: Int) {
  highest(8), high(4), normal(2), low(1);

  companion object {
    fun of(raw: Int) = entries.firstOrNull { it.raw == raw } ?: normal
  }
}

enum class FilePriority(val raw: Int) {
  highest(7), high(6), normal(4), low(1), skip(0);

  companion object {
    fun of(raw: Int) = entries.firstOrNull { it.raw == raw } ?: normal
    val downloadable = entries - skip
  }
}
