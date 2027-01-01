package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.attempt
import kotlinx.coroutines.*
import kotlinx.serialization.KSerializer
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.*
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.YearMonth
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Base64
import java.util.Locale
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
  /** Each transfer's web seeds, and whether they're all off, as the engine's `torrent.details` has them. */
  private val webSeeds = mutableMapOf<String, Pair<List<WebSeed>, Boolean>>()
  private var media = listOf<MediaItem>()
  private var feeds = FeedState()
  private var accounts = listOf<CloudAccount>()
  private var cloudItems = listOf<CloudItem>()
  private var uploads = listOf<Upload>()
  private var finishedUploads = 0
  private var doneUploads = listOf<FinishedUpload>()
  private var settings = mapOf<String, JsonElement>()
  private var session = 38_400_000_000L to 9_800_000_000L
  private val inspected = mutableMapOf<String, InspectedTorrent>()
  /** What Kotlin last measured about the device, and what was counted, so that conditions hold transfers back as the engine's do. */
  private var device = JsonObject(emptyMap())
  private var mobileUsed = 0L
  /** When "Check from Outside" was pressed, in seconds since 1970: see DemoReachability.kt. */
  private var checkStartedAt: Double? = null
  private var history = listOf<HistoryEntry>()
  /** Media downloads that wait with the transfers, as the engine's model holds them, to go on afterwards. */
  private var heldMedia = setOf<String>()
  private var cache = ""
  private val categories = DemoCategories({ name, json -> send(name, json) }, { torrents }, { ids, update -> change(ids, update) })
  private val feedRules = DemoFeedRules({ feeds }, { feeds = it; sendFeeds() }, { name, json -> send(name, json) })
  private val route = DemoRoute()
  private val unfinished = DemoUnfinished({ name, json -> send(name, json) }) { accounts }
  private val web = DemoWeb({ name, json -> send(name, json) }) { folder }
  private val manage = DemoCloudManage({ name, json -> send(name, json) }, { cloudItems }) { cloudItems = it }
  private val blocklists = DemoBlocklists({ settings }, { new ->
    settings = new
    sendSettings()
  }) { sendUpdate() }
  private val backups = DemoBackup({ name, json -> send(name, json) }, { torrents }) { name, size -> add(name, size, JsonObject(mapOf("paused" to JsonPrimitive(true)))) }
  private val watch = DemoWatch({ name, json -> send(name, json) }) { name -> attempt { add(name, 700_000_000, JsonObject(emptyMap())) } }

  override fun start(options: String, onEvent: (String, String) -> Unit) = synchronized(lock) {
    send = onEvent
    cache = json.parseToJsonElement(options).jsonObject["cacheDir"]?.jsonPrimitive?.contentOrNull ?: ""
    if (torrents.isEmpty()) {
      folder = json.parseToJsonElement(options).jsonObject["downloadDir"]?.jsonPrimitive?.content ?: "/storage/emulated/0/Download/Swirl"
      settings = settings + ("downloadFolderPath" to JsonPrimitive(folder)) + ("queue" to json.encodeToJsonElement(QueueRules.serializer(), QueueRules())) +
        ("uploadSlotsAutomatic" to JsonPrimitive(true))
      if (isEmpty) return@synchronized run()
      torrents = DemoData.torrents(folder)
      history = sampleHistory()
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
        sendSettings(); sendCloud(); sendFeeds(); sendMedia(); categories.sendState(); feedRules.start(isEmpty); backups.sendState(); unfinished.sendState(); manage.sendState()
        synchronized(lock) { web.start(isEmpty) }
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
  private fun sendUploads() = emit("uploads", UploadList.serializer(), UploadList(uploads, finishedUploads, doneUploads))
  private fun sendSettings() {
    send("settings", JsonObject(settings).toString())
    emit("route", RouteState.serializer(), route.state(settings))
  }

  /** What moves, as the engine says it. Samples never pause for a moment, so they need none of its patience. */
  private fun sendWork() = emit("work", WorkState.serializer(), WorkState(buildList {
    if (torrents.any { (it.activity == Activity.downloading || it.activity == Activity.fetchingMetadata) && it.downloadRate >= 1 }) add("download")
    if (torrents.any { (it.activity == Activity.downloading || it.activity == Activity.seeding) && it.uploadRate >= 1024 }) add("upload")
    if (torrents.any { it.activity == Activity.checking }) add("check")
    if (media.any { it.state == MediaItem.State.downloading || it.state == MediaItem.State.converting }) add("media")
    if (uploads.any { it.problem == null }) add("cloud")
  }, torrents.any { it.activity == Activity.seeding }))

  private fun sendUpdate() {
    val slow = settings["alternativeSpeedsEnabled"]?.jsonPrimitive?.booleanOrNull == true
    // What a condition or a plan holds back waits in the queue and says why.
    val rules = rules()
    val holding = waiting(rules)
    val held = holds(rules, holding)
    val seeding = DemoCloudSeeding.settings(settings)
    val shown = torrents.map { t ->
      val reason = held(t)
      if (reason != null && t.activity in MOVING) {
        t.copy(
          activity = if (t.activity == Activity.seeding) Activity.queuedForSeeding else Activity.queuedForDownload, downloadRate = 0.0, uploadRate = 0.0,
          eta = null, connectedPeers = 0, connectedSeeds = 0, notice = reason.message, waitReason = reason)
      } else t
    }.map { it.copy(cloudSeeding = DemoCloudSeeding.status(it, seeding)) }
    val now = ZonedDateTime.now()
    val fromPlans = alternativeFromPlans(rules, now)
    val data = rules.conditions.mobileData
    val (since, resets) = period(data.resetDay ?: 1, now)
    val statistics = Statistics(
      shown.sumOf { it.downloadRate }, shown.sumOf { it.uploadRate }, session.first, session.second, 1_840_000_000_000, 612_000_000_000,
      312, 51413, true, slow || fromPlans, fromPlans, shown.sumOf { it.connectedPeers + it.connectedSeeds },
      waiting = holding, activePlans = activePlans(rules.plans, now), nextPlanChange = nextPlanChange(rules.plans, now),
      mobileData = MobileDataUse(
        mobileUsed, data.bytes.takeIf { data.kind == MobileDataRule.Kind.limited }, since.toEpochSecond().toDouble(), resets.toEpochSecond().toDouble()),
      portMapping = demoPortMapping(), dhtNodesIPv4 = 268, dhtNodesIPv6 = 44, reachability = demoReachability(checkStartedAt),
      utp = UTPState(isOn = true, connections = shown.sumOf { it.connectedPeers + it.connectedSeeds } * 2 / 3), blocklist = blocklists.state(),
      holepunch = HolepunchState(isOn = true, connected = 3, introduced = 5),
      // Like the engine's automatic upload speed once it found where uploads slow downloads down.
      uploadSpeed = UploadSpeed(limit = 1_200_000, hurtsAt = 1_500_000).takeIf { settings["findsUploadSpeed"]?.jsonPrimitive?.booleanOrNull == true })
    emit(
      "update", SessionUpdate.serializer(),
      SessionUpdate(
        shown, statistics,
        shown.flatMap { it.labels }.groupingBy { it }.eachCount().toSortedMap().map { LabelCount(it.key, it.value) },
        shown.flatMap { it.trackerHosts }.groupingBy { it }.eachCount().entries.sortedByDescending { it.value }.map { TrackerCount(it.key, it.value) }))
  }

  // The queue, as the engine decides it

  /** The rules as the app last set them, or the engine's own if they can't be read. */
  private fun rules(): QueueRules =
    (settings["queue"] as? JsonObject)?.let { runCatching { json.decodeFromJsonElement(QueueRules.serializer(), it) }.getOrNull() } ?: QueueRules()

  /**
   * What holds back every transfer, in the engine's order: the device, what costs money, the network, whoever uses the device, and then a
   * plan that pauses them all. Whatever Kotlin didn't measure holds nothing back.
   */
  private fun waiting(rules: QueueRules): WaitReason? {
    val c = rules.conditions
    val charging = device["isCharging"]?.jsonPrimitive?.booleanOrNull
    val battery = device["batteryLevel"]?.jsonPrimitive?.doubleOrNull
    val minimum = c.minimumBattery
    val connection = device.text("connection")
    val name = device.text("wifiName")
    val data = c.mobileData
    if (c.heat != HeatRule.never && HEAT.indexOf(device.text("heat")) >= HEAT.indexOf(c.heat.name)) return WaitReason("heat", "This device is too warm.")
    if (minimum != null && charging == false && battery != null && battery < minimum) {
      return WaitReason("lowBattery", "The battery is low. Transfers continue when this device charges.")
    }
    if (c.onlyWhileCharging && charging == false) return WaitReason("notCharging", "Transfers only run while this device charges.")
    if (connection.isNotEmpty() && connection != "offline") {
      if (!c.allowsRoaming && device.flag("isRoaming")) return WaitReason("roaming", "Transfers don’t run while roaming.")
      if (connection == "cellular" && data.kind == MobileDataRule.Kind.never) return WaitReason("mobileData", "Transfers don’t use mobile data.")
      if (connection == "cellular" && data.kind == MobileDataRule.Kind.limited && mobileUsed >= (data.bytes ?: 0L)) {
        val resets = period(data.resetDay ?: 1, ZonedDateTime.now()).second
        return WaitReason("dataLimit", "This month’s mobile data is used up. Transfers continue on ${resets.format(DAY)}.", resets = resets.toEpochSecond().toDouble())
      }
      if (connection == "wifi" && (c.onlyNetworks.isNotEmpty() || c.avoidedNetworks.isNotEmpty())) {
        if (name.isEmpty()) return WaitReason("networkNameUnknown", "Swirl can’t see the name of this Wi-Fi, which your conditions ask about.")
        if (c.avoidedNetworks.any { it.equals(name, ignoreCase = true) }) return WaitReason("avoidedNetwork", "Transfers don’t run on this Wi-Fi.")
        if (c.onlyNetworks.isNotEmpty() && c.onlyNetworks.none { it.equals(name, ignoreCase = true) }) {
          return WaitReason("otherNetwork", "Transfers only run on the Wi-Fi networks you chose.")
        }
      }
    }
    val idle = c.idleSeconds
    val since = device["idleSince"]?.jsonPrimitive?.doubleOrNull
    if (idle != null && (device.flag("isInUse") || since != null && DemoData.now() - since < idle)) {
      return WaitReason("inUse", "Transfers wait while this device is in use.")
    }
    val active = activePlans(rules.plans, ZonedDateTime.now())
    return if (rules.plans.any { it.id in active && it.action.kind == PlanAction.Kind.pause && it.categories.isEmpty() }) WaitReason("timePlan", PLAN) else null
  }

  /**
   * Why each sample waits, if it does: what holds back every transfer, or a plan that pauses its category. Plans let those that were
   * started at once run, and conditions don't.
   */
  private fun holds(rules: QueueRules, holding: WaitReason?): (Torrent) -> WaitReason? {
    val active = activePlans(rules.plans, ZonedDateTime.now())
    val paused = rules.plans.filter { it.id in active && it.action.kind == PlanAction.Kind.pause }.flatMap { it.categories }.toSet()
    return { t ->
      when {
        holding != null && !(holding.kind == "timePlan" && t.isForceStarted) -> holding
        !t.isForceStarted && t.category?.let { it in paused } == true -> WaitReason("timePlan", PLAN)
        else -> null
      }
    }
  }

  /** The plans that apply at a moment, by their IDs, as the engine works it out. Days go from 1 for Sunday to 7 for Saturday. */
  private fun activePlans(plans: List<TimePlan>, at: ZonedDateTime): List<String> {
    val weekday = at.dayOfWeek.value % 7 + 1
    val previous = (weekday + 5) % 7 + 1
    val minute = at.hour * 60 + at.minute
    return plans.filter { plan ->
      val start = plan.start.coerceIn(0, 1439)
      val end = plan.end.coerceIn(0, 1440)
      when {
        !plan.isEnabled || plan.days.isEmpty() -> false
        start < end -> weekday in plan.days && minute >= start && minute < end
        // Past midnight: the evening of the day it starts, and the morning after.
        else -> (weekday in plan.days && minute >= start) || (previous in plan.days && minute < end)
      }
    }.map { it.id }
  }

  /** When the plans that apply change next, within eight days, in seconds since 1970. */
  private fun nextPlanChange(plans: List<TimePlan>, now: ZonedDateTime): Double? {
    val enabled = plans.filter { it.isEnabled && it.days.isNotEmpty() }
    if (enabled.isEmpty()) return null
    val minutes = (enabled.flatMap { listOf(it.start.coerceIn(0, 1439), it.end.coerceIn(0, 1440) % 1440) } + 0).distinct()
    val active = activePlans(enabled, now)
    // By the clock on the wall, which a change to summer time moves.
    return (0L..8L).flatMap { day -> minutes.map { now.toLocalDate().plusDays(day).atTime(LocalTime.of(it / 60, it % 60)).atZone(now.zone) } }
      .filter { it.isAfter(now) }.sortedBy { it.toEpochSecond() }.firstOrNull { activePlans(enabled, it) != active }?.toEpochSecond()?.toDouble()
  }

  /** What the plans do from one moment to another, in seconds since 1970: one span for each time that something changes. */
  private fun timeline(plans: List<TimePlan>, from: Double, to: Double): List<PlanSpan> {
    val zone = ZonedDateTime.now().zone
    val spans = mutableListOf<PlanSpan>()
    var moment = from
    while (moment < to && spans.size < 20_000) {
      val at = Instant.ofEpochMilli((moment * 1000).toLong()).atZone(zone)
      val next = min(nextPlanChange(plans, at) ?: to, to)
      spans += PlanSpan(moment, next, activePlans(plans, at))
      moment = next
    }
    return spans
  }

  /** Whether a plan for every transfer turns on the alternative limits now, which the engine shows as the schedule. */
  private fun alternativeFromPlans(rules: QueueRules, now: ZonedDateTime): Boolean {
    val active = activePlans(rules.plans, now)
    return rules.plans.any { it.id in active && it.action.kind == PlanAction.Kind.alternativeSpeeds && it.categories.isEmpty() }
  }

  /** The month of the data plan that a moment is in: from its reset day at midnight to the next one, or the last day of a shorter month. */
  private fun period(resetDay: Int, now: ZonedDateTime): Pair<ZonedDateTime, ZonedDateTime> {
    fun start(month: YearMonth) = month.atDay(min(resetDay.coerceIn(1, 31), month.lengthOfMonth())).atStartOfDay(now.zone)
    val month = YearMonth.from(now).let { if (start(it).isAfter(now)) it.minusMonths(1) else it }
    return start(month) to start(month.plusMonths(1))
  }

  /** Six weeks of what moved, by the samples' categories and trackers, the same every time. */
  private fun sampleHistory(): List<HistoryEntry> {
    val random = Random(29)
    val today = LocalDate.now()
    val sources = torrents.map { (it.category ?: "") to (it.trackerHosts.firstOrNull() ?: "") }.distinct()
    return (41 downTo 0).flatMap { back ->
      val day = today.minusDays(back.toLong()).toString()
      sources.filter { random.nextInt(4) > 0 }.map { (category, tracker) ->
        HistoryEntry(day, category, tracker, random.nextLong(80_000_000, 6_000_000_000), random.nextLong(20_000_000, 3_000_000_000), random.nextInt(3))
      }
    }.sortedWith(compareBy({ it.day }, { it.category }, { it.tracker }))
  }

  /** The history as a file in the cache, written as the engine writes it, where the app can share it from. */
  private fun exportHistory(format: String): String {
    val kind = if (format == "json") "json" else "csv"
    // The samples' categories are called like their IDs.
    fun name(category: String) = category.replaceFirstChar { it.titlecase(Locale.ENGLISH) }
    val text = if (kind == "json") {
      JsonArray(history.map { e ->
        EngineClient.json(
          "category" to e.category, "categoryName" to name(e.category), "day" to e.day, "downloaded" to e.downloaded, "finished" to e.finished,
          "tracker" to e.tracker, "uploaded" to e.uploaded)
      }).toString()
    } else {
      (listOf("Day,Category,Tracker,Downloaded,Uploaded,Finished") + history.map { e ->
        listOf(cell(e.day), cell(name(e.category)), cell(e.tracker), "${e.downloaded}", "${e.uploaded}", "${e.finished}").joinToString(",")
      }).joinToString("\r\n", postfix = "\r\n")
    }
    val file = File(File(cache.ifEmpty { System.getProperty("java.io.tmpdir") ?: "/tmp" }, "history").apply { mkdirs() }, "Swirl History.$kind")
    file.writeText(text)
    return file.path
  }

  /** A cell that a spreadsheet won't run as a formula, as the engine writes it. */
  private fun cell(text: String): String {
    val value = if (text.firstOrNull()?.let { it in "=+-@\t\r" } == true) "'$text" else text
    return if (value.any { it == ',' || it == '"' || it == '\n' || it == '\r' }) "\"" + value.replace("\"", "\"\"") + "\"" else value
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
    val rules = rules()
    val slow = settings["alternativeSpeedsEnabled"]?.jsonPrimitive?.booleanOrNull == true || alternativeFromPlans(rules, ZonedDateTime.now())
    val holding = waiting(rules)
    // Web downloads wait with the transfers while a condition or a plan holds everything back.
    web.tick(holding)
    val held = holds(rules, holding)
    val at = System.currentTimeMillis() / 1000.0
    val finished = mutableListOf<Torrent>()
    val before = session.first + session.second
    // All pictures of a set show the same moment, so nothing goes on in them. What the queue's rules hold back doesn't move either.
    torrents = if (Swirl.demoIsForStores) torrents.map(::still) else torrents.map { t ->
      if (t.activity in MOVING && held(t) != null) return@map t.copy(downloadRate = 0.0, uploadRate = 0.0, eta = null)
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
          // A paused check waits where it is, as the engine's does.
          val next = (t.checkProgress ?: 0.0) + if (t.check?.isPaused == true) 0.0 else 0.012
          val check = (t.check ?: CheckStatus()).let { if (it.isPaused) it else it.copy(progress = next, remaining = (1 - next) / 0.012, rate = 96_000_000.0) }
          if (next >= 1) t.copy(activity = if (t.progress >= 1) Activity.seeding else Activity.downloading, checkProgress = null, check = null) else t.copy(checkProgress = next, check = check)
        }
        else -> t.copy(downloadRate = 0.0, uploadRate = 0.0, eta = null, connectedPeers = if (t.activity.isResting) 0 else t.connectedPeers, connectedSeeds = 0)
      }
    }
    // What moved over mobile data counts toward the month, as the engine counts it.
    if (device.text("connection") == "cellular") mobileUsed += session.first + session.second - before
    // Media waits with the transfers, as the engine's model holds it, and goes on afterwards.
    if (holding != null && !Swirl.demoIsForStores) {
      heldMedia = heldMedia + media.filter { it.isActive }.map { it.id }
      media = media.map { if (it.isActive) it.copy(state = MediaItem.State.paused, bytesPerSecond = 0.0, eta = null) else it }
    } else if (holding == null && heldMedia.isNotEmpty()) {
      media = media.map { if (it.id in heldMedia && it.state == MediaItem.State.paused) it.copy(state = MediaItem.State.waiting) else it }
      heldMedia = emptySet()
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
        // Like a server that states no checksum: its files can be read back and compared.
        val isServer = accounts.firstOrNull { it.id == u.accountId }?.provider.let { it == CloudProvider.sftp || it == CloudProvider.ftp || it == CloudProvider.smb }
        doneUploads = listOf(FinishedUpload(u.id, u.name, u.location, u.size, if (isServer) "sizeMatches" else "checked", canCompare = isServer)) + doneUploads
        cloudItems = cloudItems.filter { it.path != u.location?.path } + CloudItem(u.location?.path ?: u.name, size = u.size, modified = at)
        null
      }
      sendUploads()
      // The notification at the end, as the engine says it once nothing is left to send.
      if (uploads.isEmpty()) emit("uploadsFinished", UploadsFinished.serializer(), UploadsFinished(1, doneUploads.firstOrNull()?.name.orEmpty()))
    }
    sendUpdate()
    sendMedia()
    sendWork()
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

  /** A web server for downloads that are going, as a sample of what the Trackers part shows. */
  private fun demoWebSeeds(t: Torrent): Pair<List<WebSeed>, Boolean> = webSeeds.getOrPut(t.id) {
    val sample = if (t.isPrivate || !t.hasMetadata) emptyList() else listOf(
      WebSeed(
        "https://mirror.example.org/pub/", "mirror.example.org", state = if (t.downloadRate > 0) WebSeed.State.downloading else WebSeed.State.idle,
        stateText = if (t.downloadRate > 0) "Downloading" else "Idle", downloadRate = t.downloadRate / 3, downloaded = (t.downloadedTotal / 3), connections = 2))
    sample to false
  }

  private fun file(torrent: Torrent) = files.getOrPut(torrent.id) { DemoData.files(torrent) }

  private fun answer(method: String, args: JsonObject): JsonElement {
    val ids = args.list("ids")
    return when (method) {
      "app.samples", "app.network", "cloud.stopPlaying", "media.cancelLookups", "app.memoryPressure", "app.cameToFront", "portMapping.retry" -> JsonNull
      "reachability.check" -> {
        if (demoReachability(checkStartedAt).check.canRun) checkStartedAt = System.currentTimeMillis() / 1000.0
        sendUpdate()
        JsonNull
      }
      "app.memoryUsage" -> memoryUsage()
      "diagnostics.report" -> DemoDiagnostics.report(args, torrents.size)
      "cloudSeeding.estimate" -> DemoCloudSeeding.estimate(torrents)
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
        // Like the engine on a phone: pieces larger than it keeps in memory wait on the device on their way to the cloud. v2 ones never do.
        val text = bytes.toString(Charsets.ISO_8859_1)
        val pieceLength = Regex("12:piece lengthi(\\d+)e").find(text)?.groupValues?.get(1)?.toLongOrNull() ?: 0L
        val isV2Only = "12:meta versioni2e" in text && "6:pieces" !in text
        val space = if (pieceLength > 16L shl 20 && !isV2Only) (2 * (pieceLength + pieceLength / 16_384 * 16 + 16_384)).let { needed ->
          TemporarySpace(needed, note = "This torrent has very large pieces. Swirl needs up to ${needed / 1_000_000} MB of temporary space on this device.")
        } else null
        val found = InspectedTorrent(UUID.randomUUID().toString(), name, 4_200_000_000, DemoData.files(sample), infoHash = sample.id, version = "hybrid", temporarySpace = space)
        inspected[found.token] = found
        json.encodeToJsonElement(InspectedTorrent.serializer(), found)
      }
      "torrent.space" -> {
        // Like the engine: nothing is needed for files that aren't chosen.
        val found = inspected[args.text("token")]
        val skipped = args["skipped"]?.jsonArray?.map { it.jsonPrimitive.content.toInt() }.orEmpty().toSet()
        val space = found?.let { torrent -> torrent.temporarySpace?.takeIf { torrent.files.any { file -> file.index !in skipped } } }
        json.encodeToJsonElement(SpaceAnswer.serializer(), SpaceAnswer(space))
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
      "torrent.recheck" -> change(ids) { rest(it, Activity.checking).copy(checkProgress = 0.0, check = CheckStatus()) }
      "check.pause" -> change(ids) { t -> t.check?.let { t.copy(check = it.copy(isPaused = true, remaining = null)) } ?: t }
      "check.resume" -> change(ids) { t -> t.check?.let { t.copy(check = it.copy(isPaused = false)) } ?: t }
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
      // Like the engine: it super seeds only while it's a full seed here.
      "torrent.setSuperSeeding" -> change(ids) { it.copy(superSeeds = args.flag("on"), isSuperSeeding = args.flag("on") && it.activity == Activity.seeding && it.destination == null) }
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
      "torrent.addWebSeed" -> {
        val t = torrents.first { it.id == args.text("id") }
        if (t.isPrivate) throw EngineException(null, "Private torrents only use the web seeds they came with.", "privateTorrent")
        val url = args.text("url")
        val (list, off) = demoWebSeeds(t)
        webSeeds[t.id] = (list.filter { it.url != url } + WebSeed(url, url.substringAfter("://").substringBefore('/'), origin = "person", state = WebSeed.State.connecting, stateText = "Connecting")) to off
        JsonNull
      }
      "torrent.removeWebSeed" -> {
        val t = torrents.first { it.id == args.text("id") }
        val (list, off) = demoWebSeeds(t)
        webSeeds[t.id] = list.filter { it.url != args.text("url") } to off
        JsonNull
      }
      "torrent.setWebSeedEnabled" -> {
        val t = torrents.first { it.id == args.text("id") }
        val (list, off) = demoWebSeeds(t)
        val on = args.flag("on")
        webSeeds[t.id] = list.map { if (it.url == args.text("url")) it.copy(isEnabled = on, state = if (on) WebSeed.State.connecting else WebSeed.State.off, stateText = if (on) "Connecting" else "Off", message = null) else it } to off
        JsonNull
      }
      "torrent.setWebSeedsEnabled" -> {
        val t = torrents.first { it.id == args.text("id") }
        webSeeds[t.id] = demoWebSeeds(t).first to !args.flag("on")
        JsonNull
      }
      "torrent.addPeer" -> JsonNull
      // The samples have no torrent files, so they're sent to a server as their links.
      "torrent.file" -> JsonNull
      "torrent.details" -> {
        val t = torrents.firstOrNull { it.id == args.text("id") } ?: throw EngineException(null, "The transfer was removed.", "notFound")
        if (!t.hasMetadata) return json.encodeToJsonElement(Details.serializer(), Details(t))
        val progress = file(t).map { if (it.index == 2) it else it.copy(progress = t.progress) }
        val (seeds, seedsAreOff) = demoWebSeeds(t)
        json.encodeToJsonElement(
          Details.serializer(), DemoData.details(t, progress, trackers.getOrPut(t.id) { DemoData.trackers(t) }).copy(webSeeds = seeds, webSeedsAreOff = seedsAreOff))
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
      // SSH: the demo has no server that asks anything, and no key it signs with.
      "ssh.answer", "ssh.decline", "ssh.signed" -> JsonNull
      "ssh.deviceKey" -> buildJsonObject {
        put("line", "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBDemo ${args.text("comment")}".trim())
        put("fingerprint", "SHA256:DemoKeyDemoKeyDemoKeyDemoKeyDemoKeyDemoKey0")
      }
      "ssh.certificate", "ssh.authority" -> throw EngineException(null, "This certificate couldn’t be read, or isn’t for this key. Use the whole line of the -cert.pub file that belongs to your key.", "invalidCertificate")
      "cloud.connect" -> {
        val values = args["values"]!!.jsonObject.mapValues { it.value.jsonPrimitive.content }
        val provider = CloudProvider.valueOf(args.text("provider"))
        // As the engine does: a service Swirl no longer works with can't be connected.
        if (provider == CloudProvider.retired) throw EngineException(null, "Swirl no longer works with this service.", "retired")
        if (values.values.any { it == "wrong" }) {
          throw EngineException(null, "These credentials weren’t accepted. Check that they’re complete and haven’t been deleted or expired.", "invalidCredentials")
        }
        val id = args.text("id").ifEmpty { UUID.randomUUID().toString() }
        val before = accounts.firstOrNull { it.id == id }
        // As the engine keeps it: without the passwords. "wrong" is refused as if the files there didn't open with it.
        val crypt = args["encryption"] as? JsonObject
        val password = crypt?.get("password")?.jsonPrimitive?.contentOrNull.orEmpty()
        if (password == "wrong") {
          throw EngineException(null, "Files in this folder can’t be opened with this password. Check the password, the second password and the name settings, or choose another folder for files with this password.", "wrongPassword")
        }
        val encryption = when {
          crypt == null -> before?.encryption
          crypt["on"]?.jsonPrimitive?.booleanOrNull == false -> null
          else -> CloudEncryption(
            runCatching { CryptNames.valueOf(crypt["names"]!!.jsonPrimitive.content) }.getOrDefault(CryptNames.standard),
            crypt["folderNames"]?.jsonPrimitive?.booleanOrNull ?: true,
            runCatching { CryptEncoding.valueOf(crypt["encoding"]!!.jsonPrimitive.content) }.getOrDefault(CryptEncoding.base32),
            crypt["folder"]?.jsonPrimitive?.contentOrNull.orEmpty().trim('/'),
            crypt["salt"]?.jsonPrimitive?.contentOrNull.orEmpty().isNotEmpty() || (password.isEmpty() && before?.encryption?.hasSalt == true),
          )
        }
        val new = CloudAccount(id, provider, args.text("name").ifEmpty { provider.title }, DemoData.now(), values.filterKeys { key -> !CloudField.valueOf(key).isCredential })
          .copy(encryption = encryption)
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
      "uploads.compare" -> {
        doneUploads = doneUploads.map { if (it.id == args.text("id")) it.copy(verification = "checked", canCompare = false, problem = null) else it }
        sendUploads()
        JsonNull
      }
      "uploads.clear" -> { doneUploads = doneUploads.filter { it.accountId != args.text("id") }; sendUploads(); JsonNull }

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

      "conditions.report" -> {
        device = args
        sendUpdate()
        JsonNull
      }
      "history.get" -> json.encodeToJsonElement(HistoryList.serializer(), HistoryList(history.filter { it.day >= args.text("since") }))
      "history.export" -> EngineClient.json("path" to exportHistory(args.text("format")))
      "history.delete" -> { history = emptyList(); JsonNull }
      "mobileData.reset" -> { mobileUsed = 0; sendUpdate(); JsonNull }
      "queue.timeline" -> {
        val from = args["from"]?.jsonPrimitive?.doubleOrNull ?: throw EngineException(null, "Missing or wrong value: from", "missing")
        val to = args["to"]?.jsonPrimitive?.doubleOrNull ?: throw EngineException(null, "Missing or wrong value: to", "missing")
        // At most a month, as the engine answers.
        json.encodeToJsonElement(PlanTimeline.serializer(), PlanTimeline(timeline(rules().plans, from, min(max(to, from), from + 31 * 86_400))))
      }
      in feedRuleMethods -> feedRules.answer(method, args)
      "route.networks", "route.setProxy", "route.useInterface", "route.pickVPN", "route.test", "route.stopTest", "route.relay", "route.addException" ->
        route.answer(method, args, settings) { rules ->
          settings = settings + ("route" to json.encodeToJsonElement(RouteRules.serializer(), rules))
          sendSettings()
        }
      else -> when {
        method.startsWith("category.") -> categories.answer(method, args)
        method.startsWith("trackers.") -> DemoTrackers.answer(method, args, torrents, trackers, settings)
        method.startsWith("blocklist.") || method.startsWith("ban.") -> blocklists.answer(method, args)
        method.startsWith("backup.") || method.startsWith("import.") -> backups.answer(method, args)
        method.startsWith("watch.") -> watch.answer(method, args)
        method.startsWith("unfinished.") -> unfinished.answer(method, args)
        method.startsWith("web.") -> web.answer(method, args)
        method.startsWith("sync.") || method in DemoCloudManage.methods -> manage.answer(method, args)
        else -> throw EngineException(null, "The sample engine doesn’t know $method.", "unknownMethod")
      }
    }
  }

  /** Who'd be using how much memory: what runs, with a few pieces when it goes to the cloud, and blocks for its peers. */
  private fun memoryUsage(): JsonElement {
    val mb = 1 shl 20
    val running = torrents.filter { it.activity == Activity.downloading || it.activity == Activity.seeding }
    val uses = running.mapIndexed { i, t ->
      t to mapOf("pieces" to if (t.destination != null) (8 + 3 * i) * mb else 0, "peers" to (1 + i % 3) * mb / 2).filterValues { it > 0 }
    }
    val byUse = uses.flatMap { it.second.entries }.groupBy({ it.key }, { it.value }).mapValues { it.value.sum() }
    val reserved = byUse.values.sum()
    fun promised(t: Torrent) = if (t.destination != null) 33 * mb else mb
    return EngineClient.json(
      "deviceClass" to "phone", "limit" to 96 * mb, "ceiling" to 96 * mb, "reserved" to reserved, "peak" to reserved + 6 * mb,
      "promised" to running.sumOf { promised(it) }, "waiting" to 0, "pressure" to "normal", "byUse" to byUse,
      "holders" to uses.map { (t, use) ->
        EngineClient.json("id" to t.id, "name" to t.name, "isTransfer" to true, "reserved" to use.values.sum(), "guaranteed" to promised(t), "byUse" to use)
      })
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
    /** What the queue stops while a condition or a plan holds it back, and shows as waiting. */
    val MOVING = setOf(Activity.downloading, Activity.fetchingMetadata, Activity.seeding)
    /** The steps of heat the engine knows, from cool to hot. */
    val HEAT = listOf("nominal", "fair", "serious", "critical")
    const val PLAN = "A time plan pauses transfers."
    val DAY: DateTimeFormatter = DateTimeFormatter.ofPattern("MMMM d", Locale.ENGLISH)
  }
}
