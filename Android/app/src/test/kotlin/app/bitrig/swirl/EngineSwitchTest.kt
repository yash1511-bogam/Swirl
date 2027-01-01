package app.bitrig.swirl

import app.bitrig.swirl.engine.remote.DeviceDescription
import app.bitrig.swirl.engine.remote.DeviceSummary
import app.bitrig.swirl.engine.remote.EngineSwitch
import app.bitrig.swirl.engine.remote.FrameReader
import app.bitrig.swirl.engine.remote.Frames
import app.bitrig.swirl.engine.remote.KeyPin
import app.bitrig.swirl.engine.remote.PairedServer
import app.bitrig.swirl.engine.remote.RemoteClient
import app.bitrig.swirl.engine.remote.RemoteConnector
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemoteLink
import app.bitrig.swirl.engine.remote.RemoteProblem
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteRights
import app.bitrig.swirl.engine.remote.RemoteStatus
import app.bitrig.swirl.engine.remote.ServerAddress
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The switch between this phone's engine and a paired server's: what stays on this phone while a server is shown, where each call
 * goes, and what a call gets when the server goes away while it waits for the answer.
 */
class EngineSwitchTest {
  private fun json(text: String): JsonObject = Json.parseToJsonElement(text).jsonObject

  /** Changed settings are split: how this phone looks, locks, tells and connects goes to its own engine, everything else to the server. */
  @Test
  fun whatStaysOnThePhoneStaysThere() {
    val given = json("""{"appearance":"dark","route":{"everything":"vpn"},"keepAwake":true,"uploadLimit":10,"queue":{"active":3},"categories":[]}""")
    val (here, there) = EngineSwitch.splitSettings(given)
    assertEquals(setOf("appearance", "route", "keepAwake"), here.keys)
    assertEquals(setOf("uploadLimit", "queue", "categories"), there.keys)
    assertEquals(given["route"], here["route"])
    // Every one of this phone's own settings stays here, and none of them ever goes there.
    val all = JsonObject(EngineSwitch.DEVICE_SETTINGS.associateWith { JsonPrimitive(true) })
    val (allHere, allThere) = EngineSwitch.splitSettings(all)
    assertEquals(EngineSwitch.DEVICE_SETTINGS, allHere.keys)
    assertTrue(allThere.isEmpty())
    val (none, nothing) = EngineSwitch.splitSettings(JsonObject(emptyMap()))
    assertTrue(none.isEmpty() && nothing.isEmpty())
  }

  /** The pages show the server's settings with this phone's own in place of the server's copies of those, and nothing else of this phone's. */
  @Test
  fun thePagesShowThePhonesOwnSettingsBesideTheServers() {
    val there = json("""{"appearance":"light","route":{"everything":"proxy"},"uploadLimit":10,"downloadFolderPath":"/srv/downloads"}""")
    val here = json("""{"appearance":"dark","route":{"everything":"direct"},"uploadLimit":99,"downloadFolderPath":"/storage/emulated/0/Download"}""")
    val shown = EngineSwitch.mergeSettings(there, here)
    assertEquals(json("""{"uploadLimit":10,"downloadFolderPath":"/srv/downloads","appearance":"dark","route":{"everything":"direct"}}"""), shown)
    // Without this phone's settings yet, the server's own copies of them aren't shown as if they were this phone's.
    assertEquals(json("""{"uploadLimit":10,"downloadFolderPath":"/srv/downloads"}"""), EngineSwitch.mergeSettings(there, JsonObject(emptyMap())))
  }

  /** While a server is shown, each call goes one way: there, nowhere with a reason, or this phone, and never a way it can't. */
  @Test
  fun everyCallGoesOneWay() {
    for (method in listOf("torrent.pause", "torrent.add", "feed.add", "media.add", "cloud.list", "uploads.pause", "category.add")) {
      assertEquals(method, EngineSwitch.Way.server, EngineSwitch.wayWhileShown(method))
    }
    // This phone's networks and relay, its backups' own choices, and its conditions and watched folders, which servers don't serve.
    for (method in listOf("route.networks", "route.relay", "backup.platform", "conditions.set", "watch.add")) {
      assertEquals(method, EngineSwitch.Way.here, EngineSwitch.wayWhileShown(method))
      assertFalse(method, RemoteRights.isServed(method))
    }
    for (method in listOf("media.share", "media.unshare", "web.reveal")) {
      assertEquals(method, EngineSwitch.Way.refused, EngineSwitch.wayWhileShown(method))
      assertNotNull(method, RemoteRights.hereOnly(method))
      assertFalse(method, RemoteRights.isServed(method))
    }
  }

