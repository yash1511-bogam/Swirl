package app.bitrig.swirl.store

import androidx.annotation.StringRes
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlin.reflect.KProperty1

/** Something that went wrong, for a dialog. `title` is what was being done. */
data class Problem(@param:StringRes val title: Int?, val message: String, val ownTitle: String? = null)

/** What every store needs: the engine, and somewhere to say that something didn't work. */
class StoreContext(val client: EngineClient, val scope: CoroutineScope) {
  private val shown = MutableSharedFlow<Problem>(extraBufferCapacity = 8)
  val problems: SharedFlow<Problem> = shown

  fun report(problem: Problem) = shown.tryEmit(problem)

  /** Runs something that takes no answer. What goes wrong is shown under `title`. */
  fun perform(@StringRes title: Int? = null, work: suspend EngineClient.() -> Unit) = scope.launch {
    try {
      client.work()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      report(Problem(title, e.localizedMessage ?: e.toString(), (e as? EngineException)?.title))
    }
  }
}

data class Transfers(
  val torrents: List<Torrent> = emptyList(),
  val statistics: Statistics = Statistics(),
  val labels: List<LabelCount> = emptyList(),
  val trackers: List<TrackerCount> = emptyList(),
  val hasLoaded: Boolean = false,
) {
  /** Everything downloading, together. */
  val overallProgress: Double?
    get() {
      val downloading = torrents.filter { it.activity == Activity.downloading && it.hasMetadata }
      val wanted = downloading.sumOf { it.wantedSize }
      return if (wanted > 0) downloading.sumOf { it.completedSize }.toDouble() / wanted else null
    }
}

class TransferStore(private val context: StoreContext) {
  private val current = MutableStateFlow(Transfers())
  val state: StateFlow<Transfers> = current

  internal fun apply(update: SessionUpdate) {
    current.value = Transfers(update.torrents, update.statistics, update.labels, update.trackers, true)
  }

  fun find(id: String) = current.value.torrents.firstOrNull { it.id == id }
  private fun simple(method: String, ids: Collection<String>) = context.perform { call("torrent.$method", "ids" to ids) }

  fun resume(ids: Collection<String>) = simple("resume", ids)
  fun pause(ids: Collection<String>) = simple("pause", ids)
  fun stop(ids: Collection<String>) = simple("stop", ids)
  fun forceStart(ids: Collection<String>) = simple("forceStart", ids)
  fun recheck(ids: Collection<String>) = simple("recheck", ids)
  /** Pauses checks of local data, which go on from where they got to, also after a restart. */
  fun pauseCheck(ids: Collection<String>) = context.perform { call("check.pause", "ids" to ids) }
  fun resumeCheck(ids: Collection<String>) = context.perform { call("check.resume", "ids" to ids) }
  fun reannounce(ids: Collection<String>) = simple("reannounce", ids)
  fun resumeAll() = context.perform { call("torrent.resumeAll") }
  fun pauseAll() = context.perform { call("torrent.pauseAll") }

  /** Resumes if any of them is resting, like the space bar on the Mac. */
  fun togglePause(ids: Collection<String>) {
    if (current.value.torrents.any { it.id in ids && it.activity.isResting }) resume(ids) else pause(ids)
  }

  fun remove(ids: Collection<String>, deleteData: Boolean) = context.perform { call("torrent.remove", "ids" to ids, "deleteData" to deleteData) }
  /** Along with everything they downloaded, on this device and in the cloud. */
  fun removeWithFiles(ids: Collection<String>) = context.perform(R.string.couldnt_delete_everything) { call("torrent.remove", "ids" to ids, "deleteFiles" to true) }
  fun setPriority(ids: Collection<String>, priority: TransferPriority) = context.perform { call("torrent.setPriority", "ids" to ids, "priority" to priority.raw) }
  fun setSequential(ids: Collection<String>, on: Boolean) = context.perform { call("torrent.setSequential", "ids" to ids, "on" to on) }
  fun setSuperSeeding(ids: Collection<String>, on: Boolean) = context.perform { call("torrent.setSuperSeeding", "ids" to ids, "on" to on) }
  fun setLimits(id: String, download: Int?, upload: Int?) = context.perform { call("torrent.setLimits", "id" to id, "download" to download, "upload" to upload) }
  fun setSeedingGoals(id: String, ratio: Double?, minutes: Int?) = context.perform { call("torrent.setSeedingGoals", "id" to id, "ratio" to ratio, "minutes" to minutes) }
  fun rename(id: String, name: String) = context.perform { call("torrent.rename", "id" to id, "name" to name) }
  fun renameFile(id: String, index: Int, name: String) = context.perform(R.string.couldnt_rename_file) { call("torrent.renameFile", "id" to id, "index" to index, "name" to name) }
  fun setFilePriorities(id: String, indices: Collection<Int>, priority: FilePriority) =
    context.perform { call("torrent.setFilePriorities", "id" to id, "priorities" to indices.associateWith { priority.raw }) }
  fun addTracker(id: String, url: String) = context.perform { call("torrent.addTracker", "id" to id, "url" to url) }
  fun removeTracker(id: String, url: String) = context.perform { call("torrent.removeTracker", "id" to id, "url" to url) }
  /** Web seeds of one transfer: a web server with its files, which a private torrent doesn't take. */
  fun addWebSeed(id: String, url: String) = context.perform { call("torrent.addWebSeed", "id" to id, "url" to url) }
  fun removeWebSeed(id: String, url: String) = context.perform { call("torrent.removeWebSeed", "id" to id, "url" to url) }
  fun setWebSeedEnabled(id: String, url: String, on: Boolean) = context.perform { call("torrent.setWebSeedEnabled", "id" to id, "url" to url, "on" to on) }
  fun setWebSeedsEnabled(id: String, on: Boolean) = context.perform { call("torrent.setWebSeedsEnabled", "id" to id, "on" to on) }
  fun addPeer(id: String, host: String, port: Int) = context.perform { call("torrent.addPeer", "id" to id, "host" to host, "port" to port) }

