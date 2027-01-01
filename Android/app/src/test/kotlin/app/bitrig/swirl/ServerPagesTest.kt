package app.bitrig.swirl

import app.bitrig.swirl.engine.HistoryEntry
import app.bitrig.swirl.engine.RouteChoice
import app.bitrig.swirl.engine.WatchedFolder
import app.bitrig.swirl.engine.WatchedFolderSettings
import app.bitrig.swirl.engine.remote.EngineSwitch
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.engine.remote.RemoteRights
import app.bitrig.swirl.engine.remote.RemoteTopics
import app.bitrig.swirl.engine.remote.ServerHistory
import app.bitrig.swirl.engine.remote.ServerPages
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.backup.serverBackupPath
import app.bitrig.swirl.ui.remote.serverFolders
import app.bitrig.swirl.ui.remote.serverPathName
import app.bitrig.swirl.ui.settings.ServerWatching
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A server's own pages on this phone: which of their methods need which right, as RemoteKit's Rights.swift has them, where each call goes
 * while a server is shown, how its `route`, `backups` and `watchedFolders` states are read, also when they're damaged, the history file made
 * here from its history, and what the pages send.
 */
class ServerPagesTest {
  private fun json(text: String): JsonElement = Json.parseToJsonElement(text)
  private val none = JsonObject(emptyMap())

  // Rights

  @Test
  fun theServersPagesNeedTheRightsRemoteKitGives() {
    for (method in listOf("queue.timeline", "history.get", "ban.list", "trackers.extraList", "backup.state", "backup.health", "diagnostics.report")) {
      assertEquals(method, RemoteRight.look, RemoteRights.needs(method, none))
    }
    for (method in listOf("ban.add", "blocklist.update", "trackers.updateExtraList")) assertEquals(method, RemoteRight.control, RemoteRights.needs(method, none))
    for (method in listOf(
      "route.setProxy", "route.useInterface", "route.pickVPN", "route.addException", "route.test", "route.stopTest", "blocklist.add", "blocklist.import",
      "blocklist.remove", "blocklist.setEnabled", "ban.lift", "ban.liftAll", "trackers.replace", "history.delete", "mobileData.reset", "portMapping.retry",
      "reachability.check", "backup.create", "backup.open", "backup.restore", "backup.close", "backup.cancel", "backup.makeCopy", "backup.setPassword",
      "backup.export", "backup.repair", "import.detect", "import.scan", "import.preview", "import.makeCategories", "import.run", "import.close",
    )) {
      assertEquals(method, RemoteRight.manage, RemoteRights.needs(method, none))
      assertTrue(method, RemoteRights.isServed(method))
    }
    // Another address for the extra trackers is one for the server to visit, which needs as much as typing one does.
    assertEquals(RemoteRight.manage, RemoteRights.needs("trackers.updateExtraList", JsonObject(mapOf("address" to JsonPrimitive("https://example.org/list.txt")))))
    assertEquals(RemoteRight.control, RemoteRights.needs("trackers.updateExtraList", JsonObject(mapOf("address" to JsonPrimitive(false)))))
  }

  @Test
  fun whatServersNeverTakeStaysOnThePhone() {
    // What Android measures and reads of itself, the relay's password, a file in the server's cache, and the app's own choices.
    for (method in listOf("conditions.report", "route.networks", "route.relay", "watch.plan", "watch.take", "history.export", "backup.platform")) {
      assertNull(method, RemoteRights.needs(method, none))
    }
    for (method in listOf("route.networks", "route.relay", "backup.platform", "conditions.report", "watch.plan")) {
      assertFalse(method, RemoteRights.isServed(method))
      assertEquals(method, EngineSwitch.Way.here, EngineSwitch.wayWhileShown(method))
    }
    for (method in listOf("route.test", "route.setProxy", "ban.list", "blocklist.add", "trackers.replace", "backup.open", "import.scan", "diagnostics.report", "queue.timeline")) {
      assertEquals(method, EngineSwitch.Way.server, EngineSwitch.wayWhileShown(method))
    }
  }

  // What's the server's while it's shown

