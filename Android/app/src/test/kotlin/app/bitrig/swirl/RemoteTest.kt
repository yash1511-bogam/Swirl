package app.bitrig.swirl

import app.bitrig.swirl.engine.remote.Backoff
import app.bitrig.swirl.engine.remote.DeviceDescription
import app.bitrig.swirl.engine.remote.DeviceSummary
import app.bitrig.swirl.engine.remote.FrameReader
import app.bitrig.swirl.engine.remote.Frames
import app.bitrig.swirl.engine.remote.KeyPin
import app.bitrig.swirl.engine.remote.LengthValues
import app.bitrig.swirl.engine.remote.MergePatch
import app.bitrig.swirl.engine.remote.PairedServer
import app.bitrig.swirl.engine.remote.PairingLink
import app.bitrig.swirl.engine.remote.PinnedTrust
import app.bitrig.swirl.engine.remote.RemoteClient
import app.bitrig.swirl.engine.remote.RemoteConnector
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemoteLink
import app.bitrig.swirl.engine.remote.RemotePairing
import app.bitrig.swirl.engine.remote.RemoteProblem
import app.bitrig.swirl.engine.remote.RemotePush
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteRights
import app.bitrig.swirl.engine.remote.RemoteStatus
import app.bitrig.swirl.engine.remote.RemoteTopics
import app.bitrig.swirl.engine.remote.ServerAddress
import app.bitrig.swirl.engine.remote.StrictJson
import app.bitrig.swirl.engine.remote.WireException
import app.bitrig.swirl.ui.detail.TransferRights
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Remote control on Android: the language of Docs/REMOTE.md as the Kotlin client speaks it, without any network. */
class RemoteTest {
  private fun json(text: String): JsonElement = Json.parseToJsonElement(text)
  private fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }

  // Frames

  @Test
  fun framesComeWholeWhateverHowTheBytesArrive() {
    val first = Frames.encode("{\"type\":\"ping\"}".encodeToByteArray())
    val second = Frames.encode("{\"type\":\"pong\"}".encodeToByteArray())
    assertArrayEquals(bytes(0, 0, 0, 16, 1), first.copyOfRange(0, 5))
    val reader = FrameReader(1_000)
    val all = first + second
    val payloads = mutableListOf<String>()
    for (byte in all) {
      reader.append(byteArrayOf(byte))
      reader.next()?.let { payloads += it.decodeToString() }
    }
    assertEquals(listOf("{\"type\":\"ping\"}", "{\"type\":\"pong\"}"), payloads)
    assertEquals(0, reader.buffered)
  }

  @Test
  fun framesOfOtherKindsAreSkipped() {
    val reader = FrameReader(1_000)
    reader.append(Frames.encode(byteArrayOf(1, 2, 3), kind = 7) + Frames.encode("{\"type\":\"a\"}".encodeToByteArray()))
    assertEquals("{\"type\":\"a\"}", reader.next()?.decodeToString())
    assertNull(reader.next())
  }

  @Test
  fun aFrameThatSaysItsTooLargeIsRefusedBeforeItsPayload() {
    val reader = FrameReader(16)
    assertThrows(WireException::class.java) { reader.append(bytes(0, 0, 0, 18)) }
    // Four gigabytes, said in four bytes, is refused just the same.
    assertThrows(WireException::class.java) { FrameReader(16).append(bytes(0xFF, 0xFF, 0xFF, 0xFF)) }
    assertThrows(WireException::class.java) { FrameReader(16).append(bytes(0, 0, 0, 0)) }
  }

  // JSON from servers

  @Test
  fun strictJsonReadsWhatServersSend() {
    val value = StrictJson.parse("{\"a\":[1,-2.5e3,true,null,\"\\u00e9\\ud83d\\ude00\"],\"b\":{}}".encodeToByteArray()).jsonObject
    assertEquals(1L, value.getValue("a").let { (it as kotlinx.serialization.json.JsonArray)[0].jsonPrimitive.long })
    assertEquals("é😀", (value.getValue("a") as kotlinx.serialization.json.JsonArray)[4].jsonPrimitive.content)
  }

  @Test
  fun strictJsonRefusesDamagedInput() {
    val damaged = listOf(
      "{\"a\":1,\"a\":2}", "{\"a\":1} x", "{\"a\":01}", "{\"a\":\"\\ud83d\"}", "{\"a\":\"tab\there\"}", "{\"a\":1" , "[1,]", "{'a':1}",
      "{\"a\":" + "1".repeat(41) + "}", "[".repeat(33) + "]".repeat(33), "",
    )
    for (text in damaged) assertThrows(text, WireException::class.java) { StrictJson.parse(text.encodeToByteArray()) }
    assertThrows(WireException::class.java) { StrictJson.parse(bytes('{'.code, '"'.code, 0xC3, '"'.code, ':'.code, '1'.code, '}'.code)) }
    // Thirty-two deep is still fine.
    StrictJson.parse(("[".repeat(32) + "]".repeat(32)).encodeToByteArray())
  }

  // Merge patches

  @Test
  fun mergePatchesFollowRfc7396() {
    val cases = listOf(
      Triple("{\"a\":\"b\"}", "{\"a\":\"c\"}", "{\"a\":\"c\"}"),
      Triple("{\"a\":\"b\"}", "{\"b\":\"c\"}", "{\"a\":\"b\",\"b\":\"c\"}"),
      Triple("{\"a\":\"b\"}", "{\"a\":null}", "{}"),
      Triple("{\"a\":[\"b\"]}", "{\"a\":\"c\"}", "{\"a\":\"c\"}"),
      Triple("{\"a\":{\"b\":\"c\"}}", "{\"a\":{\"b\":\"d\",\"c\":null}}", "{\"a\":{\"b\":\"d\"}}"),
      Triple("[1,2]", "{\"a\":\"b\",\"c\":null}", "{\"a\":\"b\"}"),
      Triple("{\"e\":null}", "{\"a\":1}", "{\"e\":null,\"a\":1}"),
    )
    for ((target, patch, result) in cases) assertEquals(json(result), MergePatch.apply(json(patch), json(target)))
    val old = json("{\"a\":{\"b\":1,\"c\":2},\"d\":3}")
    val new = json("{\"a\":{\"b\":1,\"c\":4},\"e\":5}")
    assertEquals(new, MergePatch.apply(MergePatch.diff(old, new)!!, old))
  }

  @Test
  fun listsByIdTravelAsObjectsAndComeBackAsLists() {
    val shape = RemoteTopics.states.getValue("update")
    val state = json("{\"torrents\":[{\"id\":\"a\",\"progress\":0.5},{\"id\":\"b\",\"progress\":1}],\"labels\":[{\"name\":\"x\",\"count\":1}],\"statistics\":{}}")
    val travelling = shape.flatten(state)
    assertEquals(json("[\"a\",\"b\"]"), travelling.jsonObject.getValue("torrents").jsonObject.getValue("@order"))
    assertEquals(state, shape.unflatten(travelling))
    // Only what changed travels, and a torrent that's gone is a null.
    val patch = json("{\"torrents\":{\"@items\":{\"a\":{\"progress\":0.75},\"b\":null},\"@order\":[\"a\"]}}")
    assertEquals(json("{\"torrents\":[{\"id\":\"a\",\"progress\":0.75}],\"labels\":[{\"name\":\"x\",\"count\":1}],\"statistics\":{}}"), shape.unflatten(MergePatch.apply(patch, travelling)))
    // A list in which not every item has an id of its own stays a list.
    val plain = json("{\"torrents\":[{\"id\":\"a\"},{\"name\":\"no id\"}]}")
    assertEquals(plain, shape.flatten(plain))
  }

  // The server's key

  private val p256Prefix = bytes(0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00)
  private fun key(seed: Int) = p256Prefix + byteArrayOf(4) + ByteArray(64) { (it * 7 + seed).toByte() }

  @Test
  fun theTrustManagerTakesOnlyThePairedKey() {
    val server = key(1)
    val pin = MessageDigest.getInstance("SHA-256").digest(server)
    assertArrayEquals(pin, KeyPin.fingerprint(server))
    val trust = PinnedTrust(pin)
    assertArrayEquals(pin, trust.decide(server))
    assertFalse(trust.refused)

    val other = PinnedTrust(pin)
    assertThrows(CertificateException::class.java) { other.decide(key(2)) }
    assertTrue(other.refused)
    assertNull(other.serverKey)
    // Keys of another kind, and no key at all, are refused even while pairing by code.
    val anyKey = PinnedTrust(null)
    assertThrows(CertificateException::class.java) { anyKey.decide(bytes(0x30, 0x2A) + ByteArray(42)) }
    assertThrows(CertificateException::class.java) { anyKey.decide(null) }
    assertThrows(CertificateException::class.java) { anyKey.decide(p256Prefix + byteArrayOf(2) + ByteArray(64)) }
    assertArrayEquals(KeyPin.fingerprint(key(3)), PinnedTrust(null).decide(key(3)))
    assertThrows(CertificateException::class.java) { trust.checkClientTrusted(emptyArray(), "EC") }
  }

  @Test
  fun fingerprintsReadAsTheServerShowsThem() {
    val fingerprint = ByteArray(32) { it.toByte() }
    assertEquals("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", KeyPin.hex(fingerprint))
    assertArrayEquals(fingerprint, KeyPin.fromHex(KeyPin.hex(fingerprint)))
    assertNull(KeyPin.fromHex("0g"))
    assertEquals("0001 0203", KeyPin.shown(bytes(0, 1, 2, 3)))
  }

  // Pairing

  @Test
  fun lengthsAreWrittenAsCPaceDoes() {
    assertArrayEquals(bytes(0), LengthValues.prependLength(ByteArray(0)))
    assertArrayEquals(bytes(4, 0x31, 0x32, 0x33, 0x34), LengthValues.prependLength("1234".encodeToByteArray()))
    assertArrayEquals(bytes(0x7F), LengthValues.prependLength(ByteArray(127)).copyOfRange(0, 1))
    assertArrayEquals(bytes(0x80, 0x01), LengthValues.prependLength(ByteArray(128)).copyOfRange(0, 2))
    assertArrayEquals(
      bytes(4, 0x31, 0x32, 0x33, 0x34, 1, 0x35, 0, 3, 0x36, 0x37, 0x38),
      LengthValues.cat("1234".encodeToByteArray(), "5".encodeToByteArray(), ByteArray(0), "678".encodeToByteArray()),
    )
  }

  @Test
  fun typedCodesAreReadAsTheServerReadsThem() {
    assertEquals("12345678", RemotePairing.normalize("1234 5678"))
    assertEquals("12345678", RemotePairing.normalize("1234-5678"))
    assertEquals("12345678", RemotePairing.normalize("١٢٣٤٥٦٧٨"))
    assertNull(RemotePairing.normalize("1234567"))
    assertNull(RemotePairing.normalize("1234 5678 9"))
    assertNull(RemotePairing.normalize("1234567a"))
  }

  private val k = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
  private val s = "AAECAwQFBgcICQoLDA0ODw"

  @Test
  fun pairingLinksAreReadStrictly() {
    val link = PairingLink.parse("swirl://pair?v=1&k=$k&s=$s&a=192.168.1.5%3A7443&a=%5Bfe80%3A%3A1%5D%3A7443&n=Anna%27s+Mac%20mini&e=1767225600")
    assertNotNull(link)
    link!!
    assertEquals(32, link.server.size)
    assertEquals(16, link.secret.size)
    assertEquals(listOf(ServerAddress("192.168.1.5", 7443), ServerAddress("fe80::1", 7443)), link.addresses)
    assertEquals("Anna's+Mac mini", link.name)
    assertEquals(1_767_225_600_000L, link.expires)
    assertNotNull(PairingLink.parse("swirl://pair?v=1&k=$k&s=$s&b=Mac%20mini&e=1"))
    val damaged = listOf(
      "https://pair?v=1&k=$k&s=$s&a=1.2.3.4%3A1&e=1", "swirl://other?v=1&k=$k&s=$s&a=1.2.3.4%3A1&e=1", "swirl://pair?v=2&k=$k&s=$s&a=1.2.3.4%3A1&e=1",
      "swirl://pair?v=1&k=AAEC&s=$s&a=1.2.3.4%3A1&e=1", "swirl://pair?v=1&k=$k&s=$k&a=1.2.3.4%3A1&e=1", "swirl://pair?v=1&k=$k&s=$s&e=1",
      "swirl://pair?v=1&k=$k&s=$s&a=1.2.3.4%3A1", "swirl://pair?v=1&k=$k&s=$s&e=1&" + (1..9).joinToString("&") { "a=10.0.0.$it%3A7443" },
      "swirl://pair?v=1&k=$k&s=$s&a=1.2.3.4%3A1&e=1&" + "x=1&".repeat(40), "swirl://pair?v=1&k=$k&s=$s&a=1.2.3.4%3A1&e=1&n=" + "x".repeat(2_100),
    )
    for (text in damaged) assertNull(text, PairingLink.parse(text))
  }

  @Test
  fun theQrProofIsAnHmacOverBothKeysAndTheConnection() {
    val secret = ByteArray(16) { 1 }
    val client = ByteArray(32) { 2 }
    val server = ByteArray(32) { 3 }
    val binding = ByteArray(32) { 4 }
    val proof = RemotePairing.proof(secret, client, server, binding)
    val mac = javax.crypto.Mac.getInstance("HmacSHA256").apply { init(javax.crypto.spec.SecretKeySpec(secret, "HmacSHA256")) }
    assertArrayEquals(mac.doFinal(LengthValues.cat("SwirlQR1".encodeToByteArray(), client, server, binding)), proof)
    // Another connection makes another proof, so a recorded one is no use.
    assertFalse(proof.contentEquals(RemotePairing.proof(secret, client, server, ByteArray(32) { 5 })))
  }

  // Rights

  @Test
  fun rightsAreKnownBeforeAsking() {
    val none = JsonObject(emptyMap())
    assertEquals(RemoteRight.control, RemoteRights.needs("torrent.remove", none))
    assertEquals(RemoteRight.control, RemoteRights.needs("torrent.remove", JsonObject(mapOf("deleteData" to JsonPrimitive(false)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("torrent.remove", JsonObject(mapOf("deleteData" to JsonPrimitive(true)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("media.remove", JsonObject(mapOf("deleteFile" to JsonPrimitive(1)))))
    assertEquals(RemoteRight.add, RemoteRights.needs("torrent.addMagnet", none))
    assertNull(RemoteRights.needs("app.samples", none))
    // A server's cloud connections, whose addresses only a device that manages may have the server reach, as RemoteKit has it.
    assertEquals(RemoteRight.manage, RemoteRights.needs("cloud.connect", JsonObject(mapOf("trusts" to JsonPrimitive("SHA256:x")))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("cloud.remove", none))
    assertEquals(RemoteRight.look, RemoteRights.needs("cloud.accounts", none))
    assertTrue(RemoteRights.isServed("torrent.pause"))
    assertFalse(RemoteRights.isServed("media.share"))
    // A server's web downloads, with what only its own screen does left here, and a typed address only for a device that manages.
    assertTrue(RemoteRights.isServed("web.add"))
    assertFalse(RemoteRights.isServed("web.reveal"))
    assertEquals(RemoteRight.add, RemoteRights.needs("web.add", JsonObject(mapOf("typed" to JsonPrimitive(false)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("web.add", JsonObject(mapOf("typed" to JsonPrimitive(true)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("web.inspect", JsonObject(mapOf("typed" to JsonPrimitive(true)))))
    assertEquals(RemoteRight.control, RemoteRights.needs("web.pause", none))
    // A new address for a download is controlling it, and one typed for the server's own network needs manage, as for adding.
    assertEquals(RemoteRight.control, RemoteRights.needs("web.replaceLink", JsonObject(mapOf("id" to JsonPrimitive("a"), "url" to JsonPrimitive("https://example.org/a")))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("web.replaceLink", JsonObject(mapOf("id" to JsonPrimitive("a"), "typed" to JsonPrimitive(true)))))
    assertTrue(RemoteRights.isServed("web.replaceLink"))
    assertEquals(RemoteRight.manage, RemoteRights.needs("web.remove", none))
    assertNull(RemoteRights.needs("web.offerPage", none))
    assertTrue("web" in RemoteTopics.states && "webCompleted" in RemoteTopics.events)
    // Finished uploads of a server tell here as this phone's own do (RemoteKit's MergePatch.swift).
    assertTrue("uploadsFinished" in RemoteTopics.events && "uploadsFinished" in RemoteTopics.all)
    // A server's categories, unfinished uploads, folders kept in step and streams, as RemoteKit's table has them.
    assertTrue(RemoteRights.isServed("category.save"))
    assertEquals(RemoteRight.manage, RemoteRights.needs("category.save", none))
    assertEquals(RemoteRight.control, RemoteRights.needs("category.assign", none))
    assertEquals(RemoteRight.look, RemoteRights.needs("category.preview", none))
    assertEquals(RemoteRight.control, RemoteRights.needs("sync.run", JsonObject(mapOf("confirmed" to JsonPrimitive(false)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("sync.run", JsonObject(mapOf("confirmed" to JsonPrimitive(true)))))
    assertEquals(RemoteRight.manage, RemoteRights.needs("unfinished.remove", none))
    assertEquals(RemoteRight.control, RemoteRights.needs("stream.read", none))
    assertTrue(RemoteRights.isServed("stream.read") && RemoteRights.isServed("sync.add") && RemoteRights.isServed("unfinished.look"))
    assertTrue(listOf("categories", "unfinished", "sync").all { it in RemoteTopics.states })
  }

  /** The files that arrived in a server's cloud, the estimate before seeding from it and the temporary space of an add, as RemoteKit's table has them. */
  @Test
  fun aServersUploadsEstimateAndSpaceNeedWhatTheServerAsks() {
    val none = JsonObject(emptyMap())
    assertEquals(RemoteRight.look, RemoteRights.needs("cloudSeeding.estimate", none))
    assertEquals(RemoteRight.add, RemoteRights.needs("torrent.space", JsonObject(mapOf("token" to JsonPrimitive("t")))))
    assertEquals(RemoteRight.control, RemoteRights.needs("uploads.compare", JsonObject(mapOf("id" to JsonPrimitive("a")))))
    assertEquals(RemoteRight.control, RemoteRights.needs("uploads.clear", JsonObject(mapOf("id" to JsonPrimitive("a")))))
    assertTrue(listOf("cloudSeeding.estimate", "torrent.space", "uploads.compare", "uploads.clear").all { RemoteRights.isServed(it) })
    // What's about this phone itself is never taken from afar.
    for (method in listOf("torrent.file", "pairingCode.start", "ssh.answer", "app.memoryPressure", "app.memoryUsage", "app.cameToFront")) {
      assertNull(method, RemoteRights.needs(method, none))
    }
  }

  /** A transfer's page offers what the server would take from this device, as the table above has it, and what only acts here only here. */
  @Test
  fun theTransferPageFollowsTheRights() {
    // This phone's own transfers: everything, also its own bans and its trackers in every transfer.
    assertEquals(TransferRights(controls = true, manages = true, isHere = true), TransferRights.of(null))
    // Looking at or adding to a server changes none of its transfers.
    assertEquals(TransferRights(controls = false, manages = false, isHere = false), TransferRights.of(RemoteRight.look))
    assertEquals(TransferRights(controls = false, manages = false, isHere = false), TransferRights.of(RemoteRight.add))
    assertEquals(RemoteRight.control, RemoteRights.needs("torrent.setLimits", JsonObject(emptyMap())))
    // Controlling changes them, and only managing names a new web seed for the server to visit.
    assertEquals(TransferRights(controls = true, manages = false, isHere = false), TransferRights.of(RemoteRight.control))
    assertEquals(RemoteRight.manage, RemoteRights.needs("torrent.addWebSeed", JsonObject(emptyMap())))
    assertEquals(TransferRights(controls = true, manages = true, isHere = false), TransferRights.of(RemoteRight.manage))
    // A server bans its transfer's peer for a device that may control it, and changes a tracker in every transfer for one that manages it.
    assertTrue(RemoteRights.isServed("ban.add"))
    assertTrue(RemoteRights.isServed("trackers.replace"))
    assertEquals(RemoteRight.control, RemoteRights.needs("ban.add", JsonObject(emptyMap())))
    assertEquals(RemoteRight.manage, RemoteRights.needs("trackers.replace", JsonObject(emptyMap())))
    // A server's own settings need the right to manage there.
    assertEquals(RemoteRight.manage, RemoteRights.needs("settings.set", JsonObject(emptyMap())))
  }

  @Test
  fun aPushOnlyTellsOfWhatFinishedSince() {
    val before = json("{\"torrents\":[{\"id\":\"a\",\"name\":\"A\",\"progress\":0.5},{\"id\":\"b\",\"name\":\"B\",\"progress\":1}]}")
    val after = json("{\"torrents\":[{\"id\":\"a\",\"name\":\"A\",\"progress\":1},{\"id\":\"b\",\"name\":\"B\",\"progress\":1},{\"id\":\"c\",\"name\":\"C\",\"progress\":1}]}")
    assertEquals(listOf("a" to "A"), RemotePush.finished(before, after))
    assertEquals("0123456789abcdef", RemotePush.serverOf(mapOf("server" to "0123456789ABCDEF")))
    assertNull(RemotePush.serverOf(mapOf("server" to "short")))
    assertNull(RemotePush.serverOf(mapOf("name" to "A")))
  }

  // Staying connected

  @Test
  fun waitsGrowAndStartAgainAfterAConnection() {
    val backoff = Backoff()
    assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L, 32_000L, 60_000L, 60_000L), List(8) { backoff.next() })
    backoff.reset()
    assertEquals(1_000L, backoff.next())
  }

  /** A server in memory that answers like RemoteServer: the welcome, the states, and calls, once per `once` key. */
  private class FakeServer(val key: ByteArray, val failFirst: Int = 0, val removed: Boolean = false, val cutFirstCall: Boolean = false) : RemoteConnector {
    val opened = CopyOnWriteArrayList<FakeLink>()
    val onceKeys = ConcurrentLinkedQueue<String>()
    var tries = 0

    override fun open(address: ServerAddress, pin: ByteArray?, needsBinding: Boolean): RemoteLink {
      tries++
      if (tries <= failFirst) throw RemoteException(RemoteProblem.unreachable, "test")
      return FakeLink(this, opened.size).also { opened += it }
    }

    fun welcome() = "{\"type\":\"welcome\",\"version\":1,\"capabilities\":[\"once\",\"patch\"],\"server\":{\"id\":\"${KeyPin.hex(KeyPin.fingerprint(key))}\",\"name\":\"Mac mini\",\"version\":\"Swirl 1\",\"addresses\":[\"192.168.1.5:7443\"]}," +
      "\"device\":{\"id\":\"D\",\"name\":\"Phone\",\"rights\":\"control\"},\"methods\":[\"torrent.pause\"],\"topics\":[\"update\"]}"
  }

  private class FakeLink(val server: FakeServer, val number: Int) : RemoteLink {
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
          "hello" -> answer(if (server.removed) "{\"type\":\"welcome\",\"version\":1,\"pairing\":[\"secret\"]}" else server.welcome())
          "watch" -> answer("{\"type\":\"state\",\"topic\":\"update\",\"seq\":1,\"value\":{\"torrents\":{\"@items\":{\"a\":{\"id\":\"a\"}},\"@order\":[\"a\"]}}}")
          "call" -> {
            val once = message["once"]?.jsonPrimitive?.content.orEmpty()
            server.onceKeys += once
            if (server.cutFirstCall && number == 0) close() else answer("{\"type\":\"answer\",\"id\":${message["id"]},\"ok\":{\"once\":\"$once\"}}")
          }
        }
      }
    }

    override fun close() {
      isClosed = true
      incoming.put(ByteArray(0))
    }
  }

  private fun paired(key: ByteArray) = PairedServer(
    KeyPin.hex(KeyPin.fingerprint(key)), "Mac mini", addresses = listOf("192.168.1.5:7443"), device = DeviceSummary("D", "Phone", RemoteRight.control), paired = 0)

  private class Recorder : RemoteClient.Listener {
    val states = CopyOnWriteArrayList<Pair<String, JsonElement>>()
    override fun status(status: RemoteStatus) = Unit
    override fun state(topic: String, value: JsonElement) {
      states += topic to value
    }
    override fun event(topic: String, value: JsonElement) = Unit
    override fun server(server: PairedServer) = Unit
  }

  private val me = DeviceDescription("Phone", "Android 16", "Swirl test")

  @Test
  fun theClientConnectsAgainWithGrowingWaitsAndGetsTheStatesInTheBridgesForm() = runBlocking {
    val key = key(9)
    val server = FakeServer(key, failFirst = 2)
    val waits = CopyOnWriteArrayList<Long>()
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val recorder = Recorder()
    val client = RemoteClient(paired(key), me, server, scope, recorder, sleep = { waits += it })
    try {
      client.start()
      withTimeout(10_000) { client.status.first { it == RemoteStatus.Connected } }
      assertEquals(listOf(1_000L, 2_000L), waits)
      withTimeout(10_000) { while (recorder.states.isEmpty()) kotlinx.coroutines.delay(10) }
      assertEquals("update" to json("{\"torrents\":[{\"id\":\"a\"}]}"), recorder.states.first())
      assertEquals(listOf("192.168.1.5:7443"), client.server.addresses)
    } finally {
      client.stop()
      scope.cancel()
    }
  }

  @Test
  fun aCallCutOffIsSentAgainWithTheSameKey() = runBlocking {
    val key = key(10)
    val server = FakeServer(key, cutFirstCall = true)
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val client = RemoteClient(paired(key), me, server, scope, Recorder(), sleep = {})
    try {
      client.start()
      val answer = withTimeout(20_000) { client.call("torrent.pause", JsonObject(mapOf("ids" to JsonPrimitive("a")))) }
      val keys = server.onceKeys.toList()
      assertEquals(2, keys.size)
      assertEquals(keys[0], keys[1])
      assertEquals(keys[0], answer.jsonObject.getValue("once").jsonPrimitive.content)
    } finally {
      client.stop()
      scope.cancel()
    }
  }

  @Test
  fun aRemovedDeviceStopsTrying() = runBlocking {
    val key = key(11)
    val server = FakeServer(key, removed = true)
    val waits = CopyOnWriteArrayList<Long>()
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    val client = RemoteClient(paired(key), me, server, scope, Recorder(), sleep = { waits += it })
    try {
      client.start()
      val ended = withTimeout(10_000) { client.status.first { it is RemoteStatus.Ended } } as RemoteStatus.Ended
      assertEquals(RemoteProblem.removed, ended.problem.problem)
      assertTrue(waits.isEmpty())
      assertEquals(1, server.tries)
      val refused = runCatching { client.call("torrent.pause", JsonObject(emptyMap())) }.exceptionOrNull() as? RemoteException
      assertEquals(RemoteProblem.removed, refused?.problem)
    } finally {
      client.stop()
      scope.cancel()
    }
  }
}
