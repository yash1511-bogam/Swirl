package app.bitrig.swirl

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.SessionUpdate
import app.bitrig.swirl.engine.SwirlEngine
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.WebState
import app.bitrig.swirl.engine.demo.DemoEngine
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.store.problem
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class EngineTest {
  private val json = EngineClient.json

  @Test fun readsWhatTheBridgeSends() {
    val update = json.decodeFromString(
      SessionUpdate.serializer(),
      """{"torrents":[{"id":"ab","name":"Debian","activity":"seeding","progress":1,"isComplete":true,"somethingNew":[1],"destination":"E6-1/Films/New"}],
        "statistics":{"downloadRate":0,"listenPort":51413,"isListening":true},"labels":[{"name":"Linux","count":1}],"trackers":[]}""")
    assertEquals(Activity.seeding, update.torrents[0].activity)
    assertEquals(CloudLocation("E6-1", "Films/New"), update.torrents[0].cloud)
    assertEquals(51413, update.statistics.listenPort)
  }

  @Test fun unknownValuesFallBack() {
    val item = json.decodeFromString(MediaItem.serializer(), """{"id":"1","state":"teleporting","options":{"videoFormat":"av2"},"error":{"other":{"_0":"No room"}}}""")
    assertEquals(MediaItem.State.waiting, item.state)
    assertEquals("No room", item.problem())
  }

  @Test fun piecesHaveTheirNumbersAsKeys() {
    val details = json.decodeFromString(
      Details.serializer(), """{"snapshot":{"id":"a"},"peers":[{"address":"192.0.2.1:51413","flags":"DE"}],"pieces":{"pieceCount":9,"have":"gIA=","downloading":{"3":0.5}}}""")
    assertEquals(0.5, details.pieces!!.downloading[3]!!, 0.0)
    assertEquals("192.0.2.1:51413", details.peers[0].place)
  }

  @Test fun missingValuesAreLeftOutButNullsCanBeSent() {
    assertEquals("""{"a":1}""", EngineClient.json("a" to 1, "b" to null).toString())
    assertEquals("""{"cloud":null}""", EngineClient.json("cloud" to JsonNull).toString())
    assertEquals("""{"files":{"2":0},"ids":["x"]}""", EngineClient.json("files" to mapOf(2 to 0), "ids" to setOf("x")).toString())
  }

  /** What another app shares can be there before the engine is. */
  @Test fun requestsWaitUntilTheEngineRuns() = runBlocking {
    val isReady = CompletableDeferred<Unit>()
    val engine = object : SwirlEngine {
      override val isDemo = true
      override fun start(options: String, onEvent: (String, String) -> Unit) = Unit
      override fun call(method: String, arguments: String) = if (isReady.isCompleted) """{"ok":"there"}""" else """{"error":{"message":"It isn't running"}}"""
      override fun stop() = Unit
    }
    val answer = async { EngineClient(lazyOf(engine)) { isReady.await() }.call("media.info") }
    delay(100)
    assertFalse(answer.isCompleted)
    isReady.complete(Unit)
    assertEquals("\"there\"", answer.await().toString())
  }

  @Test fun settingsHaveTheirUsualValues() {
    val settings = EngineSettings()
    assertEquals(51413, settings.listenPort)
    assertEquals(setOf(2, 3, 4, 5, 6), settings.scheduleDays)
    assertTrue(settings.confirmRemoval)
    assertNull(settings.downloadCloud)
    val changed = EngineSettings(json.parseToJsonElement("""{"listenPort":6881,"downloadCloud":{"account":"A","path":"Films"},"scheduleDays":[1,7]}""") as JsonObject)
    assertEquals(6881, changed.listenPort)
    assertEquals("Films", changed.downloadCloud?.path)
    assertEquals(setOf(1, 7), changed.scheduleDays)
  }

  @Test fun qualityIsCompatibleOnlyUpToWhatPlaysEverywhere() {
    val info = MediaInfo(qualities = listOf(2160, 1080, 720).map { MediaInfo.Quality(it) }, compatibleHeight = 1080)
    assertFalse(info.isCompatible(null))
    assertTrue(info.isCompatible(1080))
    assertTrue(info.isCompatible(1440))
    assertEquals(listOf(2160, 1080, 720, 480), MediaInfo.combining(listOf(info, MediaInfo(qualities = listOf(MediaInfo.Quality(480))))).qualities.map { it.height })
  }

  @Test fun theSampleEngineAnswers() = runBlocking {
    val engine = DemoEngine()
    val client = EngineClient(lazyOf(engine))
    val updated = CountDownLatch(2)
    var last: SessionUpdate? = null
    engine.start("""{"downloadDir":"/tmp"}""") { name, text ->
      if (name == "update") {
        last = json.decodeFromString(SessionUpdate.serializer(), text)
        updated.countDown()
      }
    }
    assertTrue(updated.await(10, TimeUnit.SECONDS))
    val id = last!!.torrents.first { it.activity == Activity.downloading }.id
    client.call("torrent.pause", "ids" to listOf(id))
    assertEquals(Activity.paused, last.torrents.first { it.id == id }.activity)
    assertEquals(id, client.call(Details.serializer(), "torrent.details", "id" to id).snapshot.id)
    client.call("torrent.moveInQueue", "ids" to listOf(id), "to" to 3)
    assertEquals(3, last.torrents.first { it.id == id }.queuePosition)
    assertThrows(EngineException::class.java) { runBlocking { client.call("torrent.addMagnet", "uri" to "https://example.org") } }
    engine.stop()
  }

  /** A web download's own speed limit, as Engine+Web.swift sends it, and as the sample engine keeps it for debug builds. */
  @Test fun aWebDownloadsOwnLimitIsShown() = runBlocking {
    assertEquals(1_048_576L, json.decodeFromString(WebDownload.serializer(), """{"id":"a","speedLimit":1048576}""").speedLimit)
    assertNull(json.decodeFromString(WebDownload.serializer(), """{"id":"a"}""").speedLimit)
    val engine = DemoEngine()
    val client = EngineClient(lazyOf(engine))
    val shown = AtomicReference<WebState?>(null)
    val loaded = CountDownLatch(1)
    engine.start("""{"downloadDir":"/tmp"}""") { name, text ->
      if (name == "web") {
        val state = json.decodeFromString(WebState.serializer(), text)
        shown.set(state)
        if (state.downloads.isNotEmpty()) loaded.countDown()
      }
    }
    assertTrue(loaded.await(10, TimeUnit.SECONDS))
    val id = shown.get()!!.downloads.first().id
    client.call("web.setSpeedLimit", "id" to id, "limit" to 512 * 1024)
    assertEquals(512L * 1024, shown.get()!!.downloads.first { it.id == id }.speedLimit)
    // Without a number there's no limit of its own.
    client.call("web.setSpeedLimit", "id" to id)
    assertNull(shown.get()!!.downloads.first { it.id == id }.speedLimit)
    engine.stop()
  }
}