  @Test
  fun aServersPagesAreTheServersAndTheRouteIsBoth() {
    // How this phone looks, tells and keeps awake stays its own, and so does its route, which its own connections follow.
    for (key in listOf("appearance", "locksApp", "notifyOnCompletion", "keepAwake", "route")) assertTrue(key, key in EngineSwitch.DEVICE_SETTINGS)
    // What governs the server's transfers and library is the server's.
    for (key in listOf("queue", "watchedFolders", "categories", "blocklists", "trackers", "backsUpAutomatically", "backupInterval", "backupCopies", "backupFolderPath")) {
      assertFalse(key, key in EngineSwitch.DEVICE_SETTINGS)
    }
    // Its backups and watched folders replace this phone's on the screens; its route goes to its page beside this phone's.
    assertTrue("backups" in EngineSwitch.SHOWN && "watchedFolders" in EngineSwitch.SHOWN)
    assertFalse("route" in EngineSwitch.SHOWN)
    assertTrue(listOf("route", "backups", "watchedFolders").all { it in RemoteTopics.states && it in RemoteTopics.all })
    // A server's settings with this phone's own route: the server's route is read from its settings, apart.
    val there = json("""{"route":{"everything":{"type":"vpn"}},"queue":{"plans":[]},"appearance":"light"}""").jsonObject
    val here = json("""{"route":{"everything":{"type":"direct"}},"queue":{"plans":[{"id":"P"}]},"appearance":"dark"}""").jsonObject
    val shown = EngineSwitch.mergeSettings(there, here)
    assertEquals(here["route"], shown["route"])
    assertEquals(there["queue"], shown["queue"])
    assertEquals(RouteChoice.VPN, ServerPages.routeRules(there).everything.type)
    assertEquals(RouteChoice.DIRECT, ServerPages.routeRules(none).everything.type)
    assertEquals(RouteChoice.DIRECT, ServerPages.routeRules(json("""{"route":"proxy"}""")).everything.type)
  }

  // The three states, read strictly

  @Test
  fun aServersRouteIsReadStrictly() {
    val state = ServerPages.route(json(
      """{"lines":[{"group":"torrents","name":"Torrents","summary":"Through the VPN","isWaiting":true},{"name":"no group"}],
        |"ways":{"outgoingPeers":{"way":"interface","interface":"wg0","network":42},"dht":{"way":"teleport"},"web":"direct"},
        |"interfaces":[{"name":"eth0","title":"Ethernet","isVPN":false,"network":7},{"title":"nameless"}],"vpn":{"name":"wg0","isVPN":true,"network":9},
        |"savedLogin":true,"loginUnreadable":"yes","hasPassword":true,"isTesting":true,"proxyProblems":["Enter the proxy\u2019s address.",5],
        |"report":{"kind":"outgoingPeers","delay":38,"address":"203.0.113.7","udp":"Works","udpWorks":true}}""".trimMargin()))!!
    assertEquals(1, state.lines.size)
    assertTrue(state.lines[0].isWaiting)
    // A way it doesn't know waits, and no network handle of the server's ever comes along, which this phone could bind to.
    assertEquals("interface", state.ways.getValue("outgoingPeers").way)
    assertNull(state.ways.getValue("outgoingPeers").network)
    assertEquals("waiting", state.ways.getValue("dht").way)
    assertFalse("web" in state.ways)
    assertEquals(listOf("eth0"), state.interfaces.map { it.name })
    assertNull(state.interfaces[0].network)
    assertNull(state.vpn?.network)
    // Only the names that a server passes on say whether its proxy's password is saved; a "yes" in words is no answer.
    assertTrue(state.hasPassword && state.savedLogin)
    assertFalse(state.passwordProblem || state.loginUnreadable)
    assertEquals(listOf("Enter the proxy’s address."), state.proxyProblems)
    assertEquals(38, state.report?.delay)
    // Not an object, nothing; too many of anything, cut; a delay beyond reason, none; words without their control characters.
    assertNull(ServerPages.route(json("[1,2]")))
    assertNull(ServerPages.route(null))
    val many = JsonObject(mapOf("interfaces" to json("[" + (1..100).joinToString(",") { "{\"name\":\"if$it\"}" } + "]"), "report" to json("""{"delay":99999999,"udp":"x"}"""),
      "waiting" to JsonPrimitive("Wait\u0000ing\u202E")))
    val cut = ServerPages.route(many)!!
    assertEquals(32, cut.interfaces.size)
    assertNull(cut.report?.delay)
    assertEquals("Waiting", cut.waiting)
    assertFalse(ServerPages.route(json("""{"savedLogin":"true"}"""))!!.hasPassword)
  }

