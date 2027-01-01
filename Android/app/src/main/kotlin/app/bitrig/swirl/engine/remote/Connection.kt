package app.bitrig.swirl.engine.remote

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap

/** What a device says about itself when it connects: only names, never anything that identifies it beyond its key. */
data class DeviceDescription(val name: String, val system: String, val app: String) {
  fun json() = JsonObject(mapOf("name" to JsonPrimitive(Text.clean(name, 64)), "system" to JsonPrimitive(Text.clean(system, 64)), "app" to JsonPrimitive(Text.clean(app, 64))))
}

/** Messages of remote control's language (Docs/REMOTE.md, "Messages"), and reading them from a link before a connection is handed over. */
object Messages {
  /** Payloads this device sends. The server takes 4 MB from devices it knows, and refuses a larger frame unread. */
  const val OUTGOING = 4 shl 20

  fun of(type: String, vararg members: Pair<String, JsonElement?>) =
    JsonObject(buildMap<String, JsonElement> { put("type", JsonPrimitive(type)); members.forEach { (name, value) -> if (value != null) put(name, value) } })

  fun hello(me: DeviceDescription, intent: String? = null) = of(
    "hello", "versions" to JsonArray(RemoteProtocol.versions.map { JsonPrimitive(it) }), "capabilities" to JsonArray(RemoteProtocol.capabilities.map { JsonPrimitive(it) }),
    "device" to me.json(), "intent" to intent?.let { JsonPrimitive(it) },
  )

  fun bye(reason: String) = of("bye", "reason" to JsonPrimitive(reason))

  /** A message that can be read, with its `type`, or the reason it can't. */
  fun read(payload: ByteArray): JsonObject {
    val value = try {
      StrictJson.parse(payload)
    } catch (e: WireException) {
      throw RemoteException(RemoteProblem.invalidMessage, e.message)
    }
    val type = (value as? JsonObject).text("type")
    if (value !is JsonObject || type.isNullOrEmpty() || type.encodeToByteArray().size > 32) throw RemoteException(RemoteProblem.invalidMessage)
    return value
  }

  fun send(link: RemoteLink, message: JsonObject) {
    val frame = Frames.encode(message)
    if (frame.size - 5 > OUTGOING) throw RemoteException(RemoteProblem.tooLarge)
    try {
      link.write(frame)
    } catch (e: IOException) {
      throw RemoteException(RemoteProblem.closed, e.message)
    }
  }

  /** The next message within `timeout` milliseconds. Blocks. */
  fun receive(link: RemoteLink, frames: FrameReader, timeout: Long, clock: () -> Long = System::currentTimeMillis): JsonObject {
    val deadline = clock() + timeout
    val buffer = ByteArray(64 shl 10)
    while (true) {
      val payload = try {
        frames.next()
      } catch (e: WireException) {
        throw RemoteException(RemoteProblem.invalidMessage, e.message)
      }
      if (payload != null) return read(payload)
      val left = deadline - clock()
      if (left <= 0) throw RemoteException(RemoteProblem.timedOut)
      val count = try {
        link.read(buffer, left)
      } catch (e: IOException) {
        throw RemoteException(RemoteProblem.closed, e.message)
      }
      if (count < 0) throw RemoteException(RemoteProblem.closed)
      try {
        frames.append(buffer, count)
      } catch (e: WireException) {
        throw RemoteException(RemoteProblem.invalidMessage, e.message)
      }
    }
  }

  /** Why the server said goodbye, or that it said something else than expected. */
  fun reason(message: JsonObject) =
    if (message.text("type") == "bye") RemoteException(RemoteProblem.ofBye(message.text("reason"))) else RemoteException(RemoteProblem.invalidMessage)
}

/**
 * One connection to a paired server: calls with their answers, and the states this device watches, kept up to date with the patches
 * that arrive (RemoteConnection in RemoteKit's RemoteClient.swift). States reach the listener in the bridge's own form.
 */
