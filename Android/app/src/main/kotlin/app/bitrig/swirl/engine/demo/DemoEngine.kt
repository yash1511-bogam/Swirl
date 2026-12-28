package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.*
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.*
import java.io.File
import java.util.Base64
import java.util.UUID
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.random.Random

/** Stands in for the Swift engine: sample transfers that really move, and every method working in memory. */
class DemoEngine(private val isEmpty: Boolean = false) : SwirlEngine {
  override val isDemo = true
  private val lock = Any()
  private var scope: CoroutineScope? = null
  private var send: (String, String) -> Unit = { _, _ -> }

  private var folder = ""
  private var torrents = listOf<Torrent>()
  private val files = mutableMapOf<String, List<TorrentFile>>()
  private val trackers = mutableMapOf<String, List<Tracker>>()
  private var media = listOf<MediaItem>()
  private var feeds = FeedState()
  private var accounts = listOf<CloudAccount>()
  private var cloudItems = listOf<CloudItem>()
  private var uploads = listOf<Upload>()
  private var finishedUploads = 0
  private var settings = mapOf<String, JsonElement>()
  private var session = 38_400_000_000L to 9_800_000_000L
  private val inspected = mutableMapOf<String, InspectedTorrent>()

  override fun start(options: String, onEvent: (String, String) -> Unit) = synchronized(lock) {
    send = onEvent
    if (torrents.isEmpty()) {
      folder = json.parseToJsonElement(options).jsonObject["downloadDir"]?.jsonPrimitive?.content ?: "/storage/emulated/0/Download/Swirl"
      settings = settings + ("downloadFolderPath" to JsonPrimitive(folder))
      if (isEmpty) return@synchronized run()
      torrents = DemoData.torrents(folder)
      media = DemoData.media(folder)
      feeds = DemoData.feeds()
      accounts = listOf(DemoData.account)
      cloudItems = DemoData.cloudItems()
    }
    run()
  }

  private fun run() {
    scope?.cancel()
    scope = CoroutineScope(SupervisorJob() + Dispatchers.Default).apply {
      launch {
        sendSettings(); sendCloud(); sendFeeds(); sendMedia()
        while (isActive) {
          synchronized(lock) { tick() }
          delay(1_000)
        }
      }
    }
  }

  override fun stop() {
    scope?.cancel()
    scope = null
  }

  private fun <T> emit(name: String, type: KSerializer<T>, value: T) = send(name, json.encodeToString(type, value))
  private fun sendMedia() = emit("media", MediaList.serializer(), MediaList(media.map {
    it.copy(canPlay = it.state == MediaItem.State.finished || it.state != MediaItem.State.failed && (it.fraction ?: 0.0) >= 0.1)
  }))
  private fun sendFeeds() = emit("feeds", FeedState.serializer(), feeds)
  private fun sendCloud() = emit("cloud", CloudState.serializer(), CloudState(accounts))
  private fun sendUploads() = emit("uploads", UploadList.serializer(), UploadList(uploads, finishedUploads))
  private fun sendSettings() = send("settings", JsonObject(settings).toString())

  private fun sendUpdate() {
    val slow = settings["alternativeSpeedsEnabled"]?.jsonPrimitive?.booleanOrNull == true
    val statistics = Statistics(
      torrents.sumOf { it.downloadRate }, torrents.sumOf { it.uploadRate }, session.first, session.second, 1_840_000_000_000, 612_000_000_000,
      312, 51413, true, slow, false, torrents.sumOf { it.connectedPeers + it.connectedSeeds })
    emit(
      "update", SessionUpdate.serializer(),
      SessionUpdate(
        torrents, statistics,
        torrents.flatMap { it.labels }.groupingBy { it }.eachCount().toSortedMap().map { LabelCount(it.key, it.value) },
        torrents.flatMap { it.trackerHosts }.groupingBy { it }.eachCount().entries.sortedByDescending { it.value }.map { TrackerCount(it.key, it.value) }))
  }