  @Test
  fun aServersBackupsAreReadStrictly() {
    val state = ServerPages.backups(json(
      """{"work":{"kind":"restore","stage":"adding","done":3,"total":10,"item":"Film"},"copies":[{"path":"/srv/swirl/Backups/a.swirlbackup","date":1700000000,"size":2048},
        |{"path":"relative.swirlbackup"},{"path":"/srv/b.swirlbackup","size":-5,"date":-1}],"automaticCopiesEncrypted":true,"waitsForRestart":true,
        |"folder":"/srv/swirl/Backups","automaticProblem":"The disk is full."}""".trimMargin()))!!
    assertEquals("restore", state.work?.kind)
    assertEquals(0.3, state.work?.fraction ?: 0.0, 0.0001)
    assertEquals(listOf("/srv/swirl/Backups/a.swirlbackup", "/srv/b.swirlbackup"), state.copies.map { it.path })
    assertEquals(0L, state.copies[1].size)
    assertEquals(0.0, state.copies[1].date, 0.0)
    assertTrue(state.hasAutomaticPassword && state.automaticCopiesEncrypted && state.waitsForRestart)
    assertEquals("/srv/swirl/Backups", state.folder)
    // A kind of work it doesn't know is none; a member named like a password never counts, since a server takes those out.
    assertNull(ServerPages.backups(json("""{"work":{"kind":"format"}}"""))!!.work)
    assertFalse(ServerPages.backups(json("""{"hasAutomaticPassword":true}"""))!!.hasAutomaticPassword)
    assertNull(ServerPages.backups(json("\"backups\"")))
    val many = ServerPages.backups(JsonObject(mapOf("copies" to json("[" + (1..80).joinToString(",") { "{\"path\":\"/c/$it\"}" } + "]"))))!!
    assertEquals(50, many.copies.size)
    // In the form the stores read.
    val text = ServerPages.backupsText(json("""{"copies":[{"path":"/c/1","size":1}],"automaticCopiesEncrypted":true}"""))!!
    assertEquals(true, (json(text).jsonObject["hasAutomaticPassword"] as JsonPrimitive).content.toBooleanStrict())
  }

  @Test
  fun whatAServersFoldersDidIsReadStrictly() {
    val state = ServerPages.watched(json(
      """{"folders":{"A1":{"lastLook":1700000000,"waiting":2,"added":5,"setAside":[{"name":"bad.torrent","reason":"It's damaged."},{"reason":"no name"}]},
        |"B\u0007":{"added":1},"C":{"waiting":-3,"lastLook":-1},"D":"nothing"},"addedFolder":"Added to Swirl","notAddedFolder":7}""".trimMargin()))!!
    assertEquals(setOf("A1", "C"), state.folders.keys)
    assertEquals(5, state.folders.getValue("A1").added)
    assertEquals(listOf("bad.torrent"), state.folders.getValue("A1").setAside.map { it.name })
    assertEquals(0, state.folders.getValue("C").waiting)
    assertNull(state.folders.getValue("C").lastLook)
    // A folder's name that isn't words is the usual one.
    assertEquals("Not Added to Swirl", state.notAddedFolder)
    assertNull(ServerPages.watched(json("[]")))
    val many = ServerPages.watched(JsonObject(mapOf("folders" to JsonObject((1..80).associate { "F$it" to json("{\"added\":1}") }))))!!
    assertEquals(WatchedFolderSettings.MAXIMUM, many.folders.size)
  }

  // The history, as a file made here

