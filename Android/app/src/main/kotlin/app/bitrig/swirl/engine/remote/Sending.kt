package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.FilePriority
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.system.trace
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.io.File

/**
 * One of this phone's transfers on its way to a paired server ("Send To"): the torrent file with its trackers where this phone has it,
 * otherwise the magnet link, with how it runs here, which it keeps there: paused or not, in order or not, its labels, its priority and the
 * files that aren't downloaded as usual. Private torrents need the file, since only their own trackers know their peers.
 */
class Outgoing(
  val here: String,
  val name: String,
  val magnet: String,
  /** The torrent file as base64, or null to send the magnet link. */
  val file: String?,
  /** It runs here, so it runs there, and this phone stays its peer until the server has it. */
  val runs: Boolean,
  /** Forced here by the person, who then decides when it stops. */
  val isForced: Boolean,
  val sequential: Boolean,
  val labels: List<String>,
  val priority: Int,
  /** By file index, the files whose priority isn't the usual one, skipped ones too. */
  val filePriorities: Map<Int, Int>,
) {
  /** The options of `torrent.add` and `torrent.addMagnet` (Docs/MOBILE.md), as RemoteAddOptions.swift sends them. */
  fun options(): Map<String, JsonElement> = buildMap {
    put("paused", JsonPrimitive(!runs))
    put("sequential", JsonPrimitive(sequential))
    put("priority", JsonPrimitive(priority))
    put("skipHashCheck", JsonPrimitive(false))
    if (labels.isNotEmpty()) put("labels", JsonArray(labels.map { JsonPrimitive(it) }))
    if (filePriorities.isNotEmpty()) put("filePriorities", JsonObject(filePriorities.entries.associate { (index, priority) -> index.toString() to JsonPrimitive(priority) }))
  }

  companion object {
    /** A torrent file larger than this doesn't fit into one message to a server (4 MB) once it's base64, so it goes as its link. */
    const val LARGEST_FILE = 3_000_000

    /** How it runs here, from its state, its files and its torrent file. One that rests here, paused, stopped or failed, goes paused. */
    fun of(torrent: Torrent, files: List<TorrentFile>, file: String?) = Outgoing(
      torrent.id, torrent.name, torrent.magnetURI, file, !torrent.activity.isResting, torrent.isForceStarted, torrent.isSequential, torrent.labels,
      torrent.priority, files.filter { it.priority != FilePriority.normal.raw }.associate { it.index to it.priority },
    )
  }
}

/** What became of one transfer there: its ID there, whether it's new there, whether the server was told where this phone listens, or what it said. */
data class Sent(val transfer: Outgoing, val there: String?, val isNew: Boolean = true, val isPeer: Boolean = false, val problem: RemoteException? = null)

/** The calls that sending makes there, without a connection of their own, so that they can be followed in tests (RemoteEngine.send). */
object Sending {
  /**
   * Adds it there: the file is looked at first (`torrent.inspect`, as base64) and added with its token, or the link is added. Its ID there.
   * A server that has it already says `duplicate`, which the caller counts as there: a transfer's ID is its info hash, the same everywhere.
   */
  suspend fun add(transfer: Outgoing, call: suspend (String, JsonObject) -> JsonElement): String {
    val options = transfer.options()
    val answer = if (transfer.file != null) {
      val inspected = call("torrent.inspect", JsonObject(mapOf("base64" to JsonPrimitive(transfer.file))))
      val token = text(inspected, "token")?.takeIf { it.isNotEmpty() && it.length <= 128 } ?: throw RemoteException(RemoteProblem.invalidMessage)
      call("torrent.add", JsonObject(options + ("token" to JsonPrimitive(token))))
    } else {
      if (transfer.magnet.isBlank()) throw RemoteException(RemoteProblem.invalidMessage)
      call("torrent.addMagnet", JsonObject(options + ("uri" to JsonPrimitive(transfer.magnet))))
    }
    return text(answer, "id")?.takeIf(::isTransferID) ?: throw RemoteException(RemoteProblem.invalidMessage)
  }