  /** The speeds that something has while it's running, always the same ones. */
  private fun still(t: Torrent): Torrent = when (t.activity) {
    Activity.downloading -> {
      val rate = listOf(18_400_000.0, 6_300_000.0, 4_800_000.0)[t.queuePosition % 3]
      t.copy(
        downloadRate = rate, uploadRate = listOf(1_240_000.0, 410_000.0, 320_000.0)[t.queuePosition % 3], eta = (t.wantedSize - t.completedSize) / rate,
        connectedSeeds = max(t.connectedSeeds, 14), connectedPeers = max(t.connectedPeers, 6))
    }
    Activity.seeding -> t.copy(uploadRate = if (t.queuePosition == 2) 2_100_000.0 else 320_000.0, downloadRate = 0.0, connectedPeers = max(t.connectedPeers, 3))
    else -> t.copy(downloadRate = 0.0, uploadRate = 0.0, eta = null, connectedPeers = if (t.activity.isResting) 0 else t.connectedPeers, connectedSeeds = 0)
  }

  private fun still(m: MediaItem): MediaItem {
    val total = m.totalBytes ?: 200_000_000
    return m.copy(bytesPerSecond = DemoData.MEDIA_RATE, eta = (total - m.receivedBytes) / DemoData.MEDIA_RATE)
  }

  /** One second of downloading, uploading and checking. */
  private fun tick() {
    val slow = settings["alternativeSpeedsEnabled"]?.jsonPrimitive?.booleanOrNull == true
    val at = System.currentTimeMillis() / 1000.0
    val finished = mutableListOf<Torrent>()
    // All pictures of a set show the same moment, so nothing goes on in them.
    torrents = if (Swirl.demoIsForStores) torrents.map(::still) else torrents.map { t ->
      val wave = 0.8 + 0.2 * sin(at / 5 + t.queuePosition) + Random.nextDouble(-0.05, 0.05)
      when (t.activity) {
        Activity.downloading -> {
          val base = listOf(18_400_000.0, 6_300_000.0, 4_800_000.0)[t.queuePosition % 3] * wave * if (slow) 0.08 else 1.0
          val completed = min(t.wantedSize, t.completedSize + base.toLong())
          val up = base * 0.07
          session = session.first + base.toLong() to session.second + up.toLong()
          val done = completed >= t.wantedSize
          t.copy(
            completedSize = completed, progress = completed.toDouble() / max(t.wantedSize, 1), downloadRate = if (done) 0.0 else base, uploadRate = up,
            eta = if (done) null else (t.wantedSize - completed) / base, downloadedTotal = completed,
            connectedSeeds = max(t.connectedSeeds, 14), connectedPeers = max(t.connectedPeers, 6), isComplete = done,
            activity = if (done) Activity.seeding else t.activity, completedDate = if (done) at else null,
          ).also { if (done) finished += it }
        }
        Activity.seeding -> {
          val up = (if (t.queuePosition % 2 == 0) 2_100_000.0 else 320_000.0) * wave * if (slow) 0.05 else 1.0
          val total = t.uploadedTotal + up.toLong()
          session = session.first to session.second + up.toLong()
          t.copy(uploadRate = up, uploadedTotal = total, ratio = total.toDouble() / max(t.wantedSize, 1), downloadRate = 0.0, connectedPeers = max(t.connectedPeers, 3))
        }
        Activity.checking -> {
          val next = (t.checkProgress ?: 0.0) + 0.012
          if (next >= 1) t.copy(activity = if (t.progress >= 1) Activity.seeding else Activity.downloading, checkProgress = null) else t.copy(checkProgress = next)
        }
        else -> t.copy(downloadRate = 0.0, uploadRate = 0.0, eta = null, connectedPeers = if (t.activity.isResting) 0 else t.connectedPeers, connectedSeeds = 0)
      }
    }
    media = media.map { m ->
      when (m.state) {
        MediaItem.State.downloading -> if (Swirl.demoIsForStores) still(m) else {
          val received = m.receivedBytes + (DemoData.MEDIA_RATE * Random.nextDouble(0.7, 1.2)).toLong()
          val total = m.totalBytes ?: 200_000_000
          if (received >= total) m.copy(state = MediaItem.State.converting, fraction = 1.0, receivedBytes = total, bytesPerSecond = 0.0, eta = null)
          else m.copy(fraction = received.toDouble() / total, receivedBytes = received, bytesPerSecond = DemoData.MEDIA_RATE, eta = (total - received) / DemoData.MEDIA_RATE)
        }
        MediaItem.State.converting ->
          if (Random.nextInt(14) == 0 && !Swirl.demoIsForStores) m.copy(state = MediaItem.State.finished, file = "${m.folder}/${m.title}.mp4").also {
            emit("mediaCompleted", MediaItem.serializer(), m.copy(state = MediaItem.State.finished, file = "${m.folder}/${m.title}.mp4"))
          } else m
        MediaItem.State.waiting -> m.copy(state = MediaItem.State.downloading, totalBytes = m.totalBytes ?: 164_000_000)
        else -> m
      }
    }
    if (uploads.isNotEmpty()) {
      uploads = uploads.mapNotNull { u ->
        if (u.problem != null) return@mapNotNull u
        val sent = u.sent + 6_000_000
        if (sent < u.size) return@mapNotNull u.copy(sent = sent)
        finishedUploads++
        cloudItems = cloudItems.filter { it.path != u.location?.path } + CloudItem(u.location?.path ?: u.name, size = u.size, modified = at)
        null
      }
      sendUploads()
    }
    sendUpdate()
    sendMedia()
    finished.forEach { send("completed", """{"id":"${it.id}","name":${JsonPrimitive(it.name)}}""") }
  }

