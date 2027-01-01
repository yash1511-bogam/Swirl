package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.RouteState
import app.bitrig.swirl.engine.SwirlEngine
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * This phone's engine, or the chosen server's, behind the one interface the stores know. Calls about what the screens show of a
 * server go there: transfers, video and audio, web downloads, feeds, uploads, the cloud, its categories, unfinished uploads and folders kept
 * in step, and the server's settings with its own pages: time plans and conditions, watched folders, backups and moving in, blocklists
 * and bans, trackers, the history, diagnostics, port forwarding, the check from outside and its route. Everything about this phone itself
 * stays here: its networks and the relay of its own connections, what it measures of itself, the folders it watches, and how the app looks,
 * locks and tells. Its route stays in the settings the app reads, since this phone's own connections follow it; the server's route goes to
 * its page beside it (`RemoteControl.serverRoute`). This phone's own transfers go on meanwhile, and their states wait here until "This
 * device" is chosen again.
 */
class EngineSwitch(private val local: SwirlEngine, private val control: RemoteControl) : SwirlEngine {
  override val isDemo get() = local.isDemo

  @Volatile private var deliver: ((String, String) -> Unit)? = null
  @Volatile private var remote: RemoteEngine? = null
  @Volatile private var isStarted = false
  /** The last value this phone's engine sent of each state that a server's replace on the screens, and of its settings. */
  private val localStates = ConcurrentHashMap<String, String>()
  /** The connection whose unfinished uploads are open on this phone while a server is shown: that list is this phone's screen. */
  @Volatile private var reviewing: String? = null
  /** A server's page whose files wait to be chosen on this phone: see RemoteWeb.kt. */
  private val webOffer = RemoteWebOffer()

  override fun start(options: String, onEvent: (name: String, json: String) -> Unit) {
    deliver = onEvent
    local.start(options, ::fromLocal)
    synchronized(this) {
      isStarted = true
      remote?.let {
        show(it)
        begin(it)
      }
    }
    // While the engine runs, the servers that aren't shown tell what happens once there (RemoteControl.watch).
    control.watch(true)
  }

  override fun stop() {
    control.watch(false)
    synchronized(this) {
      isStarted = false
      remote?.stop()
    }
    local.stop()
  }

  override fun call(method: String, arguments: String): String {
    val remote = remote ?: return local.call(method, arguments).also { if (method == "settings.get") remember(it) }
    return when {
      // Without a connection, what was kept answers at once rather than after waiting for one.
      method == "settings.get" -> ok(merged(remote, if (remote.connectionStatus.value == RemoteStatus.Connected) remote.call(method, arguments) else null))
      method == "settings.set" -> setSettings(remote, arguments)
      method == "unfinished.review" || method == "unfinished.close" -> review(remote, method, arguments)
      method == "history.export" -> exportHistory(remote, arguments)
      webOffer.handles(method) -> webOffer.call(remote, method, arguments, { control.words.getString(R.string.remote_invalid_argument, it) }) { deliver?.invoke("web", it) }
      method.startsWith("web.") && RemoteRights.isServed(method) -> remote.call(method, RemoteWebOffer.untyped(remote, method, arguments))
      else -> when (wayWhileShown(method)) {
        Way.server -> remote.call(method, arguments)
        Way.refused -> refusal(method)
        Way.here -> local.call(method, arguments)
      }
    }
  }

  /** Tells the app of something that happened on a server that isn't shown, such as a transfer that finished there. */
  fun announce(name: String, json: String) {
    deliver?.invoke(name, json)
  }

  /** This phone's own last value of a state, also while a server is shown: for the widgets that show this phone. */
  fun localState(topic: String): String? = localStates[topic]

  /** The shown server's last value of a state, as it came or was kept, or null while that server isn't the one shown: for its notices. */
  fun serverState(server: String, topic: String): JsonElement? = remote?.takeIf { it.server.id == server }?.state(topic)

  /** This phone's own engine, whatever the screens show: for the widgets and tiles that were set to this phone. */
  fun callHere(method: String, arguments: String): String = local.call(method, arguments)

