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
  /** The ID of its category in `CategorySettings`, if it's in one. */
  val category: String? = null,
  /** What happens now that it's finished, while that's under way or if something went wrong. */
  val afterwards: AfterwardsStatus? = null,
  /** Why it waits in the queue, when `notice` says that for the queue. */
  val waitReason: WaitReason? = null,
  /** The check of its local data that's under way or paused, also a regular one while it seeds. */
  val check: CheckStatus? = null,
  /** The DHT's estimate of the swarm (BEP 33), while the trackers don't count it. */
  val swarmEstimate: SwarmEstimate? = null,
  /** For files that go to the cloud, how far the upload got next to the download. */
  val sending: SendingProgress? = null,
  /** For files that go to the cloud, what others are offered of them, from this device and from the cloud. */
  val cloudSeeding: CloudSeedingStatus? = null,
  /** Super seeding now (BEP 16), and whether it super seeds while it's the only seed: the person's choice, or the rule. */
  val isSuperSeeding: Boolean = false,
  val superSeeds: Boolean = false,
  /** Peers that skipped files and have all the others (BEP 21), counted among `connectedPeers`. */
  val connectedPartialSeeds: Int = 0,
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
  /** What holds back every transfer now: a condition, or a time plan that pauses them all. */
  val waiting: WaitReason? = null,
  /** The time plans that apply now, by their IDs, and when that changes next, in seconds since 1970. */
  val activePlans: List<String> = emptyList(),
  val nextPlanChange: Double? = null,
  val mobileData: MobileDataUse? = null,
  /** Whether the router keeps the listening port open, and how. */
  val portMapping: PortMappingState = PortMappingState(),
  /** What the route lets the transfers do now, and what of it waits or is off. */
  val route: SessionRoute = SessionRoute(),
  /** The DHT's nodes for each kind of address, which `dhtNodes` adds up. */
  val dhtNodesIPv4: Int = 0,
  val dhtNodesIPv6: Int = 0,
  /** The DHT only asks and answers no one: on mobile data or while saving power (BEP 43). */
  val dhtReadOnly: Boolean = false,
  /** Whether uTP can be used now, and why not. */
  val utp: UTPState = UTPState(),
  /** Whether peers behind closed routers can be met with another peer's help, and why not. */
  val holepunch: HolepunchState = HolepunchState(),
  /** What the blocklists and bans do now. */
  val blocklist: BlocklistState = BlocklistState(),
  /** What the automatic upload speed does now, or null while it's off. */
  val uploadSpeed: UploadSpeed? = null,
  /** Whether others can reach this device, line by line, and the check from outside. */
  val reachability: ReachabilityState = ReachabilityState(),
)

@Serializable
data class LabelCount(val name: String, val count: Int = 0)

/** How many seeds and other peers the DHT counts for a torrent, roughly. */
@Serializable
data class SwarmEstimate(val seeds: Int = 0, val peers: Int = 0)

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
  /** For a file that arrived in the cloud: "checked", "sizeMatches" or "notChecked". */
  val check: String? = null,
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
  /** The connection is uTP, not TCP. */
  val isUTP: Boolean = false,
  /** It skipped files and has all the others (BEP 21). */
  val isPartialSeed: Boolean = false,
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
  /** What the tracker warns about while it works, in its own words. */
  val warning: String? = null,
  /** The address has a name and password, which only the tracker gets: `url` is without them. */
  val hasLogin: Boolean = false,
  /** How many downloaded it all, as the tracker says. */
  val downloaded: Int? = null,
  /** When the numbers came from asking for numbers only, such as for a paused transfer, in seconds since 1970. */
  val countedAt: Double? = null,
  /** IPv4 and IPv6 each by themselves, for trackers announced to over both (BEP 7). */
  val families: List<TrackerFamily> = emptyList(),
) {
  @Serializable
  enum class State { notContacted, updating, working, failed, disabled }

  /** It has numbers to show although it wasn't announced to. */
  val hasCountsOnly get() = state == State.notContacted && countedAt != null
}

/** How one kind of address fared. `family` is "ipv4", "ipv6", or null where the system chose. */
@Serializable
data class TrackerFamily(
  val family: String? = null,
  val state: Tracker.State = Tracker.State.notContacted,
  val seeders: Int? = null,
  val leechers: Int? = null,
  val peersReceived: Int = 0,
  val lastAnnounce: Double? = null,
  val nextAnnounce: Double? = null,
  val responseTime: Double? = null,
  val message: String? = null,
)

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
  /** Web servers with the torrent's files, and whether the person turned them all off: see WebSeeds.kt. */
  val webSeeds: List<WebSeed> = emptyList(),
  val webSeedsAreOff: Boolean = false,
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
  /** What its pieces need on this device if it goes to the cloud. Only there when they're too large for memory. */
  val temporarySpace: TemporarySpace? = null,
)

/** What `torrent.space` says about a torrent that was looked at, for the files that are chosen. */
@Serializable
data class SpaceAnswer(val temporarySpace: TemporarySpace? = null)

/** Room on this device for pieces that are too large for memory, while they're on their way to the cloud. Sizes are bytes. */
@Serializable
data class TemporarySpace(
  val needed: Long = 0,
  val available: Long? = null,
  /** What's missing, or 0 if there's enough. */
  val missing: Long = 0,
  /** What to say before it's added, in the person's language. */
  val note: String = "",
  /** What to say when there isn't enough room, so that it can't be added. */
  val problem: String? = null,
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
