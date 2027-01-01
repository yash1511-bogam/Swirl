package app.bitrig.swirl.engine.remote

import android.content.Context
import android.os.Build
import android.provider.Settings
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.RouteRules
import app.bitrig.swirl.engine.SessionUpdate
import app.bitrig.swirl.engine.Statistics
import app.bitrig.swirl.engine.SwirlEngine
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.system.trace
import app.bitrig.swirl.widget.WidgetPlaces
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File

/** One server's connection, and whether what's shown of it came on that connection or is only remembered. */
data class ServerState(val status: RemoteStatus = RemoteStatus.Stopped, val isFresh: Boolean = false, val savedAt: Long? = null)

@Serializable
private data class ServersFile(val version: Int = 1, val servers: List<PairedServer> = emptyList(), val chosen: String? = null)

/** Only the statistics of an `update`: its transfers are passed over without being read. */
@Serializable
private data class StatisticsOnly(val statistics: Statistics = Statistics())

private fun statisticsOf(text: String): Statistics? = runCatching { EngineClient.json.decodeFromString(StatisticsOnly.serializer(), text).statistics }.getOrNull()

/**
 * The Swirl servers this phone is paired with, and which one the screens show: "This device", or one of them. One for the whole
 * process, made by `Swirl`. The list is kept with the app's files that aren't backed up, since this phone's key, which the servers know
 * it by, stays in its Keystore and can't be restored elsewhere.
 */
class RemoteControl(context: Context, private val scope: CoroutineScope) {
  private val context = context.applicationContext
  private val file = File(File(this.context.noBackupFilesDir, "remote"), "servers.json")
  private val list = MutableStateFlow(emptyList<PairedServer>())
  val servers: StateFlow<List<PairedServer>> = list
  private val choice = MutableStateFlow<String?>(null)
  /** The server the screens show, or null for this device. */
  val chosen: StateFlow<String?> = choice
  private val shown = MutableStateFlow(emptyMap<String, ServerState>())
  val states: StateFlow<Map<String, ServerState>> = shown
  /** Servers in the home network, while a page looks for them. */
  val finder = ServerFinder(this.context)
  @Volatile private var isLoaded = false
  /** A list that a newer version wrote is used, but never saved over. */
  private var isNewer = false
  @Volatile private var switch: EngineSwitch? = null
  /** This phone's own `update`, as its engine last sent it, also while a server is shown (EngineSwitch). */
  internal val ownUpdate = MutableStateFlow<String?>(null)
  /** This phone's own statistics, for the parts of the pages that stay about this phone while a server is shown. Read only while asked for. */
  val ownStatistics: Flow<Statistics?> = ownUpdate.map { text -> text?.let(::statisticsOf) }.flowOn(Dispatchers.Default)
  /** This phone's own settings, as its engine last sent them, also while a server is shown (EngineSwitch). */
  internal val ownSettingsText = MutableStateFlow<String?>(null)
  private val ownSettingsReader = OwnState(JsonObject.serializer())
  /** The same for the page of this phone's network and battery, whose conditions stay this phone's while a server is shown. */
  val ownSettings: Flow<JsonObject?> = ownSettingsText.map { text -> ownSettingsReader.read(text) }.flowOn(Dispatchers.Default)
  internal val shownRoute = MutableStateFlow<ServerRoute?>(null)
  /** The route of the server that's shown, for its page, or null while this phone is shown, whose route is in its settings. */
  val serverRoute: StateFlow<ServerRoute?> = shownRoute
  private val news = MutableSharedFlow<ServerNotice>(extraBufferCapacity = 16)
  /** What finished or stopped on a paired server that isn't shown, for this phone's notifications while the app runs. */
  val notices: SharedFlow<ServerNotice> = news
  /** A connection to each paired server that isn't shown, which hears only that, while the app's engine runs (`watch`). */
  private val watchers = HashMap<String, RemoteClient>()
  private var isWatching = false
  /** What this phone keeps seeding for the servers it sent transfers to. */
  private val holds = SendHolds(File(File(this.context.noBackupFilesDir, "remote"), "holds.json"))

  init {
    // Remote control's connections go the way the route says for them, as everything else does.
    val app = this.context
    TlsLink.route = { runBlocking { RouteNetwork.ready(app, TrafficKind.RemoteControl, 15_000) ?: RouteNetwork.way(app, TrafficKind.RemoteControl) } }
    scope.launch(Dispatchers.IO) { load() }
  }

