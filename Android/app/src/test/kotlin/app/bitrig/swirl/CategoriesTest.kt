package app.bitrig.swirl

import app.bitrig.swirl.engine.BatchStatus
import app.bitrig.swirl.engine.CategoriesState
import app.bitrig.swirl.engine.CategoryCondition
import app.bitrig.swirl.engine.CategoryPlace
import app.bitrig.swirl.engine.CategoryRule
import app.bitrig.swirl.engine.CategorySettings
import app.bitrig.swirl.engine.CategorySuggestion
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.TextMatch
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.categories.BatchNotices
import app.bitrig.swirl.ui.categories.SizeUnit
import app.bitrig.swirl.ui.categories.amount
import app.bitrig.swirl.ui.categories.autoSkipped
import app.bitrig.swirl.ui.categories.bytes
import app.bitrig.swirl.ui.categories.categoryPlace
import app.bitrig.swirl.ui.categories.endings
import app.bitrig.swirl.ui.categories.isComplete
import app.bitrig.swirl.ui.categories.location
import app.bitrig.swirl.ui.categories.magnetTrackerHosts
import app.bitrig.swirl.ui.categories.newBatch
import app.bitrig.swirl.ui.categories.newCondition
import app.bitrig.swirl.ui.categories.outcome
import app.bitrig.swirl.ui.categories.place
import app.bitrig.swirl.ui.categories.trackerHosts
import app.bitrig.swirl.ui.categories.trackerValue
import app.bitrig.swirl.ui.categories.trying
import app.bitrig.swirl.ui.categories.undoOf
import app.bitrig.swirl.ui.categories.unitFor
import app.bitrig.swirl.ui.categories.words
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the category screens decide by themselves, before and after the engine has its say. */
class CategoriesTest {
  @Test fun findsTheHostsOfATorrentsTrackers() {
    val tiers = JsonArray(listOf(
      JsonArray(listOf(JsonPrimitive("udp://Tracker.Example.org:1337/announce"), JsonPrimitive("https://user:secret@tracker.example.org/announce"))),
      JsonArray(listOf(JsonPrimitive("http://other.example.net./announce"), JsonPrimitive("not an address")))))
    assertEquals(listOf("tracker.example.org", "other.example.net"), trackerHosts(tiers))
    assertEquals(emptyList<String>(), trackerHosts(null))
    assertEquals(emptyList<String>(), trackerHosts(JsonPrimitive("udp://tracker.example.org")))
  }

  @Test fun findsTheHostsOfAMagnetLink() {
    val link = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Ubuntu&tr=udp%3A%2F%2Ftracker.example.org%3A1337&tr=https%3A%2F%2FTracker.Example.org%2Fannounce&tr=%ZZ"
    assertEquals(listOf("tracker.example.org"), magnetTrackerHosts(link))
    // A stranger's link can name any number of trackers; only the first few hundred are looked at.
    val many = "magnet:?xt=urn:btih:0" + (1..1_000).joinToString("") { "&tr=udp%3A%2F%2Ft$it.example.org" }
    assertEquals(200, magnetTrackerHosts(many).size)
  }

  @Test fun keepsATrackerByItsHost() {
    assertEquals("tracker.example.org", trackerValue(" https://Tracker.Example.org/announce "))
    assertEquals("tracker.example.org", trackerValue("Tracker.Example.org/"))
  }

  @Test fun readsEndingsAndWordsAsTheEngineKeepsThem() {
    assertEquals(listOf("nfo", "exe", "txt"), endings(".NFO, exe;txt  nfo"))
    assertEquals(listOf("sample", "trailer one"), words(" sample , trailer one,, sample"))
    assertEquals(100, endings((1..500).joinToString(",") { "e$it" }).size)
  }