  @Test
  fun aServersHistoryBecomesTheSameFileAsItsOwn() {
    val entries = ServerHistory.entries(json(
      """{"entries":[{"day":"2026-03-29","category":"C1","tracker":"tracker.example.org","downloaded":100,"uploaded":50,"finished":1},
        |{"day":"=1+1","category":"","tracker":""},{"day":"2026-03-30","category":"gone","tracker":"=cmd|' /C calc'!A0","downloaded":-4,"uploaded":"9","finished":2},
        |"row"]}""".trimMargin()))!!
    assertEquals(listOf("2026-03-29", "2026-03-30"), entries.map { it.day })
    assertEquals(0L, entries[1].downloaded)
    assertEquals(0L, entries[1].uploaded)
    val names = ServerHistory.categoryNames(json("""{"settings":{"categories":[{"id":"C1","name":"Films"},{"id":5,"name":"x"}]}}"""))
    assertEquals(mapOf("C1" to "Films"), names)
    val csv = ServerHistory.csv(entries, names)
    assertEquals(
      "Day,Category,Tracker,Downloaded,Uploaded,Finished\r\n2026-03-29,Films,tracker.example.org,100,50,1\r\n2026-03-30,gone,'=cmd|' /C calc'!A0,0,0,2\r\n", csv)
    assertEquals("\"a,\"\"b\"\"\"", ServerHistory.cell("a,\"b\""))
    assertEquals("'+1", ServerHistory.cell("+1"))
    val file = json(ServerHistory.file(entries, "json", names)).jsonArray
    assertEquals("Films", (file[0].jsonObject["categoryName"] as JsonPrimitive).content)
    assertEquals("", (file[1].jsonObject["categoryName"] as JsonPrimitive).content)
    assertEquals(listOf("category", "categoryName", "day", "downloaded", "finished", "tracker", "uploaded"), file[0].jsonObject.keys.toList())
    assertEquals("[\n\n]", ServerHistory.json(emptyList(), emptyMap()))
    assertNull(ServerHistory.entries(json("""{"entries":"none"}""")))
    assertEquals(emptyList<HistoryEntry>(), ServerHistory.entries(json("""{"entries":[]}""")))
  }

  // What the pages send

  @Test
  fun aBackupThereGoesIntoAFolderThere() {
    assertEquals("/srv/backups/Swirl Backup.swirlbackup", serverBackupPath("/srv/backups/", "Swirl Backup.swirlbackup"))
    assertEquals("/Swirl Backup.swirlbackup", serverBackupPath("/", "Swirl Backup.swirlbackup"))
    assertNull(serverBackupPath("backups", "Swirl Backup.swirlbackup"))
    assertNull(serverBackupPath("/srv", "../escape"))
    assertNull(serverBackupPath("/srv", " "))
    assertNull(serverBackupPath("/srv\u0000", "a.swirlbackup"))
  }

  @Test
  fun aServersWatchedFoldersArePathsThere() {
    val empty = WatchedFolderSettings()
    val added = ServerWatching.adding(empty, " /srv/watch/ ", id = "W1")!!
    assertEquals(WatchedFolder("W1", "watch", path = "/srv/watch"), added.folders.single())
    // The same folder once, and never more than the server keeps.
    assertNull(ServerWatching.adding(added, "/srv/watch/", id = "W2"))
    val full = WatchedFolderSettings(folders = (1..WatchedFolderSettings.MAXIMUM).map { WatchedFolder("F$it", path = "/f/$it") })
    assertNull(ServerWatching.adding(full, "/srv/new", id = "N"))
    // Moved elsewhere, a Mac's bookmark of the old place goes; what's added moves to a folder there.
    val mac = WatchedFolder("M", "Old", path = "/Users/anna/Old", bookmark = "Ym9va21hcms=")
    assertEquals(WatchedFolder("M", "New", path = "/Users/anna/New"), ServerWatching.moving(mac, "/Users/anna/New/"))
    assertEquals("/srv/done", ServerWatching.target(mac, "/srv/done").moveTo?.path)
    // A folder of Android's own picker, as a backup from a phone brings it, isn't one on the server.
    val mixed = WatchedFolderSettings(folders = listOf(mac, WatchedFolder("T", "Phone", tree = "content://tree")))
    assertEquals(listOf("M"), ServerWatching.shown(mixed).map { it.id })
    assertEquals("watch", serverPathName("/srv/watch/"))
    assertEquals("/", serverPathName("/"))
  }

  @Test
  fun theServersOwnFoldersAreOfferedFirst() {
    val settings = EngineSettings(json(
      """{"downloadFolderPath":"/srv/downloads","backupFolderPath":"","disk":{"unfinishedFolder":"/srv/unfinished"},
        |"categories":{"categories":[{"id":"C","name":"Films","place":{"folder":"/srv/films"},"unfinishedFolder":"relative"},{"id":"D","name":"Cloud","place":{"cloud":"acc/x"}}]},
        |"watchedFolders":{"folders":[{"id":"W","path":"/srv/downloads"}]}}""".trimMargin()).jsonObject)
    assertEquals(listOf("/srv/downloads", "/srv/unfinished", "/srv/films", "/srv/backups"), serverFolders(settings, listOf("/srv/backups", "nope")))
  }
}