  /** Reads the list the first time it's needed. Blocks. */
  @Synchronized
  fun load() {
    if (isLoaded) return
    isLoaded = true
    if (!file.isFile || file.length() > 4L shl 20) return
    runCatching {
      val kept = EngineClient.json.decodeFromString(ServersFile.serializer(), file.readText())
      isNewer = kept.version > 1
      list.value = kept.servers.filter { KeyPin.fromHex(it.key)?.size == 32 }.distinctBy { it.id }
      choice.value = kept.chosen?.takeIf { id -> list.value.any { it.id == id } }
    }.onFailure {
      // Put aside rather than lost, and begun again.
      trace { "Couldn't read the paired servers: ${it::class.simpleName}" }
      file.renameTo(File(file.parentFile, file.name + ".unreadable"))
    }
  }

  fun server(id: String?) = list.value.firstOrNull { it.id == id }
  val chosenServer get() = server(choice.value)

  /** What the app's stores talk to: this phone's engine, or the chosen server's. */
  fun wrap(local: SwirlEngine): SwirlEngine {
    load()
    return EngineSwitch(local, this).also {
      switch = it
      it.retarget(chosenServer)
    }
  }

  /** Shows a server on every screen, or this device with null. */
  fun choose(id: String?) {
    val server = server(id)
    if (choice.value == server?.id) return
    choice.value = server?.id
    save()
    scope.launch(Dispatchers.IO) {
      switch?.retarget(server)
      rewatch()
    }
  }

  /** Keeps a server that was just paired, and shows it. */
  fun paired(server: PairedServer) {
    list.update { servers -> listOf(server) + servers.filter { it.id != server.id } }
    save()
    // Paired again, such as after it was removed there: a new connection, with the new rights.
    if (choice.value == server.id) scope.launch(Dispatchers.IO) { switch?.retarget(server, again = true) } else choose(server.id)
  }

  /**
   * Leaves a server: it forgets this device, and this device forgets it and what it kept of it.
   * @return Whether the server heard of it. If it couldn't be reached, it lists this device until its owner removes it there.
   */
  suspend fun forget(id: String): Boolean {
    val server = server(id) ?: return false
    if (choice.value == id) choose(null)
    val engine = engine(server, isShown = false)
    val hasLeft = withContext(Dispatchers.IO) { engine.leave() }
    engine.forget()
    list.update { servers -> servers.filter { it.id != id } }
    shown.update { it - id }
    save()
    withContext(Dispatchers.IO) { rewatch() }
    // Nothing here waits for it any more.
    release(withContext(Dispatchers.IO) { holds.forget(id) })
    // Its widgets keep nothing of it.
    WidgetPlaces.forget(context, id)
    return hasLeft
  }

  /**
   * After a push (RemotePush): connects to the server for a moment, and tells of what finished there since its state was last kept. The
   * server that's shown tells of it with its own events already.
   */
  suspend fun catchUp(prefix: String) {
    val server = list.value.firstOrNull { it.key.startsWith(prefix) } ?: return
    if (server.id == choice.value && shown.value[server.id]?.status == RemoteStatus.Connected) return
    val engine = engine(server, isShown = false)
    withContext(Dispatchers.IO) {
      engine.load()
      val before = engine.state("update")
      val after = engine.fetch("update") ?: return@withContext
      for ((id, name) in RemotePush.finished(before, after)) {
        val event = JsonObject(mapOf("id" to JsonPrimitive(id), "name" to JsonPrimitive(name)))
        // Of a server that isn't shown, it's that server's news, which opens it. Of the shown one, it's marked as its own, as its events are.
        if (server.id == choice.value) switch?.announce("completed", EngineSwitch.ofServer(event.toString(), server.id))
        else heard(server.id, "completed", event, isShown = false)
      }
    }
  }

  /** Speaks the language chosen for the app. */
  internal val words: Context get() = Languages.wrap(context)

  /** This phone's own last value of a state, while a server is shown (EngineSwitch). */
  fun localState(topic: String): String? = switch?.localState(topic)

  /** The shown server's last value of a state, also while the screens' stores still have the place shown before (EngineSwitch). */
  fun shownState(id: String, topic: String): JsonElement? = switch?.serverState(id, topic)

  /** This phone's own engine, whatever the screens show. Null before the stores have made it. */
  fun callHere(method: String, arguments: String): String? = switch?.callHere(method, arguments)

  /** This phone's own settings now, also while a server is shown, for what this phone's own services go by. Null until its engine sent them. */
  fun ownSettingsNow(): JsonObject? = ownSettingsReader.read(ownSettingsText.value)