  @Test fun typesSizesInEitherUnit() {
    assertEquals(1_500_000_000L, bytes("1,5", SizeUnit.GB))
    assertEquals(700_000_000L, bytes("700", SizeUnit.MB))
    assertNull(bytes("", SizeUnit.GB))
    assertNull(bytes("-1", SizeUnit.GB))
    assertNull(bytes("1e400", SizeUnit.GB))
    assertEquals("1.5", amount(1_500_000_000L, SizeUnit.GB))
    assertEquals("", amount(null, SizeUnit.MB))
    assertEquals(SizeUnit.MB, unitFor(700_000_000L))
    assertEquals(SizeUnit.GB, unitFor(4_000_000_000L))
    assertEquals(SizeUnit.GB, unitFor(null))
  }

  @Test fun savesOnlyRulesThatSaySomething() {
    val categories = listOf("films")
    val name = newCondition("name")
    assertFalse(name.isComplete())
    assertTrue(name.copy(match = TextMatch("contains", "1080p")).isComplete())
    assertTrue(newCondition("size").isComplete())
    assertFalse(CategoryCondition("size", atLeast = 5, atMost = 1).isComplete())
    assertTrue(newCondition("kind").isComplete())
    assertTrue(newCondition("private").isComplete())
    assertFalse(newCondition("tracker").isComplete())
    val rule = CategoryRule("r", category = "films", conditions = listOf(name.copy(match = TextMatch("contains", "1080p"))))
    assertTrue(rule.isComplete(categories))
    assertFalse(rule.copy(category = "gone").isComplete(categories))
    assertFalse(rule.copy(conditions = emptyList()).isComplete(categories))
  }

  @Test fun triesARuleThatIsntSavedYet() {
    val saved = CategoryRule("a", category = "films")
    val settings = CategorySettings(rules = listOf(saved, CategoryRule("b", category = "films")))
    assertEquals(listOf("a", "b"), settings.trying(saved.copy(name = "Changed")).rules.map { it.id })
    assertEquals("Changed", settings.trying(saved.copy(name = "Changed")).rules.first().name)
    assertEquals(listOf("a", "b", "c"), settings.trying(CategoryRule("c", category = "films")).rules.map { it.id })
  }

  @Test fun knowsTheCategorysPlace() {
    assertEquals(SaveLocation.Folder("/storage/emulated/0/Films"), CategoryPlace(folder = "/storage/emulated/0/Films").location())
    assertEquals(SaveLocation.Cloud(CloudLocation("A1", "Films/New")), CategoryPlace(cloud = "A1/Films/New").location())
    assertNull(CategoryPlace().location())
    assertEquals(CategoryPlace(cloud = "A1/Films"), SaveLocation.Cloud(CloudLocation("A1", "Films")).categoryPlace())
    val folder = CategorySuggestion("category", "films", EngineClient.json("folder" to "/storage/emulated/0/Films"))
    assertEquals(SaveLocation.Folder("/storage/emulated/0/Films"), folder.place())
    val cloud = CategorySuggestion("category", "films", EngineClient.json("cloud" to EngineClient.json("account" to "A1", "path" to "Films")))
    assertEquals(SaveLocation.Cloud(CloudLocation("A1", "Films")), cloud.place())
    assertNull(CategorySuggestion("none").place())
  }

  @Test fun leavesOutWhatTheCategorySaysAndKeepsWhatThePersonChose() {
    // The rules' category leaves out two files.
    val (first, auto) = autoSkipped(emptySet(), emptySet(), setOf(1, 2))
    assertEquals(setOf(1, 2), first)
    assertEquals(setOf(1, 2), auto)
    // The person takes one back in and leaves out another one, then the rules choose differently.
    val (second, auto2) = autoSkipped(setOf(2, 5), auto, setOf(2, 3))
    assertEquals(setOf(2, 3, 5), second)
    assertEquals(setOf(2, 3), auto2)
    // Another category, chosen by hand, gives back what the rules left out and nothing else.
    val (third, auto3) = autoSkipped(second, auto2, emptySet())
    assertEquals(setOf(5), third)
    assertEquals(emptySet<Int>(), auto3)
  }