  /** Shows another server, or this phone with null. Blocks, since it reads what was kept of the server. */
  @Synchronized
  fun retarget(server: PairedServer?, again: Boolean = false) {
    if (!again && remote?.server?.id == server?.id && (server == null || remote != null)) return
    remote?.stop()
    val engine = server?.let { control.engine(it).apply { load() } }
    remote = engine
    reviewing = null
    webOffer.forget()
    shareRoute(engine)
    if (engine != null) {
      show(engine)
      if (isStarted) begin(engine)
      return
    }
    val deliver = deliver ?: return
    for (topic in SHOWN) deliver(topic, localStates[topic] ?: "{}")
    val settings = localStates["settings"] ?: local.call("settings.get", "{}").also(::remember).let { okValue(it) as? JsonObject }?.toString()
    settings?.let { deliver("settings", it) }
  }

  /** What was kept of a server shows at once, as older, until it sends what it has now. */
  private fun show(engine: RemoteEngine) {
    val deliver = deliver ?: return
    for (topic in SHOWN) {
      val kept = engine.state(topic)
      deliver(
        topic,
        when (topic) {
          "unfinished" -> withReviewing(kept?.toString())
          "web" -> webOffer.withOffer(kept?.toString())
          // What was kept of these is read as strictly as what comes.
          "backups" -> ServerPages.backupsText(kept) ?: "{}"
          "watchedFolders" -> ServerPages.watchedText(kept) ?: "{}"
          else -> kept?.toString() ?: "{}"
        },
      )
    }
    deliver("settings", merged(engine))
  }

  private fun begin(engine: RemoteEngine) {
    val id = engine.server.id
    engine.start("") { name, json -> fromRemote(id, name, json) }
  }

  private fun fromLocal(name: String, json: String) {
    if (name in SHOWN || name == "settings") localStates[name] = json
    // The pages that stay about this phone read its own statistics from it, also while a server is shown, and its own services its settings.
    if (name == "update") control.ownUpdate.value = json
    if (name == "settings") control.ownSettingsText.value = json
    val remote = remote
    when {
      remote == null -> deliver?.invoke(name, json)
      // This phone's own settings may have changed, such as how it looks.
      name == "settings" -> deliver?.invoke(name, merged(remote))
      name in SHOWN -> Unit
      else -> deliver?.invoke(name, json)
    }
  }

  private fun fromRemote(id: String, name: String, json: String) {
    val remote = remote ?: return
    if (remote.server.id != id) return
    // A transfer that this phone handed to the server and keeps seeding for it may have arrived there (Sending.kt).
    if (name == "completed") control.heard(id, name, json)
    // The server's route is for its page only: this phone's own connections follow this phone's `route` event.
    if (name == "route" || name == "settings") shareRoute(remote)
    if (name == "route") return
    deliver?.invoke(
      name,
      when (name) {
        "settings" -> merged(remote)
        "unfinished" -> withReviewing(json)
        "web" -> webOffer.withOffer(json)
        "backups" -> ServerPages.backupsText(remote.state(name)) ?: return
        "watchedFolders" -> ServerPages.watchedText(remote.state(name)) ?: return
        "failed", "mediaFailed", "webFailed", "completed", "mediaCompleted", "webCompleted" -> ofServer(json, id)
        else -> json
      },
    )
  }

  /** What the route page shows of the server that's shown, read strictly (ServerPages.kt), or nothing while this phone is shown. */
  private fun shareRoute(engine: RemoteEngine?) {
    control.shownRoute.value = engine?.let { ServerRoute(ServerPages.routeRules(it.state("settings")), ServerPages.route(it.state("route")) ?: RouteState()) }
  }

  /**
   * Changes settings of the server that's shown that this phone has of its own too, which the settings the app reads keep as this phone's:
   * the route. Null while this phone is shown. Blocks.
   */
  fun setThere(changes: JsonObject): String? {
    val remote = remote ?: return null
    val answer = remote.call("settings.set", changes.toString())
    // Refused there, its page goes back to what the server has.
    if (isError(answer)) shareRoute(remote)
    return answer
  }

