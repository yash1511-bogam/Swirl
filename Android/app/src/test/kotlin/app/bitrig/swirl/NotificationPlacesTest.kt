package app.bitrig.swirl

import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.remote.EngineSwitch
import app.bitrig.swirl.service.NoticePlaces
import app.bitrig.swirl.store.Ending
import app.bitrig.swirl.widget.WidgetPlaces
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The buttons of notifications act on the place they're about, whatever the screens show by the time they're pressed: this phone's
 * own engine for its own transfers, also while a server is shown, and the shown server for what it told of.
 */
class NotificationPlacesTest {
  private fun ending(json: String) = EngineClient.json.decodeFromString(Ending.serializer(), json)

  @Test
  fun aServersFailureIsMarkedAsItsOwn() {
    val failed = ending(EngineSwitch.ofServer("""{"id":"t1","name":"Ubuntu","message":"The disk is full."}""", "server-1"))
    assertEquals("server-1", failed.server)
    assertEquals("t1", failed.id)
    assertEquals("Ubuntu", failed.name)
    assertEquals("The disk is full.", failed.message)
    // The connection it came over says whose it is, whatever the event says.
    assertEquals("server-1", ending(EngineSwitch.ofServer("""{"id":"t1","server":"server-2"}""", "server-1")).server)
    // This phone's own come as its engine sent them.
    assertNull(ending("""{"id":"t1","name":"Ubuntu","message":"The disk is full."}""").server)
  }

  @Test
  fun damagedEventsStayAsTheyCame() {
    for (text in listOf("", "{", "{\"id\":", "[1]", "\"failed\"", "null")) assertEquals(text, EngineSwitch.ofServer(text, "server-1"))
  }

  @Test
  fun thisPhonesOwnGoToItsOwnEngineWhileAServerIsShown() {
    // Through the screens' engine while they show this phone, and straight to its own while they show a server.
    assertNull(WidgetPlaces.elsewhere(WidgetPlaces.DEVICE, null))
    assertEquals(WidgetPlaces.DEVICE, WidgetPlaces.elsewhere(WidgetPlaces.DEVICE, "server-1"))
  }

  @Test
  fun aServersOwnGoThere() {
    // Through the screens' engine while it's shown, and with a connection of its own once they show another place.
    assertNull(WidgetPlaces.elsewhere("server-1", "server-1"))
    assertEquals("server-1", WidgetPlaces.elsewhere("server-1", null))
    assertEquals("server-1", WidgetPlaces.elsewhere("server-1", "server-2"))
    // A widget set to what Swirl shows acts on that.
    assertNull(WidgetPlaces.elsewhere(WidgetPlaces.SHOWN, "server-1"))
    assertNull(WidgetPlaces.elsewhere(null, "server-1"))
  }

  private val device = WidgetPlaces.DEVICE
  private val none = emptyList<NoticePlaces.Notice>()

  private fun notice(transfer: String, place: String, isFailure: Boolean = true) = NoticePlaces.Notice(transfer.hashCode(), place, isFailure)

  private fun listing(vararg ids: String, failed: Set<String> = emptySet()) = NoticePlaces.Listing(ids.toSet(), failed)

  @Test
  fun thisPhonesNoticesGoByItsOwnList() {
    val own = notice("t1", device)
    // While a server is shown, its list doesn't have this phone's transfers, and their notices stay.
    val whileServerShown = NoticePlaces.Lists(mapOf(device to listing("t1"), "server-1" to listing("s1")), paired = setOf("server-1"))
    assertEquals(none, NoticePlaces.gone(listOf(own), whileServerShown))
    // Gone from this phone, its notice goes, also when a server has a transfer of that name.
    assertEquals(listOf(own), NoticePlaces.gone(listOf(own), whileServerShown.copy(places = mapOf(device to listing(), "server-1" to listing("t1")))))
    // Until this phone's engine has said what it has, nothing of it goes.
    assertEquals(none, NoticePlaces.gone(listOf(own), NoticePlaces.Lists(mapOf("server-1" to listing()), paired = setOf("server-1"))))
  }

  @Test
  fun aServersNoticesGoByItsList() {
    val theirs = notice("s1", "server-1", isFailure = false)
    val shown = NoticePlaces.Lists(mapOf(device to listing(), "server-1" to listing("s1")), paired = setOf("server-1", "server-2"))
    assertEquals(none, NoticePlaces.gone(listOf(theirs), shown))
    assertEquals(listOf(theirs), NoticePlaces.gone(listOf(theirs), shown.copy(places = mapOf(device to listing("s1"), "server-1" to listing()))))
    // While another place is shown, that server's list isn't known here, and its notices stay.
    assertEquals(none, NoticePlaces.gone(listOf(theirs), shown.copy(places = mapOf(device to listing()))))
    assertEquals(none, NoticePlaces.gone(listOf(theirs), shown.copy(places = mapOf(device to listing(), "server-2" to listing()))))
    // A server that isn't paired any more has nothing left to show or try again.
    assertEquals(listOf(theirs), NoticePlaces.gone(listOf(theirs), shown.copy(places = mapOf(device to listing()), paired = setOf("server-2"))))
  }