  /**
   * The arguments of `torrent.addPeer` that make this phone a peer of the transfer there, at the address its connection to the server comes
   * from: the only one in the server's own network that a device which doesn't manage it may name (Docs/REMOTE.md, "Rights"). Null for a port
   * that's a system's own, or an address that isn't one in numbers.
   */
  fun peer(there: String, host: String, port: Int): JsonObject? {
    val isNumeric = host.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' || it == '.' || it == ':' }
    if (port !in 1_024..65_535 || host.isEmpty() || host.length > 45 || !isNumeric) return null
    return JsonObject(mapOf("id" to JsonPrimitive(there), "host" to JsonPrimitive(host), "port" to JsonPrimitive(port)))
  }

  /** 40 or 64 hexadecimal digits, as every device's engine names transfers. */
  fun isTransferID(text: String) = (text.length == 40 || text.length == 64) && text.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }

  private fun text(value: JsonElement, key: String) = ((value as? JsonObject)?.get(key) as? JsonPrimitive)?.takeIf { it.isString }?.contentOrNull
}

/** A transfer that this phone handed to a server and keeps seeding, past the queue and its seeding goals, until the server has it. */
@Serializable
data class SendHold(val server: String, val there: String, val here: String, val since: Long)

@Serializable
private data class HoldsFile(val version: Int = 1, val holds: List<SendHold> = emptyList())

/**
 * The transfers this phone keeps seeding for the servers it sent them to. Each one ends when the server says the transfer finished there, when
 * the server is forgotten, or after a week, which nothing that's still on its way should take. Kept with the app's files that aren't backed up,
 * so that they also end after Swirl started again.
 */
class SendHolds(private val file: File, private val clock: () -> Long = System::currentTimeMillis) {
  private var kept: List<SendHold>? = null

  /** Every hold there is now. */
  @get:Synchronized
  val all: List<SendHold> get() = load()

  @Synchronized
  fun add(server: String, there: String, here: String) {
    val now = clock()
    save((load().filter { it.server != server || it.here != here } + SendHold(server, there, here, now)).takeLast(LIMIT))
  }

  /** The transfers here that nothing holds any more, once a server said that one of them finished there. */
  @Synchronized
  fun finished(server: String, there: String): List<String> = end { it.server == server && it.there == there }

  /** The same once a server is forgotten. */
  @Synchronized
  fun forget(server: String): List<String> = end { it.server == server }

  /** The same for holds of more than a week, and for those from a time the clock hasn't reached, which it was set back from. */
  @Synchronized
  fun expired(): List<String> {
    val now = clock()
    return end { now - it.since > LONGEST || it.since - now > LONGEST }
  }

  private fun end(which: (SendHold) -> Boolean): List<String> {
    val all = load()
    val ending = all.filter(which)
    if (ending.isEmpty()) return emptyList()
    val left = all.filterNot(which)
    save(left)
    // One that went to two servers stays forced until both have it.
    return ending.map { it.here }.distinct().filter { here -> left.none { it.here == here } }
  }

  private fun load(): List<SendHold> = kept ?: read().also { kept = it }

  private fun read(): List<SendHold> {
    if (!file.isFile || file.length() > 1L shl 20) return emptyList()
    return runCatching { EngineClient.json.decodeFromString(HoldsFile.serializer(), file.readText()) }
      .onFailure { trace { "Couldn't read what this phone seeds for servers: ${it::class.simpleName}" } }.getOrNull()
      ?.takeIf { it.version == 1 }?.holds.orEmpty().filter { Sending.isTransferID(it.here) && Sending.isTransferID(it.there) }.take(LIMIT)
  }

  private fun save(holds: List<SendHold>) {
    kept = holds
    runCatching {
      file.parentFile?.mkdirs()
      val next = File(file.parentFile, file.name + ".new")
      next.writeText(EngineClient.json.encodeToString(HoldsFile.serializer(), HoldsFile(1, holds)))
      if (!next.renameTo(file)) next.delete()
    }.onFailure { trace { "Couldn't keep what this phone seeds for servers: ${it::class.simpleName}" } }
  }

  companion object {
    const val LIMIT = 500
    const val LONGEST = 7L * 24 * 3_600_000
  }
}