  /**
   * A server's history as a file on this phone, for sharing. Servers don't hand out the file their own engine makes, so this phone makes
   * the same one from what `history.get` answers, with the names of the server's categories.
   */
  private fun exportHistory(remote: RemoteEngine, arguments: String): String {
    val format = (parsed(arguments)?.get("format") as? JsonPrimitive)?.contentOrNull?.takeIf { it == "json" } ?: "csv"
    val answer = remote.call("history.get", "{}")
    // What the server refused is said as it said it.
    val entries = ServerHistory.entries(okValue(answer)) ?: return answer
    return try {
      val folder = File(control.cache, "engine/history").apply { mkdirs() }
      val file = File(folder, "Swirl History.$format")
      file.writeText(ServerHistory.file(entries, format, ServerHistory.categoryNames(remote.state("categories"))))
      ok(JsonObject(mapOf("path" to JsonPrimitive(file.path))).toString())
    } catch (e: java.io.IOException) {
      val error = JsonObject(mapOf("code" to JsonPrimitive("failed"), "message" to JsonPrimitive(e.localizedMessage ?: e.toString())))
      JsonObject(mapOf("error" to error)).toString()
    }
  }

  /**
   * Opens or closes the list of a server's unfinished uploads on this phone. Servers don't take that from afar, since it's their own screen,
   * so the server is asked to look, and which list is open stays here.
   */
  private fun review(remote: RemoteEngine, method: String, arguments: String): String {
    val account = if (method == "unfinished.review") (parsed(arguments)?.get("id") as? JsonPrimitive)?.contentOrNull else null
    reviewing = account
    deliver?.invoke("unfinished", withReviewing(remote.state("unfinished")?.toString()))
    return if (account == null) ok("null") else remote.call("unfinished.look", JsonObject(mapOf("id" to JsonPrimitive(account))).toString())
  }

  /** A server's unfinished uploads, with the list that's open on this phone in place of the server's own. */
  private fun withReviewing(json: String?): String {
    val state = json?.let { parsed(it) } ?: JsonObject(emptyMap())
    val open = reviewing?.let { mapOf("reviewing" to JsonPrimitive(it)) }.orEmpty()
    return JsonObject(state.filterKeys { it != "reviewing" } + open).toString()
  }

  /** The server's settings, with this phone's own in place of its for the pages that stay about this phone. */
  private fun merged(remote: RemoteEngine, fresh: String? = null): String {
    val there = fresh?.let { okValue(it) as? JsonObject } ?: remote.state("settings") as? JsonObject ?: JsonObject(emptyMap())
    val here = localStates["settings"]?.let { runCatching { EngineClient.json.parseToJsonElement(it) as? JsonObject }.getOrNull() } ?: JsonObject(emptyMap())
    return mergeSettings(there, here).toString()
  }

  private fun setSettings(remote: RemoteEngine, arguments: String): String {
    val given = runCatching { EngineClient.json.parseToJsonElement(arguments) as? JsonObject }.getOrNull() ?: JsonObject(emptyMap())
    val (here, there) = splitSettings(given)
    if (here.isNotEmpty()) {
      val answer = local.call("settings.set", JsonObject(here).toString())
      if (isError(answer)) return answer
      // This phone's engine sends its settings again, and they're merged then.
    }
    if (there.isEmpty()) return ok("null")
    val answer = remote.call("settings.set", JsonObject(there).toString())
    // Refused there, the screens go back to what the server has.
    if (isError(answer)) deliver?.invoke("settings", merged(remote))
    return answer
  }

  /** This phone's settings, as its engine answered, for when a server is chosen. */
  private fun remember(answer: String) {
    (okValue(answer) as? JsonObject)?.let {
      localStates["settings"] = it.toString()
      control.ownSettingsText.value = it.toString()
    }
  }