  @Test
  fun aFailureThatsOverGoes() {
    val before = listing("t1", "t2", "t3", failed = setOf("t1", "t2", "t3"))
    // Going again or finished, still failing, and removed.
    assertEquals(setOf("t1"), NoticePlaces.fixed(before, listing("t1", "t2", failed = setOf("t2"))))
    // A failure first seen now, or never seen, isn't one that's over.
    assertEquals(emptySet<String>(), NoticePlaces.fixed(null, listing("t1")))
    assertEquals(emptySet<String>(), NoticePlaces.fixed(listing("t1"), listing("t1")))
    val failure = notice("t1", "server-1")
    val finished = notice("t1", "server-1", isFailure = false)
    val lists = NoticePlaces.Lists(mapOf("server-1" to listing("t1")), mapOf("server-1" to setOf("t1")), setOf("server-1"))
    assertEquals(listOf(failure), NoticePlaces.gone(listOf(failure, finished), lists))
    // What's over in one place says nothing of the other.
    assertEquals(none, NoticePlaces.gone(listOf(notice("t1", device)), lists.copy(places = lists.places + (device to listing("t1")))))
  }

  @Test
  fun listsAreReadFromWhatTheEnginesSent() {
    val torrents = NoticePlaces.torrents(
      """{"torrents":[{"id":"t1","activity":"error","name":"A"},{"id":"t2","activity":"downloading"},{"id":"t3","activity":"somethingNew"}],"statistics":{}}""")
    val media = EngineClient.json.decodeFromString(NoticePlaces.Items.serializer(), """{"items":[{"id":"m1","state":"failed"},{"id":"m2","state":"finished"}]}""")
    val web = EngineClient.json.decodeFromString(NoticePlaces.WebItems.serializer(), """{"downloads":[{"id":"w1","state":"failed"}],"hasLoaded":true}""")
    assertEquals(NoticePlaces.Listing(setOf("t1", "t2", "t3", "m1", "m2", "w1"), setOf("t1", "m1", "w1")), NoticePlaces.listing(torrents, media, web))
    // Until all three came, and the web downloads have loaded, nothing is known.
    assertNull(NoticePlaces.listing(torrents, media, web.copy(hasLoaded = false)))
    assertNull(NoticePlaces.listing(null, media, web))
    assertNull(NoticePlaces.listing(torrents, null, web))
    // Damaged lists are read as unknown, whose notices stay.
    for (text in listOf("", "{", "[1]", "null", """{"torrents":{}}""", """{"torrents":[{"name":"no ID"}]}""")) assertNull(NoticePlaces.torrents(text))
    assertNull(NoticePlaces.read(NoticePlaces.Items.serializer(), EngineClient.json.parseToJsonElement("""{"items":"many"}""")))
    assertNull(NoticePlaces.read(NoticePlaces.Items.serializer(), null))
  }

  @Test
  fun aServersFinishedOnesAreMarkedAsItsOwn() {
    assertEquals("server-1", ending(EngineSwitch.ofServer("""{"id":"t1","name":"Ubuntu"}""", "server-1")).server)
    // Video, audio and web downloads come as themselves, with whose they are beside that.
    assertEquals("server-1", NoticePlaces.server(EngineSwitch.ofServer("""{"id":"m1","title":"Talk","state":"finished"}""", "server-1")))
    assertNull(NoticePlaces.server("""{"id":"m1","title":"Talk","state":"finished"}"""))
    assertNull(NoticePlaces.server("{"))
    assertNull(NoticePlaces.server("""{"id":"m1","server":{"id":"server-1"}}"""))
  }

  @Test
  fun thePausedNoticeCountsWhereItWasPaused() {
    // This phone's own, also while a server is shown, and a server's whatever the screens show.
    assertEquals(device, NoticePlaces.pausedPlace(device, "server-1"))
    assertEquals("server-1", NoticePlaces.pausedPlace("server-1", null))
    assertEquals("server-1", NoticePlaces.pausedPlace("server-1", "server-2"))
    // A button from before places were known goes by what the screens show.
    assertEquals("server-1", NoticePlaces.pausedPlace(WidgetPlaces.SHOWN, "server-1"))
    assertEquals(device, NoticePlaces.pausedPlace(WidgetPlaces.SHOWN, null))
    // What's paused before it's finished, as this phone's engine sent it, apart from what the screens show.
    val own = NoticePlaces.torrents(
      """{"torrents":[{"id":"a","activity":"paused"},{"id":"b","activity":"paused","isComplete":true},{"id":"c","activity":"downloading"},{"id":"d","activity":"paused"},{"id":"e","activity":"stopped"}]}""")
    assertEquals(2, NoticePlaces.pausedIn(own))
    assertEquals(0, NoticePlaces.pausedIn(NoticePlaces.torrents("""{"torrents":[]}""")))
    assertNull(NoticePlaces.pausedIn(NoticePlaces.torrents("{")))
    assertNull(NoticePlaces.pausedIn(null))
  }
}