class RemoteConnection private constructor(private val link: RemoteLink, val welcome: Welcome, device: DeviceSummary, private val frames: FrameReader, private val clock: () -> Long) {
  sealed interface Event {
    data class State(val topic: String, val value: JsonElement) : Event
    data class Once(val topic: String, val value: JsonElement) : Event
    /** This device's rights changed. */
    data class Device(val device: DeviceSummary, val methods: Set<String>) : Event
  }

  private class Mirror(val seq: Long, val value: JsonElement)

  @Volatile var device = device
    private set
  /** The methods this device may call there. */
  @Volatile var methods = welcome.methods
    private set
  /** Why it ended, once it has. */
  val ended = CompletableDeferred<RemoteException>()
  /** This phone's address on the connection, for a peer that's this phone. */
  val localHost: String? get() = link.localHost

  private val sending = Any()
  private var nextCall = 1L
  private val pending = ConcurrentHashMap<Long, CompletableDeferred<JsonElement>>()
  // Only the reader touches them.
  private val mirrors = HashMap<String, Mirror>()
  @Volatile private var lastMessage = clock()
  private var reader: Job? = null
  private var pinger: Job? = null

  /** Starts reading. Every event reaches `listener` on the reader's thread, in the order they came. */
  fun start(scope: CoroutineScope, listener: (Event) -> Unit) {
    reader = scope.launch(Dispatchers.IO) {
      val buffer = ByteArray(64 shl 10)
      try {
        while (isActive) {
          while (true) handle(Messages.read(frames.next() ?: break), listener)
          val count = link.read(buffer)
          if (count < 0) throw RemoteException(RemoteProblem.closed)
          frames.append(buffer, count)
        }
      } catch (e: RemoteException) {
        finish(e)
      } catch (e: WireException) {
        finish(RemoteException(RemoteProblem.invalidMessage, e.message))
      } catch (e: IOException) {
        finish(RemoteException(RemoteProblem.closed, e.message))
      }
    }
    pinger = scope.launch(Dispatchers.IO) {
      while (isActive) {
        delay(RemoteProtocol.PING_EVERY)
        // A connection that says nothing for this long is gone, even if the system hasn't noticed.
        if (clock() - lastMessage > RemoteProtocol.SILENCE) return@launch finish(RemoteException(RemoteProblem.timedOut))
        quietly { send(Messages.of("ping", "n" to JsonPrimitive(clock() / 1000))) }
      }
    }
  }

  /**
   * Calls a method of the bridge's language on the server.
   * @param once A key of the call's own. When the same call comes again with it after a lost connection, the server gives the first one's
   *   answer instead of doing it twice.
   */
  suspend fun call(method: String, arguments: JsonObject, once: String?): JsonElement {
    ended.takeIf { it.isCompleted }?.let { throw RemoteException(RemoteProblem.closed) }
    val answer = CompletableDeferred<JsonElement>()
    val id = withContext(Dispatchers.IO) {
      // Ids only go up on one connection, so they're handed out in the order the calls leave.
      synchronized(sending) {
        val id = nextCall++
        pending[id] = answer
        try {
          Messages.send(
            link, Messages.of("call", "id" to JsonPrimitive(id), "method" to JsonPrimitive(method), "arguments" to arguments, "once" to once?.let { JsonPrimitive(it) }))
        } catch (e: RemoteException) {
          pending.remove(id)
          throw e
        }
        id
      }
    }
    // Waiting calls fail together when the connection ends, which may have happened while this one was sent.
    if (ended.isCompleted && pending.remove(id) != null) throw RemoteException(RemoteProblem.closed)
    return withTimeoutOrNull(RemoteProtocol.ANSWER_WAIT) { answer.await() } ?: run {
      pending.remove(id)
      throw RemoteException(RemoteProblem.timedOut)
    }
  }

  /** Starts getting these states and events: each state comes whole first, then with every change. */
  fun watch(topics: Collection<String>) = quietly { send(Messages.of("watch", "topics" to JsonArray(topics.map { JsonPrimitive(it) }))) }