  fun setLabels(ids: Collection<String>, adding: String? = null, removing: String? = null) = context.perform {
    for (torrent in current.value.torrents.filter { it.id in ids }) {
      val labels = torrent.labels.filter { it != removing }.let { if (adding == null || adding in it) it else it + adding }
      call("torrent.setLabels", "ids" to listOf(torrent.id), "labels" to labels)
    }
  }

  /** Shows the new order right away, so a dragged transfer stays where it was let go. */
  fun moveInQueue(ids: Collection<String>, to: Int) {
    current.update { state ->
      val sorted = state.torrents.sortedBy { it.queuePosition }
      val (moving, rest) = sorted.partition { it.id in ids }
      val at = to.coerceIn(0, rest.size)
      state.copy(torrents = (rest.take(at) + moving + rest.drop(at)).mapIndexed { index, torrent -> torrent.copy(queuePosition = index) })
    }
    context.perform { call("torrent.moveInQueue", "ids" to ids, "to" to to) }
  }

  suspend fun details(id: String): Details = context.client.call(Details.serializer(), "torrent.details", "id" to id)

  suspend fun streamUrl(id: String, index: Int): String? =
    ((context.client.call("torrent.streamURL", "id" to id, "index" to index) as? JsonObject)?.get("url") as? JsonPrimitive)?.contentOrNull
}

class SettingsStore(private val context: StoreContext, private val prefs: Prefs) {
  private val current = MutableStateFlow(
    EngineSettings(prefs.lastSettings?.let { runCatching { EngineClient.json.parseToJsonElement(it) as JsonObject }.getOrNull() } ?: JsonObject(emptyMap())))
  val state: StateFlow<EngineSettings> = current
  val values get() = current.value

  internal fun apply(json: JsonObject) {
    current.value = EngineSettings(json)
    prefs.lastSettings = json.toString()
  }

  /** Shows it right away; the engine's answer follows. */
  fun <T> set(property: KProperty1<EngineSettings, T>, value: T) = set(property.name to value)

  fun set(vararg changes: Pair<String, Any?>) {
    val json = JsonObject(changes.associate { (key, value) -> key to (EngineClient.json(key to value)[key] ?: JsonNull) })
    apply(JsonObject(current.value.values + json))
    context.perform { call("settings.set", *json.entries.map { it.key to it.value as Any }.toTypedArray()) }
  }

  fun setDownloadLocation(place: SaveLocation) = when (place) {
    is SaveLocation.Folder -> set("downloadFolderPath" to place.path, "downloadCloud" to null)
    is SaveLocation.Cloud -> set("downloadCloud" to EngineClient.json("account" to place.location.account, "path" to place.location.path))
  }

  val downloadLocation: SaveLocation
    get() = values.downloadCloud?.let { SaveLocation.Cloud(it) } ?: SaveLocation.Folder(values.downloadFolderPath)

  fun toggleAlternativeSpeeds() = set(EngineSettings::alternativeSpeedsEnabled, !values.alternativeSpeedsEnabled)

  fun setDisk(disk: DiskSettings) = set("disk" to EngineClient.json.encodeToJsonElement(DiskSettings.serializer(), disk))

  fun setCloudTransfers(settings: CloudTransferSettings) =
    set("cloudTransfers" to EngineClient.json.encodeToJsonElement(CloudTransferSettings.serializer(), settings))

  fun setCloudSeeding(settings: CloudSeedingSettings) =
    set("cloudSeeding" to EngineClient.json.encodeToJsonElement(CloudSeedingSettings.serializer(), settings))

