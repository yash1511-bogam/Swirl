package app.bitrig.swirl

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.engine.remote.DeviceSummary
import app.bitrig.swirl.engine.remote.EngineSwitch
import app.bitrig.swirl.engine.remote.Outgoing
import app.bitrig.swirl.engine.remote.PairedServer
import app.bitrig.swirl.engine.remote.RemoteException
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteTopics
import app.bitrig.swirl.engine.remote.SendHolds
import app.bitrig.swirl.engine.remote.Sending
import app.bitrig.swirl.engine.remote.ServerNotice
import app.bitrig.swirl.ui.settings.portMappingChange
import app.bitrig.swirl.ui.settings.portMappingIsOn
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Paired servers seen from this phone: the settings pages act on the shown server's own router and pages while it's shown, "Send To"
 * hands over the torrent file with how it runs and keeps seeding until the server has it, and the servers that aren't shown tell what finished
 * there.
 */
class ServersFromHereTest {
  private fun json(text: String): JsonElement = Json.parseToJsonElement(text)
  private val film = "ab".repeat(20)
  private val song = "cd".repeat(20)
  private val server = PairedServer("01".repeat(32), "Mac mini", device = DeviceSummary("D", "Phone", RemoteRight.control), paired = 0)

  // While a server is shown

  @Test
  fun whileAServerIsShownItsOwnPagesAreItsOwn() {
    // Asking the router again and the check from outside are the server's own, which a device that manages it may ask for.
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("portMapping.retry"))
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("reachability.check"))
    assertEquals(EngineSwitch.Way.refused, EngineSwitch.wayWhileShown("media.share"))
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("torrent.pause"))
    // Its route's Test, its blocklists and the data it counted are the server's too, while this phone's networks and relay stay here.
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("route.test"))
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("blocklist.update"))
    assertEquals(EngineSwitch.Way.server, EngineSwitch.wayWhileShown("mobileData.reset"))
    assertEquals(EngineSwitch.Way.here, EngineSwitch.wayWhileShown("route.networks"))
    assertEquals(EngineSwitch.Way.here, EngineSwitch.wayWhileShown("conditions.report"))
  }

  @Test
  fun aServersUploadsEstimateAndSpaceAreAskedThere() {
    // Comparing and clearing what arrived in its cloud, the estimate before seeding from it, and the temporary space of a torrent added there.
    for (method in listOf("uploads.compare", "uploads.clear", "cloudSeeding.estimate", "torrent.space")) {
      assertEquals(method, EngineSwitch.Way.server, EngineSwitch.wayWhileShown(method))
    }
  }

  @Test
  fun aServersPortSwitchAsksNothingOfThisPhone() {
    // This phone's waits for the local network step in setup; a server's is on when it's on there.
    assertFalse(portMappingIsOn(portMapping = true, localNetworkRequested = false, isServer = false))
    assertTrue(portMappingIsOn(portMapping = true, localNetworkRequested = false, isServer = true))
    assertFalse(portMappingIsOn(portMapping = false, localNetworkRequested = true, isServer = true))
    assertEquals(listOf<Pair<String, Any?>>("portMapping" to true), portMappingChange(true, localNetworkRequested = false, isServer = true).toList())
    assertEquals(
      listOf<Pair<String, Any?>>("portMapping" to true, "localNetworkRequested" to true), portMappingChange(true, localNetworkRequested = false, isServer = false).toList())
    assertEquals(
      listOf<Pair<String, Any?>>("portMapping" to false, "localNetworkRequested" to true), portMappingChange(false, localNetworkRequested = true, isServer = false).toList())
  }

  // Send To

  private fun torrent(activity: Activity = Activity.seeding, forced: Boolean = false) = Torrent(
    film, "Film", activity, magnetURI = "magnet:?xt=urn:btih:$film", labels = listOf("Holiday"), priority = 6, isSequential = true, isForceStarted = forced)

  private val files = listOf(TorrentFile(0, listOf("Film.mkv")), TorrentFile(1, listOf("Extras.mkv"), priority = 0), TorrentFile(2, listOf("Poster.jpg"), priority = 6))

  @Test
  fun aTransferGoesAsItRunsHere() {
    val outgoing = Outgoing.of(torrent(), files, "ZmlsZQ==")
    assertTrue(outgoing.runs)
    assertEquals(mapOf(1 to 0, 2 to 6), outgoing.filePriorities)
    assertEquals(
      json("""{"paused":false,"sequential":true,"priority":6,"skipHashCheck":false,"labels":["Holiday"],"filePriorities":{"1":0,"2":6}}"""),
      JsonObject(outgoing.options()))
    // One that rests here rests there, and none of its files is named when all are as usual.
    val paused = Outgoing.of(torrent(Activity.paused).copy(labels = emptyList()), files.take(1), null)
    assertEquals(json("""{"paused":true,"sequential":true,"priority":6,"skipHashCheck":false}"""), JsonObject(paused.options()))
    assertTrue(Outgoing.of(torrent(forced = true), files, null).isForced)
  }

  @Test
  fun theFileIsLookedAtThereAndAddedWithItsToken() = runBlocking {
    val calls = mutableListOf<Pair<String, JsonObject>>()
    val there = Sending.add(Outgoing.of(torrent(), files, "ZmlsZQ==")) { method, arguments ->
      calls += method to arguments
      when (method) {
        "torrent.inspect" -> json("""{"token":"t1","name":"Film"}""")
        else -> json("""{"id":"$film"}""")
      }
    }
    assertEquals(film, there)
    assertEquals(listOf("torrent.inspect", "torrent.add"), calls.map { it.first })
    assertEquals(JsonPrimitive("ZmlsZQ=="), calls[0].second["base64"])
    assertEquals(JsonPrimitive("t1"), calls[1].second["token"])
    assertEquals(JsonPrimitive(false), calls[1].second["paused"])
  }

  @Test
  fun withoutTheFileTheLinkGoes() = runBlocking {
    val calls = mutableListOf<Pair<String, JsonObject>>()
    Sending.add(Outgoing.of(torrent(), files, null)) { method, arguments ->
      calls += method to arguments
      json("""{"id":"$film"}""")
    }
    assertEquals(listOf("torrent.addMagnet"), calls.map { it.first })
    assertEquals(JsonPrimitive("magnet:?xt=urn:btih:$film"), calls[0].second["uri"])
  }

  @Test
  fun aServersOddAnswersAreRefused() {
    fun sending(inspected: String, added: String) = runBlocking {
      Sending.add(Outgoing.of(torrent(), files, "ZmlsZQ==")) { method, _ -> json(if (method == "torrent.inspect") inspected else added) }
    }
    assertThrows(RemoteException::class.java) { sending("""{"token":""}""", """{"id":"$film"}""") }
    assertThrows(RemoteException::class.java) { sending("""{"token":"${"x".repeat(129)}"}""", """{"id":"$film"}""") }
    assertThrows(RemoteException::class.java) { sending("""{"token":"t"}""", """{"id":"../../etc"}""") }
    assertThrows(RemoteException::class.java) { sending("""{"token":"t"}""", "null") }
    assertThrows(RemoteException::class.java) { sending("""{"token":7}""", """{"id":"$film"}""") }
  }

  @Test
  fun thisPhoneIsNamedOnlyByItsAddressAndAUsablePort() {
    assertEquals(json("""{"id":"$film","host":"192.168.1.20","port":51413}"""), Sending.peer(film, "192.168.1.20", 51_413))
    assertEquals(JsonPrimitive("fd00::20"), Sending.peer(film, "fd00::20", 6_881)?.get("host"))
    assertNull(Sending.peer(film, "192.168.1.20", 22))
    assertNull(Sending.peer(film, "192.168.1.20", 70_000))
    assertNull(Sending.peer(film, "fe80::1%wlan0", 6_881))
    assertNull(Sending.peer(film, "", 6_881))
    assertTrue(Sending.isTransferID(film))
    assertFalse(Sending.isTransferID("ab".repeat(19)))
  }

  @Test
  fun seedingForAServerEndsWhenItHasTheTransfer() {
    val file = File.createTempFile("holds", ".json").apply { delete() }
    try {
      var now = 1_800_000_000_000L
      val holds = SendHolds(file) { now }
      holds.add(server.id, film, film)
      holds.add(server.id, song, song)
      holds.add("other", film, film)
      assertEquals(emptyList<String>(), holds.finished("other", song))
      // Sent to two servers, it waits for both.
      assertEquals(emptyList<String>(), holds.finished(server.id, film))
      assertEquals(listOf(film), holds.finished("other", film))
      // Kept, it's there after Swirl started again, and a week later it ends anyway.
      val again = SendHolds(file) { now }
      assertEquals(listOf(song), again.all.map { it.here })
      now += 6L * 24 * 3_600_000
      assertEquals(emptyList<String>(), again.expired())
      now += 2L * 24 * 3_600_000
      assertEquals(listOf(song), again.expired())
      assertTrue(SendHolds(file) { now }.all.isEmpty())
      // A forgotten server holds nothing.
      again.add(server.id, film, film)
      assertEquals(listOf(film), again.forget(server.id))
    } finally {
      file.delete()
    }
  }

  @Test
  fun damagedHoldsHoldNothing() {
    val file = File.createTempFile("holds", ".json")
    try {
      file.writeText("""{"version":1,"holds":[{"server":"s","there":"../x","here":"$film","since":0}]}""")
      assertTrue(SendHolds(file).all.isEmpty())
      file.writeText("not JSON")
      assertTrue(SendHolds(file).all.isEmpty())
      file.writeText("""{"version":2,"holds":[{"server":"s","there":"$film","here":"$film","since":0}]}""")
      assertTrue(SendHolds(file).all.isEmpty())
    } finally {
      file.delete()
    }
  }

  // News from the servers that aren't shown

  @Test
  fun whatFinishesOrStopsThereIsNews() {
    val finished = ServerNotice.read("completed", json("""{"id":"$film","name":"Film"}"""), server)
    assertEquals(ServerNotice(ServerNotice.Kind.finished, server.id, "Mac mini", film, "Film"), finished)
    val failed = ServerNotice.read("failed", json("""{"id":"$film","name":"Film","message":"The disk is full."}"""), server)
    assertEquals(ServerNotice.Kind.failed, failed?.kind)
    assertEquals("The disk is full.", failed?.reason)
    val video = ServerNotice.read("mediaCompleted", json("""{"id":"m1","title":"A Talk","state":"finished"}"""), server)
    assertEquals("A Talk", video?.title)
    assertEquals(true, video?.isMedia)
    assertEquals(true, ServerNotice.read("webFailed", json("""{"id":"w1","name":"Disk.iso","message":"Gone"}"""), server)?.isMedia)
    val uploads = ServerNotice.read("uploadsFinished", json("""{"count":3,"name":"Holiday.mov"}"""), server)
    assertEquals(ServerNotice.Kind.uploaded, uploads?.kind)
    assertEquals(3, uploads?.count)
    assertEquals("", uploads?.id)
  }

  @Test
  fun onlyThoseEventsWithANameAreNews() {
    assertNull(ServerNotice.read("metadata", json("""{"id":"$film","name":"Film"}"""), server))
    assertNull(ServerNotice.read("update", json("""{"torrents":[]}"""), server))
    assertNull(ServerNotice.read("completed", json("""{"id":"$film"}"""), server))
    assertNull(ServerNotice.read("completed", json("""{"id":"$film","name":7}"""), server))
    assertNull(ServerNotice.read("completed", JsonNull, server))
    assertNull(ServerNotice.read("completed", json("""["Film"]"""), server))
    // Words that try to look like more lines, or go on and on, are cut.
    val long = ServerNotice.read("completed", json("""{"id":"$film","name":"Film\nDownload Complete\u0007${"x".repeat(500)}"}"""), server)
    assertEquals(200, long?.title?.length)
    assertFalse(long?.title.orEmpty().contains('\n'))
    // A count that makes no sense counts as one, and one upload needs its name.
    assertEquals(1, ServerNotice.read("uploadsFinished", json("""{"count":-4,"name":"A.mov"}"""), server)?.count)
    assertEquals(1, ServerNotice.read("uploadsFinished", json("""{"count":"9","name":"A.mov"}"""), server)?.count)
    assertNull(ServerNotice.read("uploadsFinished", json("""{"count":1}"""), server))
    assertEquals(5, ServerNotice.read("uploadsFinished", json("""{"count":5}"""), server)?.count)
    assertTrue(ServerNotice.TOPICS.none { it in setOf("update", "metadata", "problem", "creating") })
  }

  @Test
  fun theEventsAreTheRemoteOnes() = assertTrue(ServerNotice.TOPICS.all { it in RemoteTopics.events })
}