  // Answers

  override fun call(method: String, arguments: String): String {
    val args = json.parseToJsonElement(arguments).jsonObject
    // About as long as the real thing takes.
    if (method.startsWith("cloud.") && method != "cloud.accounts") Thread.sleep(250)
    if (method == "media.info") Thread.sleep(900)
    return synchronized(lock) {
      try {
        """{"ok":${answer(method, args)}}"""
      } catch (e: EngineException) {
        JsonObject(mapOf("error" to EngineClient.json("title" to e.title, "message" to e.message, "code" to e.code))).toString()
      }
    }
  }

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull ?: ""
  private fun JsonObject.flag(key: String) = this[key]?.jsonPrimitive?.booleanOrNull ?: false
  private fun JsonObject.number(key: String) = this[key]?.jsonPrimitive?.intOrNull
  private fun JsonObject.list(key: String) = this[key]?.jsonArray?.map { it.jsonPrimitive.content } ?: listOfNotNull(this["id"]?.jsonPrimitive?.content)

  private fun change(ids: Collection<String>, update: (Torrent) -> Torrent): JsonElement {
    torrents = torrents.map { if (it.id in ids) update(it) else it }
    sendUpdate()
    return JsonNull
  }

  private fun start(t: Torrent) = when {
    !t.hasMetadata -> t.copy(activity = Activity.fetchingMetadata)
    t.isComplete -> t.copy(activity = Activity.seeding)
    else -> t.copy(activity = Activity.downloading, errorMessage = null)
  }

  private fun rest(t: Torrent, activity: Activity) = t.copy(activity = activity, downloadRate = 0.0, uploadRate = 0.0, eta = null, connectedPeers = 0, connectedSeeds = 0)

  private fun saveTo(args: JsonObject): Pair<String, String?> {
    val save = args["save"] as? JsonObject
    val cloud = save?.get("cloud")?.let { json.decodeFromJsonElement(CloudLocation.serializer(), it) }
    return (save?.get("folder")?.jsonPrimitive?.content ?: folder) to cloud?.let { "${it.account}/${it.path}" }
  }

  private fun add(name: String, size: Long, args: JsonObject): JsonElement {
    val (place, cloud) = saveTo(args)
    val index = torrents.size
    val new = DemoData.torrent(index, name, if (args.flag("paused")) Activity.paused else Activity.downloading, 0.0, size, folder = place, destination = cloud).copy(
      addedDate = DemoData.now(), isSequential = args.flag("sequential"), priority = args.number("priority") ?: 2,
      labels = (args["labels"] as? JsonArray)?.map { it.jsonPrimitive.content }.orEmpty())
    if (torrents.any { it.id == new.id }) throw EngineException(null, "This torrent is already in your list.", "duplicate")
    torrents = torrents + new
    sendUpdate()
    return EngineClient.json("id" to new.id)
  }

  private fun file(torrent: Torrent) = files.getOrPut(torrent.id) { DemoData.files(torrent) }