  private fun refusal(method: String): String {
    val words = control.words
    val text = when (RemoteRights.hereOnly(method)) {
      RemoteRights.HereOnly.files -> words.getString(R.string.remote_files_here)
      RemoteRights.HereOnly.serverFile -> words.getString(R.string.remote_file_on_server)
      null -> words.getString(R.string.remote_not_here, control.chosenServer?.name.orEmpty())
    }
    val error = JsonObject(mapOf("code" to JsonPrimitive(RemoteProblem.notOnServer.code), "message" to JsonPrimitive(text)))
    return JsonObject(mapOf("error" to error)).toString()
  }

  private fun ok(value: String) = "{\"ok\":$value}"

  private fun parsed(answer: String) = runCatching { EngineClient.json.parseToJsonElement(answer) as? JsonObject }.getOrNull()

  private fun okValue(answer: String): JsonElement? = parsed(answer)?.get("ok")

  private fun isError(answer: String) = parsed(answer)?.containsKey("error") != false

  /** Where a call goes while a server is shown. */
  enum class Way { server, refused, here }

  companion object {
    /**
     * The states of a server that replace this phone's on the screens, its backups and what its watched folders did too. Its route
     * doesn't: this phone's own connections follow this phone's.
     */
    val SHOWN = listOf("update", "media", "uploads", "feeds", "feedRules", "cloud", "categories", "unfinished", "sync", "web", "backups", "watchedFolders")

    /** Where a call goes while a server is shown, after the ones that need more than passing on: there, nowhere (saying why), or this phone. */
    internal fun wayWhileShown(method: String): Way = when {
      RemoteRights.isServed(method) -> Way.server
      RemoteRights.hereOnly(method) != null -> Way.refused
      else -> Way.here
    }

    /**
     * A failure or an end the server that's shown told of, marked as that server's, so that its notification tries it again there and not
     * in this phone's own engine, and goes by that server's list (Notifications.kt). The connection it came over says whose it is, whatever
     * the event says. What isn't an object stays as it came.
     */
    internal fun ofServer(json: String, server: String): String {
      val event = runCatching { EngineClient.json.parseToJsonElement(json) as? JsonObject }.getOrNull() ?: return json
      return JsonObject(event + ("server" to JsonPrimitive(server))).toString()
    }

    /** The server's settings, with this phone's own in place of its for the pages that stay about this phone. */
    internal fun mergeSettings(there: JsonObject, here: JsonObject) =
      JsonObject(there.filterKeys { it !in DEVICE_SETTINGS } + here.filterKeys { it in DEVICE_SETTINGS })

    /** Changed settings, as this phone's own, which its engine takes, and the server's, which go there. */
    internal fun splitSettings(given: JsonObject): Pair<Map<String, JsonElement>, Map<String, JsonElement>> =
      given.filterKeys { it in DEVICE_SETTINGS } to given.filterKeys { it !in DEVICE_SETTINGS }

    /**
     * Settings that stay this phone's while a server is chosen: how the app looks, locks and tells, when it keeps the phone awake, and its
     * route, which this phone's own connections follow, also the one to the server. Everything else is the server's while it's shown,
     * also its time plans and conditions (`queue`), watched folders, categories, blocklists, trackers and automatic backups. This phone's own
     * services read this phone's own settings meanwhile (`RemoteControl.ownSettingsNow`), and so does the page of its network and battery.
     */
    val DEVICE_SETTINGS = setOf(
      "appearance", "compactRows", "showLiveActivity", "locksApp", "notifyOnCompletion", "playCompletionSound", "notifyOnErrors", "widgetsIncludeCompleted",
      "keepAwake", "keepAwakeBatteryLevel", "localNetworkRequested", "route",
    )
  }
}

/**
 * One of this phone's own states, read from the text that EngineSwitch keeps of it (`localState`), also while a server is shown, and
 * read again only once that text changed. Null until this phone's engine sent it, or when it can't be read.
 */
class OwnState<T>(private val type: DeserializationStrategy<T>) {
  @Volatile private var last: Pair<String, T?>? = null

  fun read(text: String?): T? {
    if (text == null) return null
    last?.let { (kept, value) -> if (kept === text) return value }
    return runCatching { EngineClient.json.decodeFromString(type, text) }.getOrNull().also { last = text to it }
  }
}
