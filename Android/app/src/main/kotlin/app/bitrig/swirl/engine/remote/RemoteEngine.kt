package app.bitrig.swirl.engine.remote

import android.content.Context
import android.net.InetAddresses
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.SwirlEngine
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.trace
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import java.io.File

/**
 * The engine of a paired server, behind the same interface as the one on this phone (Docs/MOBILE.md), so that every store and screen
 * works with it unchanged. Calls go to the server; its states and events come back as the bridge's events. The last value of each state
 * is kept on this phone, so the screens show it at once, as older, while it connects.
 */
class RemoteEngine(
  private val context: Context,
  server: PairedServer,
  me: DeviceDescription,
  private val scope: CoroutineScope,
  private val changed: (PairedServer) -> Unit,
  private val report: (RemoteStatus, Boolean) -> Unit,
  connector: RemoteConnector = TlsLink,
  resolve: suspend (String) -> ServerAddress? = { null },
) : SwirlEngine {
  override val isDemo = false

  @Volatile private var onEvent: ((String, String) -> Unit)? = null
  private val cache = File(File(context.noBackupFilesDir, "remote"), "${server.id.take(64)}.json")
  @Volatile var savedAt: Long? = null
    private set
  private var saving: Job? = null

  // Typed, because the listener reads it: inferring it from itself would be a cycle.
  private val client: RemoteClient = RemoteClient(server, me, connector, scope, object : RemoteClient.Listener {
    override fun status(status: RemoteStatus) = report(status, isFresh)
    override fun state(topic: String, value: JsonElement) {
      onEvent?.invoke(topic, value.toString())
      if (topic == "update") report(this@RemoteEngine.client.status.value, isFresh)
      scheduleSave()
    }
    override fun event(topic: String, value: JsonElement) {
      onEvent?.invoke(topic, value.toString())
    }
    override fun server(server: PairedServer) = changed(server)
  }, resolve = resolve)

  val server get() = client.server
  val connectionStatus get() = client.status
  /** Whether the transfers shown came on the connection there is now, rather than being remembered. */
  val isFresh: Boolean get() = "update" in client.fresh

  /** The last known value of a state, in the bridge's form. */
  fun state(topic: String): JsonElement? = client.states[topic]

  /** Reads what was kept the last time, before anything is shown. Blocks. */
  fun load() {
    if (client.states.isNotEmpty() || !cache.isFile || cache.length() > MAXIMUM_CACHE) return
    runCatching {
      val kept = Json.parseToJsonElement(cache.readText()) as? JsonObject ?: return
      if ((kept["version"] as? JsonPrimitive)?.contentOrNull != "1") return
      savedAt = (kept["saved"] as? JsonPrimitive)?.contentOrNull?.toLongOrNull()
      (kept["states"] as? JsonObject)?.forEach { (topic, value) -> if (topic in RemoteTopics.states) client.states.putIfAbsent(topic, value) }
    }.onFailure { trace { "Couldn't read a server's last state: ${it::class.simpleName}" } }
  }

  override fun start(options: String, onEvent: (name: String, json: String) -> Unit) {
    this.onEvent = onEvent
    client.start()
  }

  override fun stop() {
    onEvent = null
    client.stop()
    saving?.cancel()
    scope.launch(Dispatchers.IO) { save() }
  }

  /** Waits for the answer, which is {"ok":…} or {"error":{…}}, like the bridge's. */
  override fun call(method: String, arguments: String): String {
    val given = runCatching { Json.parseToJsonElement(arguments) as? JsonObject }.getOrNull() ?: JsonObject(emptyMap())
    refusal(method, given)?.let { return failure(it) }
    return runBlocking {
      try {
        val answer = client.call(method, given)
        if (method in PLAYING && !isReachable(answer)) failure(RemoteException(RemoteProblem.notOnServer, serverMessage = words().getString(R.string.remote_play_not_yet)))
        else JsonObject(mapOf("ok" to answer)).toString()
      } catch (e: RemoteException) {
        failure(e)
      }
    }
  }

  /** Why a call won't be taken there, before it's sent: the rights this device has there, and what the server said it takes. */
  private fun refusal(method: String, arguments: JsonObject): RemoteException? {
    val server = client.server
    val allowed = client.connection?.methods ?: server.methods.toSet()
    val needs = RemoteRights.needs(method, arguments)
    if (needs != null && needs > server.rights) {
      return RemoteException(RemoteProblem.forbidden, serverMessage = words().getString(R.string.remote_needs_right, words().getString(rightName(needs))))
    }
    // What a newer server takes beyond this app's table is left to it.
    if (method in allowed) return null
    return RemoteException(RemoteProblem.notOnServer, serverMessage = words().getString(R.string.remote_not_here, server.name))
  }

  private fun failure(problem: RemoteException): String {
    val words = problem.words(words(), client.server.name)
    val error = buildMap<String, JsonElement> {
      put("code", JsonPrimitive(problem.code))
      put("message", JsonPrimitive(words))
      problem.detail?.let { put("detail", JsonPrimitive(it)) }
    }
    return JsonObject(mapOf("error" to JsonObject(error))).toString()
  }

  /** Addresses for playing that only work on the server itself aren't any use here. A stream it opened is read through the connection (ServerStreams.kt). */
  private fun isReachable(answer: JsonElement): Boolean {
    val url = ((answer as? JsonObject)?.get("url") as? JsonPrimitive)?.contentOrNull ?: return answer !is JsonNull
    if (url.startsWith("swirl-stream://", ignoreCase = true)) return true
    val host = url.substringAfter("://", "").substringBefore('/').substringAfterLast('@').let { if (it.startsWith("[")) it.drop(1).substringBefore(']') else it.substringBefore(':') }
    if (host.isEmpty() || host.equals("localhost", true)) return false
    // Only numbers here, so that nothing is looked up by name.
    val isNumeric = host.all { it.isDigit() || it == '.' } || ':' in host
    return !(isNumeric && runCatching { InetAddresses.parseNumericAddress(host).isLoopbackAddress }.getOrDefault(false))
  }

  private fun words() = Languages.wrap(context)

  private fun scheduleSave() {
    if (saving?.isActive == true) return
    saving = scope.launch(Dispatchers.IO) {
      // A state changes every second while something moves, and the disk only needs it now and then.
      delay(15_000)
      save()
    }
  }

  private fun save() {
    val states = client.states.filterKeys { it in RemoteTopics.states }
    if (states.isEmpty()) return
    runCatching {
      cache.parentFile?.mkdirs()
      val now = System.currentTimeMillis()
      val text = JsonObject(mapOf("version" to JsonPrimitive(1), "saved" to JsonPrimitive(now), "states" to JsonObject(states))).toString()
      val next = File(cache.parentFile, cache.name + ".new")
      next.writeText(text)
      if (!next.renameTo(cache)) next.delete() else savedAt = now
    }.onFailure { trace { "Couldn't keep a server's last state: ${it::class.simpleName}" } }
  }

  /** Forgets what was kept of this server. */
  fun forget() {
    client.states.clear()
    attempt { cache.delete() }
  }

  /** Connects for a moment and waits for the first whole value of a state on that connection, for after a push. Keeps it, too. */
  suspend fun fetch(topic: String): JsonElement? {
    client.start()
    try {
      return withTimeoutOrNull(RemoteProtocol.CONNECTION_WAIT) {
        while (topic !in client.fresh) delay(200)
        client.states[topic]
      }
    } finally {
      client.stop()
      save()
    }
  }

  /**
   * Hands this phone's transfers to the server, with a connection of its own ("Send To", Sending.kt). Each one is added there as it runs here,
   * and one that runs here gets this phone as a peer, at the address this connection comes from, when `port` says where this phone listens and
   * the rights there allow it. What became of each one.
   */
  suspend fun send(transfers: List<Outgoing>, port: Int?): List<Sent> {
    client.start()
    try {
      // A server that can't be reached isn't waited for once for each transfer.
      var unreachable: RemoteException? = null
      return transfers.map { transfer ->
        unreachable?.let { return@map Sent(transfer, null, problem = it) }
        try {
          val there = Sending.add(transfer) { method, arguments ->
            refusal(method, arguments)?.let { throw it }
            client.call(method, arguments)
          }
          val peer = port?.takeIf { transfer.runs }?.let { listening -> client.connection?.localHost?.let { Sending.peer(there, it, listening) } }
          // Without it, the server still finds this phone in the swarm, and it was added all the same.
          val isPeer = peer != null && refusal("torrent.addPeer", peer) == null && try {
            client.call("torrent.addPeer", peer)
            true
          } catch (e: RemoteException) {
            trace { "The server didn't take this phone as a peer: ${e.code}" }
            false
          }
          Sent(transfer, there, isPeer = isPeer)
        } catch (e: RemoteException) {
          if (e.problem.isFinal || e.problem in setOf(RemoteProblem.unreachable, RemoteProblem.timedOut, RemoteProblem.closed, RemoteProblem.refusedByServer)) unreachable = e
          // There already, it counts as sent, under the same ID, which is its info hash.
          if (e.code == "duplicate") Sent(transfer, transfer.here, isNew = false) else Sent(transfer, null, problem = e)
        }
      }
    } finally {
      client.stop()
    }
  }

  /**
   * One call with a connection of its own, for a widget or tile of a server that isn't the one shown. It waits a moment more for what
   * the server has afterwards, for the widgets. Throws what the server said.
   */
  suspend fun once(method: String, arguments: JsonObject): JsonElement {
    refusal(method, arguments)?.let { throw it }
    client.start()
    try {
      val answer = client.call(method, arguments)
      withTimeoutOrNull(4_000) { while ("update" !in client.fresh) delay(200) }
      return answer
    } finally {
      client.stop()
      save()
    }
  }

  /** Asks the server to forget this device, which it does at once. False when it couldn't be reached. */
  suspend fun leave(): Boolean {
    client.start()
    return try {
      client.call("remote.leave", JsonObject(emptyMap()))
      true
    } catch (e: RemoteException) {
      // Removed there already, it doesn't know this device any more either.
      e.problem == RemoteProblem.removed
    } finally {
      client.stop()
    }
  }

  companion object {
    private const val MAXIMUM_CACHE = 64L shl 20
    private val PLAYING = setOf("torrent.streamURL", "media.playURL", "cloud.playURL")

    fun rightName(right: RemoteRight) = when (right) {
      RemoteRight.look -> R.string.remote_right_look
      RemoteRight.add -> R.string.remote_right_add
      RemoteRight.control -> R.string.remote_right_control
      RemoteRight.manage -> R.string.remote_right_manage
    }
  }
}