  @Test fun followsTheBatchThatWasBegun() {
    val old = BatchStatus("old", 3, 3, isFinished = true, canUndo = true)
    val before = setOf("old")
    assertNull(newBatch(listOf(old), before))
    val mine = BatchStatus("mine", 200, 45)
    val undo = BatchStatus("undo", 3, 3, isFinished = true, undoes = "old")
    // What undoes another one is never taken for a new change.
    assertEquals("mine", newBatch(listOf(old, mine, undo), before)?.id)
    assertEquals("undo", undoOf(listOf(old, mine, undo), "old")?.id)
    assertNull(undoOf(listOf(old, mine), "mine"))
    val done = BatchStatus("mine", 200, 200, failures = mapOf("t1" to "The transfer was removed."), isFinished = true)
    assertEquals(199 to 1, done.outcome())
  }

  @Test fun aNoticeFollowsOnlyTheLastChange() {
    BatchNotices.begin("Into “Films”", listOf(BatchStatus("old")))
    val first = BatchNotices.started.value!!
    assertEquals(setOf("old"), first.before)
    BatchNotices.begin("Into “Linux”", emptyList())
    val second = BatchNotices.started.value!!
    // The first one's notice can't end or change the second one's.
    BatchNotices.found(first.serial, "x")
    BatchNotices.end(first.serial)
    assertEquals(second, BatchNotices.started.value)
    BatchNotices.found(second.serial, "y")
    assertEquals("y", BatchNotices.started.value?.batch)
    BatchNotices.undoing(second.serial)
    assertTrue(BatchNotices.started.value!!.isUndoing)
    BatchNotices.end(second.serial)
    assertNull(BatchNotices.started.value)
  }

  @Test fun filtersByCategoryWhateverItsName() {
    val torrent = Torrent("a", category = "films")
    assertTrue(Filter.Category("films").matches(torrent))
    assertFalse(Filter.Category("linux").matches(torrent))
    assertFalse(Filter.Category("films").matches(Torrent("b")))
    assertEquals(Filter.Category("films"), Filter.Category("films"))
  }

  @Test fun readsTheCategoriesTheEngineSends() {
    val text = """
      {"settings":{"version":1,"categories":[{"id":"films","name":"Films","colour":"blue","place":{"cloud":"A1/Films"},"unfinishedFolder":"/sdcard/Unfinished",
        "downloadLimit":1048576,"seeding":{"ratio":2.5},"whenGoalReached":"removeWithFiles","priority":4,"startsPaused":true,"queue":{"maxActiveDownloads":2},
        "skip":{"skipsSamples":true,"endings":["nfo"],"words":[]},"naming":"{name} ({year})","afterwards":{"unpack":{"beside":true},"copyToCloud":"A2/Copies","notifies":true,"automation":"Films"},
        "fromALaterVersion":true}],
        "rules":[{"id":"r1","name":"","isEnabled":true,"category":"films","needsAll":false,"conditions":[{"type":"size","atLeast":1000000000},{"type":"kind","value":"video"}]}],
        "fallback":"films","skip":{"skipsSamples":false,"endings":["exe"],"words":["sample"]}},
       "counts":{"films":3},"batches":[{"id":"b1","total":2,"done":1,"failures":{},"isFinished":false,"wasCancelled":false,"canUndo":false,"movesFiles":true}],"waiting":[]}
    """.trimIndent()
    val state = EngineClient.json.decodeFromString(CategoriesState.serializer(), text)
    val films = state.settings.categories.single()
    assertEquals(SaveLocation.Cloud(CloudLocation("A1", "Films")), films.place?.location())
    assertEquals(2.5, films.seeding?.ratio)
    assertEquals("removeWithFiles", films.whenGoalReached)
    assertEquals(true, films.afterwards.unpack?.beside)
    assertEquals("video", state.settings.rules.single().conditions[1].text)
    assertEquals(3, state.counts["films"])
    assertEquals(0.5, state.batches.single().fraction, 0.0001)
  }
}
