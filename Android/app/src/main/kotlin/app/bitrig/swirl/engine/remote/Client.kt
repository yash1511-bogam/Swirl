package app.bitrig.swirl.engine.remote

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** Waits that grow after every failed try, 1, 2, 4 … seconds and at most a minute, as RemoteClient.swift has them. */
class Backoff(private val first: Long = 1_000, private val longest: Long = 60_000) {
  private var next = first

  fun next(): Long = next.also { next = minOf(it * 2, longest) }

  fun reset() {
    next = first
  }
}

/** How the connection to one server is. */
sealed interface RemoteStatus {
  data object Stopped : RemoteStatus
  data object Connecting : RemoteStatus
  data object Connected : RemoteStatus
  /** The next try is at `until`, after this problem. */
  data class Waiting(val until: Long, val problem: RemoteException) : RemoteStatus
  /** It won't try again, such as for a device that was removed. */
  data class Ended(val problem: RemoteException) : RemoteStatus
}

/**
 * Keeps one paired server connected (RemoteClient in RemoteKit's RemoteClient.swift): it connects again after the connection is lost,
 * remembers the last value of each state, and sends a call that was cut off once more, which the server then answers without doing it
 * twice. It stops trying when the device was removed, the server's key changed, or there's no version in common.
 * @param resolve Finds a server in the home network by its name, for when none of its addresses answer.
 */
class RemoteClient(
  server: PairedServer,
  private val me: DeviceDescription,
  private val connector: RemoteConnector,
  private val scope: CoroutineScope,
  private val listener: Listener,
  private val topics: List<String> = RemoteTopics.all,
  private val resolve: suspend (String) -> ServerAddress? = { null },
  private val clock: () -> Long = System::currentTimeMillis,
  private val sleep: suspend (Long) -> Unit = { delay(it) },
) {
  interface Listener {
    fun status(status: RemoteStatus)
    /** A state's newest value, in the form of the bridge's event of that name. */
    fun state(topic: String, value: JsonElement)
    fun event(topic: String, value: JsonElement)
    /** What changed about the server: its name, addresses, or this device's rights. */
    fun server(server: PairedServer)
  }

  private sealed interface Current {
    data object None : Current
    data class Up(val connection: RemoteConnection) : Current
    data class Over(val problem: RemoteException) : Current
  }

  @Volatile var server = server
    private set
  private val shown = MutableStateFlow<RemoteStatus>(RemoteStatus.Stopped)
  val status: StateFlow<RemoteStatus> = shown
  /** The last known value of each state, also while there's no connection. */
  val states = ConcurrentHashMap<String, JsonElement>()
  /** The states that came on the connection there is now, and aren't only remembered. */
  val fresh: MutableSet<String> = ConcurrentHashMap.newKeySet()
  private val current = MutableStateFlow<Current>(Current.None)
  private var runner: Job? = null

  @Synchronized
  fun start() {
    if (runner?.isActive == true) return
    current.value = Current.None
    runner = scope.launch { run() }
  }

  @Synchronized
  fun stop() {
    runner?.cancel()
    runner = null
    (current.value as? Current.Up)?.connection?.close()
    current.value = Current.Over(RemoteException(RemoteProblem.closed))
    fresh.clear()
    set(RemoteStatus.Stopped)
  }

  /** The connection there is now, for rights and methods. */
  val connection get() = (current.value as? Current.Up)?.connection

  /** Calls a method on the server, and waits for a connection when there's none. */
  suspend fun call(method: String, arguments: JsonObject): JsonElement {
    val once = UUID.randomUUID().toString()
    var tries = 0
    var stale: RemoteConnection? = null
    while (true) {
      val connection = connected(stale)
      val takesOnce = "once" in connection.welcome.capabilities
      try {
        return connection.call(method, arguments, once.takeIf { takesOnce })
      } catch (e: RemoteException) {
        // Sent again with the same key, the server gives the first answer and doesn't do it twice. Without the key that isn't safe.
        if (e.problem != RemoteProblem.closed || !takesOnce || tries >= 2) throw e
        tries++
        stale = connection
      }
    }
  }

  /** The connection there is, or the next one, but never `stale`, which ended. */
  private suspend fun connected(stale: RemoteConnection? = null): RemoteConnection {
    // One that's over for good is an answer too, at once.
    val now = withTimeoutOrNull(RemoteProtocol.CONNECTION_WAIT) { current.first { it is Current.Over || it is Current.Up && it.connection !== stale } }
    return when (now) {
      is Current.Up -> now.connection
      is Current.Over -> throw now.problem
      // Still trying: say why the last try failed, if there was one.
      else -> throw (status.value as? RemoteStatus.Waiting)?.problem ?: RemoteException(RemoteProblem.timedOut)
    }
  }

  private suspend fun run() {
    val backoff = Backoff()
    while (currentCoroutineContext().isActive) {
      set(RemoteStatus.Connecting)
      var connection: RemoteConnection? = null
      val problem = try {
        val opened = withContext(Dispatchers.IO) { open() }
        connection = opened
        backoff.reset()
        server = server.learn(opened.welcome.server, opened.welcome, clock())
        listener.server(server)
        fresh.clear()
        opened.start(scope) { handle(it) }
        val wanted = if (opened.welcome.topics.isEmpty()) topics else topics.filter { it in opened.welcome.topics }
        // Writing to the connection blocks, and the app's scope runs on the main thread, where Android forbids that.
        withContext(Dispatchers.IO) { opened.watch(wanted) }
        current.value = Current.Up(opened)
        set(RemoteStatus.Connected)
        opened.ended.await()
      } catch (e: CancellationException) {
        withContext(NonCancellable + Dispatchers.IO) { connection?.close() }
        throw e
      } catch (e: RemoteException) {
        e
      } catch (e: Exception) {
        RemoteException(RemoteProblem.unreachable, e.message)
      }
      if (current.value is Current.Up) current.value = Current.None
      fresh.clear()
      if (problem.problem.isFinal) {
        current.value = Current.Over(problem)
        set(RemoteStatus.Ended(problem))
        return
      }
      val wait = backoff.next()
      set(RemoteStatus.Waiting(clock() + wait, problem))
      sleep(wait)
    }
  }

  /** The server's addresses one by one, and its name in the home network last. Blocks. */
  private suspend fun open(): RemoteConnection {
    val pin = server.keyBytes ?: throw RemoteException(RemoteProblem.wrongServer)
    var last = RemoteException(RemoteProblem.unreachable, server.name)
    val addresses = server.addresses.mapNotNull { ServerAddress.parse(it) }.toMutableList()
    var triedService = false
    while (true) {
      val address = addresses.removeFirstOrNull() ?: if (!triedService && server.service != null) {
        triedService = true
        resolve(server.service.orEmpty()) ?: break
      } else break
      try {
        return RemoteConnection.greet(connector.open(address, pin, false), me, clock)
      } catch (e: RemoteException) {
        if (e.problem.isFinal) throw e
        last = e
      }
    }
    throw last
  }

  private fun handle(event: RemoteConnection.Event) {
    when (event) {
      is RemoteConnection.Event.State -> {
        states[event.topic] = event.value
        fresh += event.topic
        listener.state(event.topic, event.value)
      }
      is RemoteConnection.Event.Once -> listener.event(event.topic, event.value)
      is RemoteConnection.Event.Device -> {
        server = server.copy(device = event.device, methods = event.methods.sorted())
        listener.server(server)
      }
    }
  }

  private fun set(status: RemoteStatus) {
    if (shown.value == status) return
    shown.value = status
    listener.status(status)
  }
}