  /** Says goodbye and ends the connection. */
  fun close() {
    if (ended.isCompleted) return
    quietly { send(Messages.bye("leaving")) }
    finish(RemoteException(RemoteProblem.closed))
  }

  private fun send(message: JsonObject) = synchronized(sending) { Messages.send(link, message) }

  private fun quietly(work: () -> Unit) {
    try {
      work()
    } catch (e: RemoteException) {
      // The reader notices that the connection ended, and says why.
    }
  }

  private fun handle(message: JsonObject, listener: (Event) -> Unit) {
    lastMessage = clock()
    when (message.text("type")) {
      "answer" -> {
        val waiting = message.number("id")?.let { pending.remove(it) } ?: return
        if (message.containsKey("ok")) waiting.complete(message.getValue("ok")) else waiting.completeExceptionally(RemoteException.ofAnswer(message["error"]))
      }
      "state" -> {
        val topic = message.text("topic") ?: return
        val shape = RemoteTopics.states[topic] ?: return
        val seq = message.number("seq")?.takeIf { it > 0 } ?: return
        val value = message["value"] ?: return
        mirrors[topic] = Mirror(seq, value)
        listener(Event.State(topic, shape.unflatten(value)))
      }
      "change" -> {
        val topic = message.text("topic") ?: return
        val shape = RemoteTopics.states[topic] ?: return
        val seq = message.number("seq") ?: return
        val base = message.number("base") ?: return
        val patch = message["patch"] ?: return
        val mirror = mirrors[topic]
        // A change that doesn't follow the state this device has means something was missed: then the whole state comes again.
        if (mirror == null || mirror.seq != maxOf(base, 0) || seq <= base) {
          mirrors.remove(topic)
          quietly { send(Messages.of("resync", "topics" to JsonArray(listOf(JsonPrimitive(topic))))) }
          return
        }
        val value = MergePatch.apply(patch, mirror.value)
        mirrors[topic] = Mirror(seq, value)
        listener(Event.State(topic, shape.unflatten(value)))
      }
      "event" -> {
        val topic = message.text("topic")?.takeIf { it in RemoteTopics.events } ?: return
        listener(Event.Once(topic, message["value"] ?: return))
      }
      "device" -> {
        val changed = DeviceSummary.of(message["device"]) ?: return
        device = changed
        methods = Welcome.strings(message["methods"], 512)
        listener(Event.Device(changed, methods))
      }
      "ping" -> quietly { send(Messages.of("pong", "n" to message["n"])) }
      "bye" -> throw Messages.reason(message)
      // What a newer server sends and this version doesn't know is left alone.
      else -> Unit
    }
  }

  private fun finish(problem: RemoteException) {
    if (!ended.complete(problem)) return
    // A call that was cut off may be sent again, with the same key.
    val cut = RemoteException(RemoteProblem.closed)
    for (id in pending.keys.toList()) pending.remove(id)?.completeExceptionally(cut)
    link.close()
    pinger?.cancel()
  }

  companion object {
    /** Says hello and waits for the welcome of a server that knows this device. Blocks. */
    fun greet(link: RemoteLink, me: DeviceDescription, clock: () -> Long = System::currentTimeMillis): RemoteConnection {
      val frames = FrameReader(RemoteProtocol.LIMIT)
      try {
        Messages.send(link, Messages.hello(me))
        val welcome = Messages.receive(link, frames, RemoteProtocol.GREETING_TIME, clock)
        if (welcome.text("type") != "welcome") throw Messages.reason(welcome)
        val parsed = Welcome.of(welcome)
        // A welcome without a device only offers pairing: the server no longer knows this one.
        val device = parsed.device ?: throw RemoteException(RemoteProblem.removed)
        return RemoteConnection(link, parsed, device, frames, clock)
      } catch (e: RemoteException) {
        link.close()
        throw e
      }
    }
  }
}