  /** What seeding from the cloud would read from the services now, for the page that turns it on. */
  suspend fun cloudSeedingEstimate(): CloudSeedingEstimate = context.client.call(CloudSeedingEstimate.serializer(), "cloudSeeding.estimate")
}

/** Where a download goes: a folder on this device, or straight to the cloud. */
sealed interface SaveLocation {
  data class Folder(val path: String) : SaveLocation
  data class Cloud(val location: CloudLocation) : SaveLocation

  fun toJson(): JsonObject = when (this) {
    is Folder -> EngineClient.json("folder" to path)
    is Cloud -> EngineClient.json("cloud" to EngineClient.json("account" to location.account, "path" to location.path))
  }
}

class MediaStore(private val context: StoreContext) {
  private val current = MutableStateFlow(emptyList<MediaItem>())
  val items: StateFlow<List<MediaItem>> = current
  /** Before the engine has said what there is, an empty list means nothing. */
  var hasLoaded = false
    private set

  internal fun apply(list: MediaList) {
    hasLoaded = true
    current.value = list.items
  }

  suspend fun info(url: String): MediaInfo = context.client.call(MediaInfo.serializer(), "media.info", "url" to url)

  fun add(url: String, info: MediaInfo, options: MediaOptions, place: SaveLocation, added: () -> Unit) = context.perform {
    call(
      "media.add", "url" to url, "info" to EngineClient.json.encodeToJsonElement(MediaInfo.serializer(), info),
      "options" to EngineClient.json.encodeToJsonElement(MediaOptions.serializer(), options), "save" to place.toJson())
    added()
  }

  fun cancelLookups() = context.perform { call("media.cancelLookups") }

  /** @property link What a file from another app goes by from now on, and [path] where Swirl keeps it until it's saved. */
  @kotlinx.serialization.Serializable
  data class Shared(val link: String, val path: String)

  /** Hands over a copy that was made for this. */
  suspend fun share(path: String): Shared = context.client.call(Shared.serializer(), "media.share", "path" to path)
  fun unshare(link: String) = context.perform { call("media.unshare", "url" to link) }

  private fun simple(method: String, id: String) = context.perform { call("media.$method", "id" to id) }
  fun pause(id: String) = simple("pause", id)
  fun resume(id: String) = simple("resume", id)
  fun retry(id: String) = simple("retry", id)
  fun remove(id: String) = simple("remove", id)
  /** Along with its file in the cloud. */
  fun removeWithFile(id: String) = context.perform(R.string.couldnt_delete_everything) { call("media.remove", "id" to id, "deleteFile" to true) }
  fun removeFinished() = context.perform { call("media.removeFinished") }

  suspend fun playUrl(id: String): PlayAddress = context.client.call(PlayAddress.serializer(), "media.playURL", "id" to id)
}

/** Where something can be played from, and what kind of thing it is. */
@kotlinx.serialization.Serializable
data class PlayAddress(val url: String, val type: String? = null)

class CloudStore(private val context: StoreContext) {
  private val current = MutableStateFlow(CloudState())
  val state: StateFlow<CloudState> = current
  private val sending = MutableStateFlow(UploadList())
  val uploads: StateFlow<UploadList> = sending

  internal fun apply(state: CloudState) { current.value = state }

  /** Without a count from the engine, one that's gone from the list has finished. */
  internal fun apply(list: UploadList) = sending.update { old ->
    list.copy(finished = max(list.finished, old.finished + old.items.count { gone -> list.items.none { it.id == gone.id } }))
  }

  fun account(id: String?) = current.value.accounts.firstOrNull { it.id == id }

  /**
   * Checks a connection by really saving something there. Its keys go straight to the engine and nowhere else.
   * @param trusts The fingerprint of the server's key, if the person said that it's the right one. "" asks for its new one.
   * @param encryption Encrypting its files before they're uploaded, as EncryptionDraft makes it. Null keeps what it has.
   */
  suspend fun connect(
    id: String?, provider: CloudProvider, name: String, values: Map<CloudField, String>, trusts: String? = null,
    encryption: Map<String, Any?>? = null, ssh: Map<String, Any?>? = null,
  ): CloudAccount =
    context.client.call(
      CloudAccount.serializer(), "cloud.connect", "id" to id, "provider" to provider.name, "name" to name,
      "values" to values.mapKeys { it.key.name }, "trusts" to trusts, "encryption" to encryption, "ssh" to ssh)

  suspend fun refresh() {
    val accounts = context.client.call(ListSerializer(CloudAccount.serializer()), "cloud.accounts")
    current.update { it.copy(accounts = accounts) }
  }