  /**
   * The server goes away for good while it works on a call: the call ends with why, within the connection's wait rather than hanging, and
   * the server got it once, so nothing happens there twice.
   */
  @Test
  fun aServerThatGoesAwayMidCallEndsTheCall() = runBlocking {
    val key = ByteArray(91) { (it * 13 + 5).toByte() }
    val server = GoneServer(key)
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val paired = PairedServer(
      KeyPin.hex(KeyPin.fingerprint(key)), "Mac mini", addresses = listOf("192.168.1.5:7443"), device = DeviceSummary("D", "Phone", RemoteRight.control), paired = 0)
    val client = RemoteClient(paired, DeviceDescription("Phone", "Android 16", "Swirl test"), server, scope, Quiet(), sleep = { delay(10) })
    try {
      client.start()
      withTimeout(10_000) { client.status.first { it == RemoteStatus.Connected } }
      val failure = withTimeout(45_000) { runCatching { client.call("torrent.pause", JsonObject(mapOf("ids" to JsonPrimitive("a")))) }.exceptionOrNull() }
      val problem = (failure as? RemoteException)?.problem
      assertTrue("$failure", problem != null && problem in setOf(RemoteProblem.unreachable, RemoteProblem.timedOut, RemoteProblem.closed))
      assertEquals(1, server.calls.get())
      assertTrue(server.tries.get() > 1)
    } finally {
      client.stop()
      scope.cancel()
    }
  }

  /** Answers the first connection like a server, takes one call on it and goes away for good; every connection after that fails. */
  private class GoneServer(val key: ByteArray) : RemoteConnector {
    val calls = AtomicInteger()
    val tries = AtomicInteger()

    override fun open(address: ServerAddress, pin: ByteArray?, needsBinding: Boolean): RemoteLink {
      if (tries.incrementAndGet() > 1) throw RemoteException(RemoteProblem.unreachable, "gone")
      return Link(this)
    }

    fun welcome() = "{\"type\":\"welcome\",\"version\":1,\"capabilities\":[\"once\",\"patch\"],\"server\":{\"id\":\"${KeyPin.hex(KeyPin.fingerprint(key))}\"," +
      "\"name\":\"Mac mini\",\"version\":\"Swirl 1\",\"addresses\":[\"192.168.1.5:7443\"]},\"device\":{\"id\":\"D\",\"name\":\"Phone\",\"rights\":\"control\"}," +
      "\"methods\":[\"torrent.pause\"],\"topics\":[\"update\"]}"
  }

  private class Link(val server: GoneServer) : RemoteLink {
    override val ownKey = ByteArray(32)
    override val serverKey = KeyPin.fingerprint(server.key)
    override val binding: ByteArray? = null
    private val incoming = LinkedBlockingQueue<ByteArray>()
    private val frames = FrameReader(1 shl 20)
    @Volatile private var isClosed = false

    private fun answer(text: String) = incoming.put(Frames.encode(text.encodeToByteArray()))

    override fun read(into: ByteArray, timeout: Long): Int {
      val next = incoming.poll(if (timeout > 0) timeout else 10_000, TimeUnit.MILLISECONDS) ?: return if (isClosed) -1 else throw RemoteException(RemoteProblem.timedOut)
      if (next.isEmpty()) return -1
      next.copyInto(into)
      return next.size
    }

    override fun write(bytes: ByteArray) {
      if (isClosed) throw java.io.IOException("closed")
      frames.append(bytes)
      while (true) {
        val message = Json.parseToJsonElement((frames.next() ?: return).decodeToString()).jsonObject
        when (message["type"]?.jsonPrimitive?.content) {
          "hello" -> answer(server.welcome())
          "watch" -> answer("{\"type\":\"state\",\"topic\":\"update\",\"seq\":1,\"value\":{\"torrents\":{\"@items\":{},\"@order\":[]}}}")
          "call" -> {
            server.calls.incrementAndGet()
            close()
          }
        }
      }
    }

    override fun close() {
      isClosed = true
      incoming.put(ByteArray(0))
    }
  }

  private class Quiet : RemoteClient.Listener {
    override fun status(status: RemoteStatus) = Unit
    override fun state(topic: String, value: JsonElement) = Unit
    override fun event(topic: String, value: JsonElement) = Unit
    override fun server(server: PairedServer) = Unit
  }
}