  private fun answer(method: String, args: JsonObject): JsonElement {
    val ids = args.list("ids")
    return when (method) {
      "app.samples", "app.network", "cloud.stopPlaying", "media.cancelLookups" -> JsonNull
      "settings.get" -> JsonObject(settings)
      "settings.set" -> {
        settings = settings + args
        sendSettings()
        JsonNull
      }
      "torrent.inspect" -> {
        val bytes = args["base64"]?.let { Base64.getDecoder().decode(it.jsonPrimitive.content) } ?: File(args.text("path")).readBytes()
        val name = Regex("4:name(\\d+):").find(bytes.toString(Charsets.ISO_8859_1))?.let { match ->
          bytes.copyOfRange(match.range.last + 1, min(bytes.size, match.range.last + 1 + match.groupValues[1].toInt())).toString(Charsets.UTF_8)
        } ?: throw EngineException(null, "This isn’t a torrent file.", "malformed")
        val sample = DemoData.torrent(0, name, Activity.paused, 0.0, 4_200_000_000)
        val found = InspectedTorrent(UUID.randomUUID().toString(), name, 4_200_000_000, DemoData.files(sample), infoHash = sample.id, version = "hybrid")
        inspected[found.token] = found
        json.encodeToJsonElement(InspectedTorrent.serializer(), found)
      }
      "torrent.add" -> inspected[args.text("token")]!!.let { add(it.name, it.totalSize, args) }
      "torrent.addMagnet" -> {
        val name = Regex("dn=([^&]+)").find(args.text("uri"))?.groupValues?.get(1)?.let { java.net.URLDecoder.decode(it, "UTF-8") }
        if (!args.text("uri").startsWith("magnet:?", true)) throw EngineException(null, "That isn’t a valid magnet link.", "malformed")
        add(name ?: "Magnet ${args.text("uri").hashCode().toUInt().toString(16)}", 3_600_000_000, args)
      }
      "torrent.resume" -> change(ids) { if (it.activity.isResting || it.activity.isQueued) start(it) else it }
      "torrent.forceStart" -> change(ids) { start(it).copy(isForceStarted = true) }
      "torrent.pause" -> change(ids) { rest(it, Activity.paused) }
      "torrent.stop" -> change(ids) { rest(it, Activity.stopped) }
      "torrent.recheck" -> change(ids) { rest(it, Activity.checking).copy(checkProgress = 0.0) }
      "torrent.reannounce" -> JsonNull
      "torrent.remove" -> {
        torrents = torrents.filter { it.id !in ids }.mapIndexed { i, t -> t.copy(queuePosition = i) }
        sendUpdate()
        JsonNull
      }
      "torrent.resumeAll" -> {
        media = media.map { if (it.state == MediaItem.State.paused) it.copy(state = MediaItem.State.waiting) else it }
        change(torrents.map { it.id }) { if (it.activity == Activity.paused || it.activity == Activity.stopped) start(it) else it }
      }
      "torrent.pauseAll" -> {
        media = media.map { if (it.isActive) it.copy(state = MediaItem.State.paused, bytesPerSecond = 0.0, eta = null) else it }
        change(torrents.map { it.id }) { if (it.activity.isResting) it else rest(it, Activity.paused) }
      }
      "torrent.setLabels" -> change(ids) { it.copy(labels = args["labels"]!!.jsonArray.map { label -> label.jsonPrimitive.content }) }
      "torrent.setPriority" -> change(ids) { it.copy(priority = args.number("priority") ?: 2) }
      "torrent.setSequential" -> change(ids) { it.copy(isSequential = args.flag("on")) }
      "torrent.setLimits" -> change(ids) { it.copy(downloadLimit = args.number("download"), uploadLimit = args.number("upload")) }
      "torrent.setSeedingGoals" -> change(ids) { it.copy(ratioLimit = args["ratio"]?.jsonPrimitive?.doubleOrNull, seedTimeLimitMinutes = args.number("minutes")) }
      "torrent.setFilePriorities" -> {
        val id = args.text("id")
        val new = json.decodeFromJsonElement(MapSerializer(Int.serializer(), Int.serializer()), args["priorities"]!!)
        files[id] = file(torrents.first { it.id == id }).map { f -> new[f.index]?.let { f.copy(priority = it) } ?: f }
        JsonNull
      }
      "torrent.rename" -> change(ids) { it.copy(name = args.text("name")) }
      "torrent.renameFile" -> {
        val id = args.text("id")
        files[id] = file(torrents.first { it.id == id }).map { if (it.index == args.number("index")) it.copy(path = it.path.dropLast(1) + args.text("name")) else it }
        JsonNull
      }
      "torrent.move" -> change(ids) { it.copy(savePath = args.text("folder")) }
      "torrent.moveInQueue" -> {
        val moving = torrents.filter { it.id in ids }
        val rest = torrents.filter { it.id !in ids }
        val to = min(args.number("to") ?: Int.MAX_VALUE, rest.size)
        torrents = (rest.take(to) + moving + rest.drop(to)).mapIndexed { i, t -> t.copy(queuePosition = i) }
        sendUpdate()
        JsonNull
      }
      "torrent.addTracker" -> {
        val t = torrents.first { it.id == args.text("id") }
        trackers[t.id] = trackers.getOrPut(t.id) { DemoData.trackers(t) } + Tracker(args.text("url"), 2, Tracker.State.updating)
        JsonNull
      }
      "torrent.removeTracker" -> {
        val t = torrents.first { it.id == args.text("id") }
        trackers[t.id] = trackers.getOrPut(t.id) { DemoData.trackers(t) }.filter { it.url != args.text("url") }
        JsonNull
      }
      "torrent.addPeer" -> JsonNull
      "torrent.details" -> {
        val t = torrents.firstOrNull { it.id == args.text("id") } ?: throw EngineException(null, "The transfer was removed.", "notFound")
        if (!t.hasMetadata) return json.encodeToJsonElement(Details.serializer(), Details(t))
        val progress = file(t).map { if (it.index == 2) it else it.copy(progress = t.progress) }
        json.encodeToJsonElement(Details.serializer(), DemoData.details(t, progress, trackers.getOrPut(t.id) { DemoData.trackers(t) }))
      }
      "torrent.streamURL", "cloud.playURL", "media.playURL" -> EngineClient.json("url" to DEMO_FILM, "type" to "video/mp4")
      "torrent.create" -> EngineClient.json("path" to args.text("output"))

      "feed.add" -> {
        val url = args.text("url")
        feeds = feeds.copy(feeds = feeds.feeds + Feed(UUID.randomUUID().toString(), url, url.substringAfter("//").substringBefore('/'), args.text("filter"), DemoData.now()))
        sendFeeds()
        JsonNull
      }
      "feed.remove" -> feed { it.copy(feeds = it.feeds.filter { f -> f.id != args.text("id") }, items = it.items - args.text("id")) }
      "feed.refresh", "feed.refreshAll" -> feed { s -> s.copy(feeds = s.feeds.map { it.copy(lastRefreshed = DemoData.now()) }) }
      "feed.setFilter" -> feed { s -> s.copy(feeds = s.feeds.map { if (it.id == args.text("id")) it.copy(autoDownloadFilter = args.text("filter")) else it }) }
      "feed.markAllRead" -> feed { s ->
        s.copy(items = s.items.mapValues { (id, list) -> if (args.text("id").isEmpty() || id == args.text("id")) list.map { it.copy(isRead = true) } else list })
      }
      "feed.markRead" -> item(args) { it.copy(isRead = args["read"]?.jsonPrimitive?.booleanOrNull ?: true) }
      "feed.download" -> {
        val item = feeds.items[args.text("feedID")]!!.first { it.id == args.text("itemID") }
        if (torrents.none { it.name == item.title }) add(item.title, item.size ?: 1_000_000_000, args)
        item(args) { it.copy(isRead = true, isDownloaded = true) }
      }

      "cloud.accounts" -> json.encodeToJsonElement(ListSerializer(CloudAccount.serializer()), accounts)
      "cloud.connect" -> {
        val values = args["values"]!!.jsonObject.mapValues { it.value.jsonPrimitive.content }
        val provider = CloudProvider.valueOf(args.text("provider"))
        if (values.values.any { it == "wrong" }) {
          throw EngineException(null, "These credentials weren’t accepted. Check that they’re complete and haven’t been deleted or expired.", "invalidCredentials")
        }
        val id = args.text("id").ifEmpty { UUID.randomUUID().toString() }
        val new = CloudAccount(id, provider, args.text("name").ifEmpty { provider.title }, DemoData.now(), values.filterKeys { key -> !CloudField.valueOf(key).isCredential })
        accounts = if (accounts.any { it.id == id }) accounts.map { if (it.id == id) new else it } else accounts + new
        sendCloud()
        json.encodeToJsonElement(CloudAccount.serializer(), new)
      }
      "cloud.remove" -> {
        accounts = accounts.filter { it.id != args.text("id") }
        sendCloud()
        JsonNull
      }
      "cloud.list" -> json.encodeToJsonElement(CloudItems.serializer(), CloudItems(cloudItems.filter { it.path.substringBeforeLast('/', "") == args.text("path") }))
      "cloud.createFolder" -> {
        cloudItems = cloudItems + CloudItem(args.text("path"), true)
        JsonNull
      }
      "cloud.delete" -> {
        cloudItems = cloudItems.filter { it.path != args.text("path") && !it.path.startsWith(args.text("path") + "/") }
        JsonNull
      }
      "cloud.upload" -> {
        uploads = uploads + args["files"]!!.jsonArray.map {
          val file = File(it.jsonPrimitive.content)
          Upload(UUID.randomUUID().toString(), file.name, CloudLocation(args.text("id"), listOf(args.text("path"), file.name).filter(String::isNotEmpty).joinToString("/")), size = max(file.length(), 40_000_000))
        }
        sendUploads()
        JsonNull
      }
      "cloud.retryUpload" -> { uploads = uploads.map { if (it.id == args.text("id")) it.copy(problem = null, sent = 0) else it }; sendUploads(); JsonNull }
      "cloud.cancelUpload" -> { uploads = uploads.filter { it.id != args.text("id") }; sendUploads(); JsonNull }

      "media.share" -> args.text("path").let { EngineClient.json("link" to "swirl-shared://demo/" + it.substringAfterLast('/'), "path" to it) }
      "media.unshare" -> JsonNull
      "media.info" -> {
        if ("fail" in args.text("url")) throw EngineException(null, "There’s no video or audio that can be downloaded at this address.", "unsupportedSite")
        json.encodeToJsonElement(MediaInfo.serializer(), DemoData.mediaInfo(args.text("url")))
      }
      "media.add" -> {
        val info = json.decodeFromJsonElement(MediaInfo.serializer(), args["info"]!!)
        val options = json.decodeFromJsonElement(MediaOptions.serializer(), args["options"]!!)
        val (place, _) = saveTo(args)
        val new = if (info.entries.isEmpty()) listOf(info.title) else info.entries.map { it.title ?: it.url }
        media = new.map { MediaItem(UUID.randomUUID().toString(), args.text("url"), it, info.author, info.duration, options = options, folder = place, stream = "demo") } + media
        sendMedia()
        JsonNull
      }
      "media.pause" -> media(ids) { it.copy(state = MediaItem.State.paused, bytesPerSecond = 0.0, eta = null) }
      "media.resume", "media.retry" -> media(ids) { it.copy(state = MediaItem.State.waiting, error = null, errorMessage = null) }
      "media.remove" -> { media = media.filter { it.id !in ids }; sendMedia(); JsonNull }
      "media.removeFinished" -> { media = media.filter { it.state != MediaItem.State.finished }; sendMedia(); JsonNull }
      else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
    }
  }

  private fun feed(update: (FeedState) -> FeedState): JsonElement {
    feeds = update(feeds)
    sendFeeds()
    return JsonNull
  }

  private fun item(args: JsonObject, update: (FeedItem) -> FeedItem) = feed { s ->
    s.copy(items = s.items.mapValues { (id, list) -> if (id == args.text("feedID")) list.map { if (it.id == args.text("itemID")) update(it) else it } else list })
  }

  private fun media(ids: List<String>, update: (MediaItem) -> MediaItem): JsonElement {
    media = media.map { if (it.id in ids) update(it) else it }
    sendMedia()
    return JsonNull
  }

  private companion object {
    val json = EngineClient.json
    /** A short clip that the debug app has in it. */
    const val DEMO_FILM = "asset:///demo.mp4"
  }
}