  fun remove(id: String) = context.perform(R.string.couldnt_remove_connection) { call("cloud.remove", "id" to id) }
  suspend fun list(id: String, path: String): List<CloudItem> = folder(id, path).items
  /** The items, and how many there are that an encrypted connection's passwords don't decrypt, which aren't among them. */
  suspend fun folder(id: String, path: String): CloudItems = context.client.call(CloudItems.serializer(), "cloud.list", "id" to id, "path" to path)
  suspend fun createFolder(id: String, path: String) { context.client.call("cloud.createFolder", "id" to id, "path" to path) }
  suspend fun delete(id: String, path: String) { context.client.call("cloud.delete", "id" to id, "path" to path) }
  suspend fun playUrl(place: CloudLocation): PlayAddress = context.client.call(PlayAddress.serializer(), "cloud.playURL", "id" to place.account, "path" to place.path)

  fun stopPlaying(url: String) = context.perform { call("cloud.stopPlaying", "url" to url) }

  fun upload(id: String, path: String, files: List<String>) = context.perform { call("cloud.upload", "id" to id, "path" to path, "files" to files) }
  fun retryUpload(id: String) = context.perform { call("cloud.retryUpload", "id" to id) }
  fun cancelUpload(id: String) = context.perform { call("cloud.cancelUpload", "id" to id) }
  /** Reads a file that arrived back from the service, and compares it with what was sent. */
  fun compareUpload(id: String) = context.perform { call("uploads.compare", "id" to id) }
  /** Forgets the files that arrived in a connection. They stay where they are. */
  fun clearUploads(account: String) = context.perform { call("uploads.clear", "id" to account) }
}

private fun max(a: Int, b: Int) = if (a > b) a else b

class FeedStore(private val context: StoreContext) {
  private val current = MutableStateFlow(FeedState())
  val state: StateFlow<FeedState> = current

  /** The error in the state that isn't news: the engine leaves the last one there, so it comes again with every change. */
  private var known: String? = null
  /** How many states have come, since one that says the same as before is an answer too. */
  private val arrived = MutableStateFlow(0)

  internal fun apply(state: FeedState) {
    current.value = state
    // Once it's gone from there, the same words are news again.
    if (state.lastError == null) known = null
    arrived.value++
  }

  /**
   * Something the person asked of the feeds. What went wrong isn't in the answer but in the state that follows it, and is said once, to
   * the one who asked: not with every state after it, nor when another place is shown whose last error is an old one.
   * @param added Called when there's a feed more than before, and nothing went wrong.
   */
  private fun ask(added: () -> Unit = {}, work: suspend EngineClient.() -> Unit) = context.perform(R.string.feed_error) {
    val before = current.value
    val count = arrived.value
    known = before.lastError
    work()
    // The engine gathers changes for a moment before it sends them. Where nothing changed, nothing comes.
    withTimeoutOrNull(SETTLING) { arrived.first { it != count && !current.value.isRefreshing } }
    val after = current.value
    val problem = after.lastError?.takeIf { it != known }
    known = after.lastError
    if (problem != null) context.report(Problem(R.string.feed_error, problem)) else if (after.feeds.size > before.feeds.size) added()
  }

  fun add(url: String, filter: String, added: () -> Unit) = ask(added) { call("feed.add", "url" to url, "filter" to filter) }
  fun remove(id: String) = context.perform(R.string.feed_error) { call("feed.remove", "id" to id) }
  fun refresh(id: String) = ask { call("feed.refresh", "id" to id) }
  fun refreshAll() = ask { call("feed.refreshAll") }
  /** Every feed's items when `id` is null. */
  fun markAllRead(id: String?) = context.perform { call("feed.markAllRead", "id" to id) }
  fun setFilter(id: String, filter: String) = context.perform { call("feed.setFilter", "id" to id, "filter" to filter) }
  fun mark(item: FeedItem, read: Boolean) = context.perform { call("feed.markRead", "feedID" to item.feedID, "itemID" to item.id, "read" to read) }

  /** @param media Gets the link when it leads to a web page or film instead of a torrent. */
  fun download(item: FeedItem, place: SaveLocation?, media: (String) -> Unit, added: () -> Unit) = context.perform(R.string.couldnt_download_torrent) {
    val answer = call("feed.download", "feedID" to item.feedID, "itemID" to item.id, "save" to place?.toJson()) as? JsonObject
    val link = (answer?.get("media") as? JsonPrimitive)?.contentOrNull
    if (link != null) media(link) else added()
  }

  private companion object {
    /** How long the state after an answer is waited for, in milliseconds. */
    const val SETTLING = 5_000L
  }
}

/** The words in an error that's either text or an object with some in it. */
fun MediaItem.problem(): String? = errorMessage ?: words(error)

private fun words(element: JsonElement?): String? = when (element) {
  is JsonPrimitive -> element.contentOrNull
  is JsonObject -> listOf("message", "other", "_0").firstNotNullOfOrNull { words(element[it]) }
  is JsonArray, null -> null
}