  /** Where this phone keeps what it makes for sharing, such as a server's history as a file. */
  internal val cache: File get() = context.cacheDir

  /**
   * Changes this phone's own settings, also while a server is shown, such as its conditions: at once for the page that shows them, and
   * then in its engine, which sends them again. Throws what the engine said.
   */
  suspend fun setHere(changes: JsonObject) {
    val before = ownSettingsText.value
    ownSettingsText.value = JsonObject(ownSettingsReader.read(before).orEmpty() + changes).toString()
    val answer = withContext(Dispatchers.IO) { callHere("settings.set", changes.toString()) }
    failure(answer)?.let {
      // The page goes back to what this phone's engine has.
      ownSettingsText.compareAndSet(ownSettingsText.value, switch?.localState("settings") ?: before)
      throw it
    }
  }

  /** Changes the route of the server that's shown: at once on its page, and there, where it's checked. Throws what the server said. */
  suspend fun setServerRoute(rules: RouteRules) {
    shownRoute.update { it?.copy(rules = rules) }
    val changes = JsonObject(mapOf("route" to EngineClient.json.encodeToJsonElement(RouteRules.serializer(), rules)))
    failure(withContext(Dispatchers.IO) { switch?.setThere(changes) })?.let { throw it }
  }

  /** The error of an engine's answer, as EngineClient reads it, or null. */
  internal fun failure(answer: String?): EngineException? {
    val error = answer?.let { runCatching { EngineClient.json.parseToJsonElement(it) as? JsonObject }.getOrNull() }?.get("error") ?: return null
    val problem = error as? JsonObject
    fun text(key: String) = (problem?.get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
    return EngineException(text("title"), text("message") ?: words.getString(R.string.remote_closed), text("code"), text("detail"))
  }

  /**
   * A widget's or tile's command for a server that isn't the one shown: a connection of its own for a moment. Returns the engine
   * of that connection, whose states then are what the server had afterwards. Throws what the server said.
   */
  suspend fun order(id: String, method: String, arguments: JsonObject): RemoteEngine {
    val server = server(id) ?: throw RemoteException(RemoteProblem.closed)
    return withContext(Dispatchers.IO) { engine(server, isShown = false).also { it.load(); it.once(method, arguments) } }
  }

  /**
   * Hands this phone's transfers to a server that may not be the one shown ("Send To"), with a connection of its own, which is closed again.
   * One that runs here stays this phone's peer for the server until it has the data: the server is told where this phone listens, where its
   * rights there and this phone's route allow, and it seeds here meanwhile, past the queue and its seeding goals (SendHolds). What became of
   * each one.
   */
  suspend fun send(id: String, transfers: List<Outgoing>): List<Sent> {
    val server = server(id) ?: throw RemoteException(RemoteProblem.closed)
    return withContext(Dispatchers.IO) {
      // Others can only connect to this phone while it listens, and while the route lets peers come straight to it.
      val own = localState("update")?.let(::statisticsOf)
      val port = own?.takeIf { it.isListening && it.route.acceptsIncoming && it.listenPort > 0 }?.listenPort
      val sent = engine(server, isShown = false).send(transfers, port)
      for (one in sent) {
        val there = one.there ?: continue
        // One the person forced decides itself when it stops, and one that was there already may have finished there long ago.
        if (!one.transfer.runs || one.transfer.isForced || !one.isNew) continue
        holds.add(server.id, there, one.transfer.here)
        callHere("torrent.forceStart", JsonObject(mapOf("ids" to JsonArray(listOf(JsonPrimitive(one.transfer.here))))).toString())
      }
      sent
    }
  }

  /** Starts or stops hearing from the servers that aren't shown, as the app's engine starts and stops (EngineSwitch). Blocks. */
  internal fun watch(isRunning: Boolean) {
    synchronized(watchers) { isWatching = isRunning }
    rewatch()
    if (isRunning) release(holds.expired())
  }

  /** One connection for each paired server that isn't shown while watching, and none otherwise. Blocks, since connections close. */
  private fun rewatch() = synchronized(watchers) {
    val wanted = if (isWatching) list.value.filter { it.id != choice.value }.associateBy { it.id } else emptyMap()
    val iterator = watchers.iterator()
    while (iterator.hasNext()) {
      val (id, client) = iterator.next()
      val server = wanted[id]
      // Paired again, it has a new pairing, which a new connection uses.
      if (server == null || server.paired != client.server.paired) {
        client.stop()
        iterator.remove()
      }
    }
    for ((id, server) in wanted) if (id !in watchers) watchers[id] = watcher(server).also { it.start() }
  }

  /** Hears only what happens once there, which costs a ping now and then, and says nothing of how the connection is. */
  private fun watcher(server: PairedServer) = RemoteClient(
    server, me, TlsLink, scope,
    object : RemoteClient.Listener {
      override fun status(status: RemoteStatus) = Unit
      override fun state(topic: String, value: JsonElement) = Unit
      override fun event(topic: String, value: JsonElement) = heard(server.id, topic, value, isShown = false)
      override fun server(server: PairedServer) = changed(server)
    },
    topics = ServerNotice.TOPICS, resolve = { finder.address(it) },
  )

  /**
   * A one-time event of a paired server: a transfer that this phone seeds for it may have arrived there, and of a server that isn't shown,
   * what finished or stopped is news, which the notifications tell with this phone's own choices.
   */
  internal fun heard(id: String, topic: String, value: JsonElement, isShown: Boolean) {
    if (topic == "completed") ((value as? JsonObject)?.get("id") as? JsonPrimitive)?.takeIf { it.isString }?.content?.let { release(holds.finished(id, it)) }
    if (isShown) return
    val paired = server(id) ?: return
    ServerNotice.read(topic, value, paired)?.let { news.tryEmit(it) }
  }

  /** The same for the server that's shown, whose events come as the bridge's text, and which the screens tell of themselves (EngineSwitch). */
  internal fun heard(id: String, topic: String, json: String) {
    val value = runCatching { EngineClient.json.parseToJsonElement(json) }.getOrNull() ?: return
    heard(id, topic, value, isShown = true)
  }

  /** Lets transfers here go back to the queue and their seeding goals, where they're still forced: the person may have paused them since. */
  private fun release(ids: List<String>) {
    if (ids.isEmpty()) return
    scope.launch(Dispatchers.IO) {
      // Right after the engine started, it may not have said yet what it has.
      val text = withTimeoutOrNull(60_000) { ownUpdate.first { it != null } } ?: return@launch trace { "Couldn't let transfers seeded for a server go back to the queue" }
      val own = runCatching { EngineClient.json.decodeFromString(SessionUpdate.serializer(), text) }.getOrNull()
      val forced = ids.filter { id -> own?.torrents?.any { it.id == id && it.isForceStarted && !it.activity.isResting } == true }
      if (forced.isEmpty()) return@launch
      val answer = callHere("torrent.resume", JsonObject(mapOf("ids" to JsonArray(forced.map { JsonPrimitive(it) }))).toString())
      if (answer == null || answer.startsWith("{\"error\"")) trace { "Couldn't let transfers seeded for a server go back to the queue" }
    }
  }

  internal fun changed(server: PairedServer) {
    list.update { servers -> servers.map { if (it.id == server.id) server.copy(paired = it.paired) else it } }
    save()
  }

  internal fun report(id: String, status: RemoteStatus, isFresh: Boolean, savedAt: Long?) = shown.update { it + (id to ServerState(status, isFresh, savedAt)) }

  /** @param isShown False for a connection of its own for a moment, whose status isn't the one the screens show of that server. */
  internal fun engine(server: PairedServer, isShown: Boolean = true): RemoteEngine {
    lateinit var engine: RemoteEngine
    engine = RemoteEngine(
      context, server, me, scope, ::changed, { status, isFresh -> if (isShown) report(server.id, status, isFresh, engine.savedAt) }, resolve = { finder.address(it) })
    return engine
  }

  /** What this phone says about itself: the name the person gave it, and nothing that identifies it beyond its key. */
  val me: DeviceDescription
    get() {
      val name = runCatching { Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) }.getOrNull()?.ifBlank { null } ?: Build.MODEL.orEmpty()
      return DeviceDescription(name, "Android ${Build.VERSION.RELEASE}", "Swirl ${BuildConfig.VERSION_NAME}")
    }

  private fun save() {
    if (isNewer) return
    val text = EngineClient.json.encodeToString(ServersFile.serializer(), ServersFile(1, list.value, choice.value))
    scope.launch(Dispatchers.IO) {
      synchronized(file) {
        runCatching {
          file.parentFile?.mkdirs()
          val next = File(file.parentFile, file.name + ".new")
          next.writeText(text)
          if (!next.renameTo(file)) next.delete()
        }.onFailure { trace { "Couldn't keep the paired servers: ${it::class.simpleName}" } }
      }
    }
  }
}

